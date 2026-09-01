#!/usr/bin/env bash
set -Euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_URL="${REPO_URL:-https://github.com/padavanonly/immortalwrt-mt798x-24.10}"
REPO_BRANCH="${REPO_BRANCH:-mt798x-mt799x-6.6-mtwifi}"
CONFIG_URL="${CONFIG_URL:-https://raw.githubusercontent.com/padavanonly/immortalwrt-mt798x-6.6/refs/heads/mt798x-mt799x-6.6-mtwifi/defconfig/mt7987_mt7992.config}"
SOURCE_DIR="${SOURCE_DIR:-immortalwrt}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-artifacts}"
THREADS="${THREADS:-$(nproc 2>/dev/null || echo 2)}"
HEARTBEAT_INTERVAL="${HEARTBEAT_INTERVAL:-300}"
GIT_TIMEOUT="${GIT_TIMEOUT:-1800}"
FEEDS_TIMEOUT="${FEEDS_TIMEOUT:-3600}"
CONFIG_TIMEOUT="${CONFIG_TIMEOUT:-1800}"
DOWNLOAD_TIMEOUT="${DOWNLOAD_TIMEOUT:-7200}"
TOOLCHAIN_TIMEOUT="${TOOLCHAIN_TIMEOUT:-28800}"
COMPILE_TIMEOUT="${COMPILE_TIMEOUT:-28800}"
V2DAT_TIMEOUT="${V2DAT_TIMEOUT:-3600}"
export MAKEFLAGS="-j${THREADS}"

ENABLE_NIKKI="${ENABLE_NIKKI:-true}"
ENABLE_UPNP="${ENABLE_UPNP:-true}"
ENABLE_MOSDNS="${ENABLE_MOSDNS:-true}"
ENABLE_DOCKERMAN="${ENABLE_DOCKERMAN:-false}"
ENABLE_WIREGUARD="${ENABLE_WIREGUARD:-true}"
ENABLE_DUFS="${ENABLE_DUFS:-true}"
ENABLE_IPSEC="${ENABLE_IPSEC:-true}"

# Modem stack selection — QModem and the original luci-app-modem are
# MUTUALLY EXCLUSIVE because both wire up the same physical QMI/USB/PCIe
# modem stack (kmod-usb-net-qmi-wwan, quectel-CM-5G, ModemManager) and
# would fight for /dev/cdc-wdm0 / dev/wwan0 and duplicate UCI /etc/config/modem.
# ENFORCEMENT happens in resolve_modem_stack() below: enabling QModem
# automatically disables the original modem (with a loud log).
ENABLE_ORIGINAL_MODEM="${ENABLE_ORIGINAL_MODEM:-false}"

# QModem (FUjr/QModem) — LuCI panel for Quectel/Fibocom/MEIG/SIMCOM 5G
# modems. Required for Quectel RG501Q-EU / RM5xxQ series because the
# upstream luci-app-modem LUCI_DEPENDS does not cover vendor-specific
# QMI/MHI drivers and upstream defconfig disables them.
#
# QModem ships two mutually-exclusive LuCI frontends:
#   - luci-app-qmodem       (Lua MVC, classic, last major v2.8.11)
#   - luci-app-qmodem-next  (pure JS, modern, active development)
# We default to *-next because future features only land there.
ENABLE_QMODEM="${ENABLE_QMODEM:-true}"
ENABLE_QMODEM_NEXT="${ENABLE_QMODEM_NEXT:-true}"
ENABLE_QMODEM_LUA="${ENABLE_QMODEM_LUA:-false}"

# lucky (gdy666/lucky) — port forwarding / reverse proxy / DDNS / IPv4 STUN
# NAT traversal, with a LuCI panel. On by default: it's just a small
# prebuilt binary (no source compile, near-zero build-time cost), and unlike
# official-feed packages it can't be opkg-installed later — leaving it out
# now means a full rebuild+reflash to add it, so default it in.
ENABLE_LUCKY="${ENABLE_LUCKY:-true}"

INSTALL_DEPS=false
PREPARE_ONLY="${PREPARE_ONLY:-false}"
CONFIG_ONLY="${CONFIG_ONLY:-false}"
SKIP_TOOLCHAIN="${SKIP_TOOLCHAIN:-false}"
SKIP_DOWNLOAD="${SKIP_DOWNLOAD:-false}"
# SKIP_FEEDS_UPDATE honors any caller-provided environment value (e.g. set
# via `env SKIP_FEEDS_UPDATE=true` or exported in CI). Only fall back to
# false when the caller did not specify it. This lets coverage-test.sh and
# ad-hoc local iterations reuse the existing feeds checkout without paying
# for a fresh ./scripts/feeds update -a over a flaky network.
SKIP_FEEDS_UPDATE="${SKIP_FEEDS_UPDATE:-false}"

usage() {
  cat <<'EOF'
Usage: scripts/local-build.sh [options]

Options:
  --install-deps        Install Ubuntu/Debian build dependencies with apt-get.
  --prepare-only        Clone/update source, feeds, patches, and config only.
  --config-only         Stop after make defconfig and package verification.
  --skip-toolchain      Skip explicit make toolchain/install prebuild step.
  --skip-download       Skip make download prefetch step.
  --skip-feeds-update   Skip ./scripts/feeds update -a (use existing checkouts).
  -h, --help            Show this help.

Feature switches are controlled by environment variables, for example:
  ENABLE_MOSDNS=false ENABLE_QMODEM=false ENABLE_ORIGINAL_MODEM=true THREADS=8 scripts/local-build.sh

Default feature switches match the scheduled GitHub Actions build.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --install-deps) INSTALL_DEPS=true ;;
    --prepare-only) PREPARE_ONLY=true ;;
    --config-only) CONFIG_ONLY=true ;;
    --skip-toolchain) SKIP_TOOLCHAIN=true ;;
    --skip-download) SKIP_DOWNLOAD=true ;;
    --skip-feeds-update) SKIP_FEEDS_UPDATE=true ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 2 ;;
  esac
  shift
done

log() {
  printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

sanitize_path() {
  export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/sbin:/bin"
  [ -d /snap/bin ] && export PATH="$PATH:/snap/bin"
  # Allow users (and CI environments) to extend the sanitized PATH with
  # custom tool directories (e.g. a local rsync binary on locked-down hosts
  # where /usr/bin is read-only). PATH_APPEND is appended last so user
  # tools win over system ones. Default behavior is unchanged when unset.
  if [ -n "${PATH_APPEND:-}" ]; then
    export PATH="$PATH:$PATH_APPEND"
  fi

  # Create a shell wrapper at $WRAPPERDIR/install that spoofs GNU header for
  # --version but delegates real work to /usr/bin/install.
  # OpenWrt's prereq check requires GNU install; Ubuntu 25 uutils fails it.
  local wrapper_dir="/usr/local/bin"
  if ! "$wrapper_dir/install" --version 2>&1 | grep -q GNU; then
    mkdir -p "$wrapper_dir"
    cat > "$wrapper_dir/install" << 'WRAPPER'
#!/bin/sh
for arg in "$@"; do
  case "$arg" in
    --version|-v|--help) echo "GNU coreutils - install (_WRAPPER_)"; exit 0 ;;
  esac
done
exec /usr/bin/install "$@"
WRAPPER
    chmod +x "$wrapper_dir/install"
  fi

  # OpenWrt's build system also uses gzip from staging_dir/host/bin/gzip.
  # If staging_dir/host/bin/gzip is missing (e.g. removed during a previous
  # Ubuntu->Arch transition), create a symlink to the system gzip.
  local staging_gzip="$ROOT_DIR/$SOURCE_DIR/staging_dir/host/bin/gzip"
  if [ ! -e "$staging_gzip" ] && [ -e /usr/bin/gzip ]; then
    mkdir -p "$(dirname "$staging_gzip")"
    ln -snf /usr/bin/gzip "$staging_gzip"
  fi

  # Arch Linux ships cmake 4.x but OpenWrt needs cmake 3.x for bootstrap.
  # If the host cmake is 3.x, make it available as staging_dir/host/bin/cmake
  # so OpenWrt uses it instead of building 3.30.5 from source (which fails on
  # newer glibc due to 'environ' visibility issues).
  local staging_cmake="$ROOT_DIR/$SOURCE_DIR/staging_dir/host/bin/cmake"
  if [ ! -e "$staging_cmake" ] && command -v cmake >/dev/null 2>&1; then
    local cmake_ver
    cmake_ver="$(cmake --version 2>/dev/null | head -1)"
    case "$cmake_ver" in
      *' 3.'*|*' 3.'*)
        mkdir -p "$(dirname "$staging_cmake")"
        ln -snf "$(command -v cmake)" "$staging_cmake"
        ;;
    esac
  fi
}

enable_ccache() {
  export PATH="/usr/lib/ccache:$PATH"
  # Must match the directory hendrikmuhs/ccache-action restores/saves
  # ($GITHUB_WORKSPACE/.ccache, i.e. $ROOT_DIR/.ccache) — otherwise the
  # compiler writes objects to a path that is never persisted by the
  # workflow's cache step and ccache silently starts cold on every run.
  export CCACHE_DIR="${CCACHE_DIR:-$ROOT_DIR/.ccache}"
  mkdir -p "$CCACHE_DIR"
}

is_true() {
  local status
  case "${1:-false}" in
    true|1|yes) status=0 ;;
    *) status=1 ;;
  esac
  return "$status"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

run_with_timeout() {
  local seconds="$1"
  local label="$2"
  shift 2
  local cmd=("$@")
  local start pid status elapsed

  log "$label (timeout ${seconds}s)"
  start="$(date +%s)"

  if command -v timeout >/dev/null 2>&1; then
    timeout --foreground "$seconds" "${cmd[@]}"
    status=$?
  else
    "${cmd[@]}" &
    pid="$!"
    while kill -0 "$pid" 2>/dev/null; do
      local waited=0
      while [ "$waited" -lt "$HEARTBEAT_INTERVAL" ] && kill -0 "$pid" 2>/dev/null; do
        sleep 5
        waited=$((waited + 5))
      done
      if kill -0 "$pid" 2>/dev/null; then
        elapsed=$(($(date +%s) - start))
        echo "[$(date '+%H:%M:%S')] Still running: $label (${elapsed}s elapsed)"
      fi
    done
    set +e
    wait "$pid"
    status="$?"
    set -e
  fi

  elapsed=$(($(date +%s) - start))
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    die "$label timed out after ${elapsed}s"
  fi
  if [ "$status" -ne 0 ]; then
    echo "$label failed after ${elapsed}s with exit code ${status}" >&2
    return "$status"
  fi
  echo "$label completed in ${elapsed}s"
}

git_clone_retry() {
  local url="$1"
  local branch="$2"
  local dest="$3"
  local depth="${4:-1}"
  local args=()

  [ -n "$branch" ] && args+=(-b "$branch")
  [ "$depth" != "0" ] && args+=(--depth="$depth")

  rm -rf "$dest"
  log "Cloning $(basename "$url")"
  if run_with_timeout "$GIT_TIMEOUT" "git clone $(basename "$url")" git clone "${args[@]}" "$url" "$dest"; then
    return 0
  fi
  rm -rf "$dest"
  return 1
}

curl_fetch_retry() {
  local url="$1"
  local output="$2"

  rm -f "$output"
  if curl -fsSL "$url" -o "$output"; then
    return 0
  fi
  rm -f "$output"

  return 1
}

install_deps() {
  log "Installing build dependencies"

  # Detect package manager
  if command -v pacman >/dev/null 2>&1; then
    # Arch Linux
    local pkg_install="pacman -S --noconfirm"
    if [ "$(id -u)" -ne 0 ]; then
      require_cmd sudo || die "sudo is required but not found"
      pkg_install="sudo pacman -S --noconfirm"
    fi
    log "Installing Arch Linux dependencies via pacman"
    $pkg_install \
      base-devel git ccache python python-pip \
      ncurses openssl gmp mbedtls rust cargo go autoconf automake libtool patch make gcc gawk gettext \
      unzip file wget curl rsync zstd swig bc
  elif command -v apt-get >/dev/null 2>&1; then
    # Ubuntu/Debian
    if [ "$(id -u)" -eq 0 ]; then
      apt-get update
      apt-get install -y build-essential git ccache python3 python3-pip \
        libncurses5-dev libssl-dev libgmp3-dev libmbedtls-dev rustc cargo \
        golang-go autoconf automake libtool patch make gcc g++ gawk gettext \
        unzip file wget curl rsync zstd swig
    else
      require_cmd sudo || die "sudo is required but not found"
      DEBIAN_FRONTEND=noninteractive sudo -n apt-get update || {
        echo "WARNING: sudo apt-get update failed (passwordless sudo may not be configured in WSL)" >&2
        echo "To enable passwordless sudo in WSL, run: sudo visudo" >&2
        echo "Then add: $USER ALL=(ALL) NOPASSWD: /usr/bin/apt-get" >&2
        echo "Continuing without installing dependencies..." >&2
        return 0
      }
      DEBIAN_FRONTEND=noninteractive sudo -n apt-get install -y \
        build-essential git ccache python3 python3-pip \
        libncurses5-dev libssl-dev libgmp3-dev libmbedtls-dev rustc cargo \
        golang-go autoconf automake libtool patch make gcc g++ gawk gettext \
        unzip file wget curl rsync zstd swig || {
        echo "WARNING: sudo apt-get install failed" >&2
        echo "Continuing without installing dependencies..." >&2
      }
    fi
  else
    die "Neither apt-get nor pacman found. Please install dependencies manually."
  fi
}

check_environment() {
  log "Checking local build environment"
  sanitize_path
  for cmd in git curl make sed awk grep find tar xargs bash; do
    require_cmd "$cmd"
  done

  if [ "$(id -u)" -eq 0 ]; then
    export FORCE_UNSAFE_CONFIGURE="${FORCE_UNSAFE_CONFIGURE:-1}"
  fi

  if [ "$(uname -s)" != "Linux" ]; then
    die "OpenWrt builds require Linux. Run this script in WSL2 or a Linux host."
  fi

  local avail_gb
  avail_gb="$(df -BG "$ROOT_DIR" | awk 'NR==2 {gsub(/G/, "", $4); print $4}')"
  echo "Available disk at workspace: ${avail_gb:-unknown}GB"
  if [ -n "${avail_gb:-}" ] && [ "$avail_gb" -lt 20 ]; then
    echo "WARNING: OpenWrt builds are large; at least 20GB free space is recommended."
  fi
}

show_features() {
  log "Feature switches"
  cat <<EOF
Nikki=${ENABLE_NIKKI}
UPnP=${ENABLE_UPNP}
MosDNS=${ENABLE_MOSDNS}
DockerMan=${ENABLE_DOCKERMAN}
WireGuard=${ENABLE_WIREGUARD}
dufs=${ENABLE_DUFS}
IPsec=${ENABLE_IPSEC}
Original Modem=${ENABLE_ORIGINAL_MODEM}
QModem=${ENABLE_QMODEM}
QModem-Next=${ENABLE_QMODEM_NEXT}
QModem-Lua=${ENABLE_QMODEM_LUA}
Lucky=${ENABLE_LUCKY}
EOF
}

# ENFORCEMENT: QModem and the original luci-app-modem cannot ship together
# (see comment on ENABLE_ORIGINAL_MODEM). Resolve the conflict here before
# any feed install or .config write so downstream code sees a single
# consistent state. If the user explicitly set both, we surface a loud log.
resolve_modem_stack() {
  if is_true "$ENABLE_QMODEM" && is_true "$ENABLE_ORIGINAL_MODEM"; then
    echo "WARNING: ENABLE_QMODEM=true and ENABLE_ORIGINAL_MODEM=true are mutually exclusive."
    log "Auto-disabling ENABLE_ORIGINAL_MODEM (QModem supersedes luci-app-modem)"
    echo "  Override with: ENABLE_ORIGINAL_MODEM=false ENABLE_QMODEM=true"
    ENABLE_ORIGINAL_MODEM=false
  fi
  if is_true "$ENABLE_QMODEM_NEXT" && is_true "$ENABLE_QMODEM_LUA"; then
    echo "WARNING: ENABLE_QMODEM_NEXT=true and ENABLE_QMODEM_LUA=true are mutually exclusive."
    log "Auto-disabling ENABLE_QMODEM_LUA (qmodem-next supersedes lua qmodem)"
    ENABLE_QMODEM_LUA=false
  fi
  if ! is_true "$ENABLE_QMODEM_NEXT" && ! is_true "$ENABLE_QMODEM_LUA"; then
    if is_true "$ENABLE_QMODEM"; then
      echo "WARNING: ENABLE_QMODEM=true but neither *-next nor lua variant is enabled."
      log "Falling back to qmodem-next (default LuCI frontend)"
      ENABLE_QMODEM_NEXT=true
    fi
  fi
  export ENABLE_ORIGINAL_MODEM ENABLE_QMODEM_NEXT ENABLE_QMODEM_LUA
}

prepare_source() {
  log "Preparing ImmortalWrt source"
  cd "$ROOT_DIR"

  if [ ! -d "$SOURCE_DIR/.git" ] && [ ! -f "$SOURCE_DIR/.git" ]; then
    rm -rf "$SOURCE_DIR"
    git_clone_retry "$REPO_URL" "$REPO_BRANCH" "$SOURCE_DIR" 1
  else
    cd "$SOURCE_DIR"
    local current_branch
    current_branch="$(git branch --show-current)"
    if [ "$current_branch" != "$REPO_BRANCH" ]; then
      cd "$ROOT_DIR"
      rm -rf "$SOURCE_DIR"
      git_clone_retry "$REPO_URL" "$REPO_BRANCH" "$SOURCE_DIR" 1
    else
      if run_with_timeout "$GIT_TIMEOUT" "git fetch source" git fetch origin "$REPO_BRANCH"; then
        git reset --hard FETCH_HEAD
        git clean -fd
      else
        log "WARNING: git fetch failed; using existing $SOURCE_DIR checkout"
      fi
      cd "$ROOT_DIR"
    fi
  fi
}

prepare_feeds() {
  log "Preparing feeds"
  cd "$ROOT_DIR/$SOURCE_DIR"

  cp "$ROOT_DIR/feeds.conf.default" ./feeds.conf.default

  if ! is_true "$ENABLE_NIKKI"; then
    sed -i '/src-git nikki/d; /nikki/d' feeds.conf.default
  fi
  if ! is_true "$ENABLE_QMODEM"; then
    sed -i '/src-git qmodem/d; /qmodem/d' feeds.conf.default
  fi
  if ! is_true "$ENABLE_LUCKY"; then
    sed -i '/src-git lucky/d; /lucky/d' feeds.conf.default
  fi

  rm -rf tmp/.config* tmp/.packageinfo tmp/.targetinfo tmp/info tmp/.feeds* 2>/dev/null || true
  ! is_true "$ENABLE_NIKKI" && rm -rf feeds/nikki* package/feeds/nikki 2>/dev/null || true
  ! is_true "$ENABLE_QMODEM" && rm -rf feeds/qmodem* package/feeds/qmodem 2>/dev/null || true
  ! is_true "$ENABLE_LUCKY" && rm -rf feeds/lucky* package/feeds/lucky 2>/dev/null || true
  # NOTE: feeds/*.tmp (per-feed .packageinfo / .targetinfo caches) is NOT
  # removed here when SKIP_FEEDS_UPDATE=true. Removing them would force the
  # later `./scripts/feeds install -f <pkg>` to fail with "No feed for
  # package 'X' found" because the per-feed install command looks up
  # packages via feeds/<name>.index → feeds/<name>.tmp/.packageinfo. We
  # only clear feeds/*.tmp when we are about to regenerate them via a
  # fresh `./scripts/feeds update -a` (see the SKIP_FEEDS_UPDATE=false
  # branch below).

  ensure_libcrypt_compat_package

  if is_true "$SKIP_FEEDS_UPDATE"; then
    log "Skipping ./scripts/feeds update -a (per --skip-feeds-update)"
    # Ensure each enabled feed directory exists; if SKIP_FEEDS_UPDATE is
    # set and a previously-used feed (e.g. feeds/qmodem) is missing from
    # the checkout, fall back to a fresh clone so subsequent feed_install
    # calls succeed.
    if is_true "$ENABLE_NIKKI" && [ ! -d "feeds/nikki" ]; then
      mkdir -p feeds
      git_clone_retry "https://github.com/nikkinikki-org/OpenWrt-nikki.git" "main" "feeds/nikki" 1 || log "WARNING: unable to fetch Nikki feed; luci-app-nikki will be missing"
    fi
    if is_true "$ENABLE_QMODEM" && [ ! -d "feeds/qmodem" ]; then
      mkdir -p feeds
      git_clone_retry "https://github.com/FUjr/QModem.git" "main" "feeds/qmodem" 1 || log "WARNING: unable to fetch QModem feed; luci-app-qmodem(-next) and supporting qmodem packages will not be available"
    fi
    if is_true "$ENABLE_LUCKY" && [ ! -d "feeds/lucky" ]; then
      mkdir -p feeds
      git_clone_retry "https://github.com/gdy666/luci-app-lucky.git" "main" "feeds/lucky" 1 || log "WARNING: unable to fetch lucky feed; luci-app-lucky will be missing"
    fi
  else
    # Some feeds (e.g. nikki) may have local modifications that block git merge.
    # Stash them before update and restore after so local changes are preserved.
    log "Stashing local feed changes before update"
    # Now safe to clear per-feed .tmp caches — a fresh feeds update will
    # regenerate them. The SKIP_FEEDS_UPDATE=true branch above skips
    # this cleanup so the existing .tmp/.packageinfo remains usable.
    rm -rf feeds/*.tmp 2>/dev/null || true
    find feeds -mindepth 1 -maxdepth 1 -type d | while IFS= read -r feed_dir; do
      [ -d "$feed_dir/.git" ] && git -C "$feed_dir" stash 2>/dev/null || true
    done
    run_with_timeout "$FEEDS_TIMEOUT" "feeds update" ./scripts/feeds update -a || die "feeds update failed; refusing to continue with incomplete feeds"
    log "Restoring local feed changes"
    find feeds -mindepth 1 -maxdepth 1 -type d | while IFS= read -r feed_dir; do
      [ -d "$feed_dir/.git" ] && git -C "$feed_dir" stash pop 2>/dev/null || true
    done
  fi
  if is_true "$ENABLE_MOSDNS" || is_true "$ENABLE_NIKKI"; then
    install_golang_feed
  fi
  if is_true "$ENABLE_NIKKI" && [ ! -d "feeds/nikki" ]; then
    mkdir -p feeds
    git_clone_retry "https://github.com/nikkinikki-org/OpenWrt-nikki.git" "main" "feeds/nikki" 1 || die "Unable to fetch Nikki feed"
  fi
  if is_true "$ENABLE_QMODEM" && [ ! -d "feeds/qmodem" ]; then
    mkdir -p feeds
    git_clone_retry "https://github.com/FUjr/QModem.git" "main" "feeds/qmodem" 1 || log "WARNING: unable to fetch QModem feed; luci-app-qmodem(-next) and supporting qmodem packages will not be available"
  fi
  if is_true "$ENABLE_LUCKY" && [ ! -d "feeds/lucky" ]; then
    mkdir -p feeds
    git_clone_retry "https://github.com/gdy666/luci-app-lucky.git" "main" "feeds/lucky" 1 || log "WARNING: unable to fetch lucky feed; luci-app-lucky will be missing"
  fi
  # QModem upstream references kmod-mhi-wwan / kmod-mhi-wwan-ctrl /
  # kmod-mhi-wwan-mbim / kmod-mhi-pci-generic / kmod-qca-nss-drv, none of
  # which exist in immortalwrt-24.10. Patch the QModem tree right after the
  # clone and before ./scripts/feeds install -a so the WARNING lines about
  # "dependency on X, which does not exist" are suppressed (the warnings are
  # not fatal, but they spam CI logs and confuse users).
  if is_true "$ENABLE_QMODEM" && [ -d "feeds/qmodem" ]; then
    patch_qmodem_makefile
  fi
  run_with_timeout "$FEEDS_TIMEOUT" "feeds install all" ./scripts/feeds install -a -f || log "WARNING: feeds install -a reported errors; selected packages will be installed explicitly"
}

fix_qmi_driver() {
  local source_file="$1"
  [ -f "$source_file" ] || return 0
  sed -i 's/u64_stats_fetch_begin_irq/u64_stats_fetch_begin/g' "$source_file"
  sed -i 's/u64_stats_fetch_retry_irq/u64_stats_fetch_retry/g' "$source_file"
  if grep -q 'memcpy.*qmap_net->dev_addr.*real_dev->dev_addr' "$source_file"; then
    sed -i 's/memcpy[[:space:]]*(qmap_net->dev_addr,[[:space:]]*real_dev->dev_addr,[[:space:]]*ETH_ALEN);/eth_hw_addr_set(qmap_net, real_dev->dev_addr);/g' "$source_file"
  fi
  if grep -q 'memcpy.*->dev_addr' "$source_file"; then
    sed -i 's/memcpy[[:space:]]*(\([^,]*\)->dev_addr,[[:space:]]*\([^,]*\),[[:space:]]*ETH_ALEN);/dev_addr_set(\1, \2);/g' "$source_file" 2>/dev/null || true
  fi
}

# --- Go 1.24 compatibility -------------------------------------------------
# The sbwml feed builds with Go 1.24 (see install_golang_feed). Its
# mosdns "update-dependencies" patch bumps go.mod to `go 1.25.0` and pulls
# in golang.org/x/sys v0.42.0 (whose own go.mod declares `go 1.25.0`),
# neither of which build against the pinned Go 1.24 toolchain.
#
# Upstream IrineSistiana/mosdns v5.3.4 ships go.mod at `go 1.24.9`, already
# Go 1.24 compatible. So the only incompatibility is what patch 100 itself
# adds. We strip the go.mod/go.sum hunks from patch 100 (the only patch that
# touches those files) and let the upstream go.mod pass through untouched.
# The features added by patches 203-215 reference only mosdns packages +
# testify (already in go.mod), so they need no go.mod/go.sum changes either.
#
# A future patch 100 update that re-introduces a go.mod bump will be caught
# by the post-strip grep check in patch_mosdns_go124() and die loudly, so a
# silent Go 1.25+ module can never reach the build dir.

strip_patch_file_diffs() {
  local patch_file="$1"
  local file_pattern="$2"
  local tmp_patch
  tmp_patch="$(mktemp)"
  awk -v file_pattern="$file_pattern" '
    function flush_section() {
      if (in_section && keep_section) {
        printf "%s", section_block
      }
      in_section=0
      section_block=""
      keep_section=0
    }
    /^diff --git / {
      flush_section()
      in_section=1
      section_block=$0 ORS
      keep_section=($0 !~ file_pattern)
      next
    }
    /^--- a\// {
      flush_section()
      in_section=1
      section_block=$0 ORS
      keep_section=($0 !~ file_pattern)
      next
    }
    in_section {
      section_block=section_block $0 ORS
      next
    }
    { print }
    END {
      flush_section()
    }
  ' "$patch_file" > "$tmp_patch"
  mv "$tmp_patch" "$patch_file"
}

patch_mosdns_go124() {
  local patch_dir="package/mosdns/mosdns/patches"
  [ -d "$patch_dir" ] || return 0

  local deps_patch="$patch_dir/100-mosdns-update-dependencies.patch"
  if [ -f "$deps_patch" ]; then
    log "Stripping go.mod/go.sum hunks from mosdns update-dependencies patch"
    strip_patch_file_diffs "$deps_patch" '(^--- a/go[.](mod|sum)$| a/go[.](mod|sum) b/go[.](mod|sum)$)'
    if grep -Eq '^\+go 1\.(2[5-9]|[3-9][0-9])' "$deps_patch"; then
      die "mosdns update-dependencies patch still bumps go.mod after strip (upstream changed?)"
    fi
  fi

  rm -f "$patch_dir/999-fix-go-version-for-go124.patch"
  rm -rf build_dir/target-*/mosdns-* 2>/dev/null || true
}


patch_v2ray_geodata_downloads() {
  local geodata_makefile="package/v2ray-geodata/Makefile"
  [ -f "$geodata_makefile" ] || return 0

  local tmp_makefile
  tmp_makefile="$(mktemp)"
  awk '
    /^define Build\/Compile$/ {
      print "define Build/Compile"
      print "\t( cd $(PKG_BUILD_DIR); rm -f geoip.dat geosite.dat; download_dat() { output=\"$$$$1\"; shift; for url in \"$$$$@\"; do [ -n \"$$$$url\" ] || continue; curl -fL --retry 5 --retry-delay 2 --connect-timeout 20 \"$$$$url\" -o \"$$$$output.tmp\" && [ -s \"$$$$output.tmp\" ] && mv \"$$$$output.tmp\" \"$$$$output\" && return 0; rm -f \"$$$$output.tmp\"; done; echo \"Unable to download $$$$output\" >&2; return 1; }; download_dat geoip.dat $(GEOIP_URL); download_dat geosite.dat $(GEOSITE_URL); [ -s geoip.dat ] && [ -s geosite.dat ]; )"
      print "endef"
      collecting=1
      next
    }
    collecting {
      if ($0 == "endef") collecting=0
      next
    }
    { print }
  ' "$geodata_makefile" > "$tmp_makefile"
  mv "$tmp_makefile" "$geodata_makefile"

  rm -rf build_dir/target-*/v2ray-geodata 2>/dev/null || true
}

patch_mtwifi_apcli_bssid_budget() {
  local patch_file="$ROOT_DIR/patches/mtwifi-apcli-active-only.patch"
  [ -f "$patch_file" ] || return 0

  if patch -p1 --forward --dry-run < "$patch_file" >/dev/null 2>&1; then
    patch -p1 < "$patch_file"
  elif patch -p1 --reverse --dry-run < "$patch_file" >/dev/null 2>&1; then
    log "MTK WiFi APCLI active-only patch already applied"
  else
    die "Unable to apply MTK WiFi APCLI active-only patch"
  fi
}

# MTK HNAT (kmod-mediatek_hnat) offloads any TCP/UDP flow whose 5-tuple hits a
# hardware FOE entry without first checking whether the destination IP is a
# locally assigned address. For a wireless client the flow toward 192.168.1.1
# (the router's own LAN IP) can therefore be turned into a LAN->WAN hardware
# shortcut and forwarded by do_hnat_ge_to_ext()/dev_queue_xmit(), bypassing the
# local INPUT chain. Symptom: enabling HNAT makes WiFi clients unable to reach
# the LuCI/admin page even though wired LAN access keeps working.
#
# This patch adds a local-destination guard inside is_ppe_support_type(), the
# single gate used by every pre-routing hook (IPv4/IPv6/bridge), so traffic
# destined to a local address is never offloaded and instead follows the normal
# INPUT path. Forwarded LAN<->WAN traffic is unaffected because its destination
# is not RTN_LOCAL.
patch_mtk_hnat_local_dest() {
  local patch_file="$ROOT_DIR/patches/mtk-hnat-local-dest.patch"
  local source_file="target/linux/mediatek/files-6.6/drivers/net/ethernet/mediatek/mtk_hnat/hnat_nf_hook.c"
  [ -f "$patch_file" ] || return 0
  [ -f "$source_file" ] || { log "WARNING: HNAT source $source_file not found; skipping local-destination guard"; return 0; }

  if grep -q 'Never offload flows destined to a locally' "$source_file"; then
    log "MTK HNAT local-destination guard already applied"
    return 0
  fi

  if patch -p1 --forward --dry-run < "$patch_file" >/dev/null 2>&1; then
    log "Applying MTK HNAT local-destination guard"
    patch -p1 < "$patch_file"
  elif patch -p1 --reverse --dry-run < "$patch_file" >/dev/null 2>&1; then
    log "MTK HNAT local-destination guard already applied"
  else
    die "Unable to apply MTK HNAT local-destination guard patch (upstream driver changed?)"
  fi

  grep -q 'inet_addr_type(&init_net, iph->daddr) == RTN_LOCAL' "$source_file" || \
    die "MTK HNAT local-destination guard patch verification failed"
}

# QModem upstream Makefiles reference several kmod packages that are NOT
# present in immortalwrt-24.10's main repository:
#   - kmod-mhi-wwan, kmod-mhi-wwan-ctrl, kmod-mhi-wwan-mbim (Qualcomm MHI WWAN stack)
#   - kmod-mhi-pci-generic (Qualcomm MHI PCIe generic driver)
#   - kmod-qca-nss-drv (Qualcomm IPQ NSS driver)
# These are referenced under +PACKAGE_luci-app-qmodem_GENERIC_MHI_PCIe_DRIVER and
# +PACKAGE_luci-app-qmodem_NSS_MHI_PCIe_DRIVER conditionals (only when those
# LuCI options are enabled) plus in rmnet-nss. On mt798x (MediaTek Filogic)
# these drivers are irrelevant; we patch them out so OpenWrt's feeds install
# does not emit WARNING lines about non-existent dependencies and so the
# final firmware manifest is clean.
patch_qmodem_makefile() {
  local qmodem_dir="$ROOT_DIR/$SOURCE_DIR/feeds/qmodem"
  [ -d "$qmodem_dir" ] || return 0

  if grep -q 'kmod-mhi-wwan\b' "$qmodem_dir/application/qmodem/Makefile" 2>/dev/null; then
    log "Patching QModem core to drop absent kmod-mhi-wwan family (Qualcomm IPQ only)"
    sed -i \
      -e '/kmod-mhi-wwan \\$/d' \
      -e '/kmod-mhi-pci-generic \\$/d' \
      -e '/kmod-mhi-wwan-ctrl \\$/d' \
      -e '/kmod-mhi-wwan-mbim \\$/d' \
      "$qmodem_dir/application/qmodem/Makefile"
  fi

  # rmnet-nss references kmod-qca-nss-drv (Qualcomm IPQ NSS driver) — also
  # not in immortalwrt. Patch the depends clause so the WARNING is silenced
  # even when the user does not select the qmodem NSS MHI driver.
  if [ -f "$qmodem_dir/driver/nss/rmnet-nss/Makefile" ]; then
    if grep -q 'kmod-qca-nss-drv' "$qmodem_dir/driver/nss/rmnet-nss/Makefile" 2>/dev/null; then
      log "Patching rmnet-nss to drop absent kmod-qca-nss-drv (Qualcomm IPQ only)"
      sed -i 's/+kmod-qca-nss-drv//g' "$qmodem_dir/driver/nss/rmnet-nss/Makefile"
    fi
  fi
}

# mt_wifi7's sta_mgmt_assoc.c references pStaCfg->wpa_supplicant_info in the
# MTK hostapd block; that struct member only exists when APCLI_CFG80211_SUPPORT
# (or CONFIG_STA_SUPPORT) is defined (rtmp.h). Upstream now wraps every
# wpa_supplicant_info access in `#ifdef APCLI_CFG80211_SUPPORT`. Older
# checkouts required a build-time sed for this; the current driver already
# ships the guard, so this is now a verify-only check that fails loudly (via
# the compile error) if a future upstream change removes it.
patch_mtwifi7_sta_mgmt_assoc_hostapd_guard() {
  local f="package/mtk/drivers/mt_wifi7/src/mt_wifi/common/fsm/sta_mgmt_assoc.c"
  [ -f "$f" ] || return 0

  if grep -q '#ifdef APCLI_CFG80211_SUPPORT' "$f"; then
    log "mt_wifi7 sta_mgmt_assoc.c wpa_supplicant_info guarded by APCLI_CFG80211_SUPPORT"
    return 0
  fi

  log "WARNING: $f is missing the APCLI_CFG80211_SUPPORT guard; AP-only build may fail"
}

patch_mtk_wifi_utility_rbus_for_h5000m() {
  local rbus_patch="target/linux/mediatek/patches-6.6/0101-add-mtk-wifi-utility-rbus.patch"
  [ -f "$rbus_patch" ] || return 0

  if grep -q '^+obj-y[[:space:]]*+=[[:space:]]*wifi_utility/' "$rbus_patch"; then
    log "Making MTK wifi_utility rbus optional for H5000M PCIe WiFi"
    sed -i 's/^+obj-y[[:space:]]*+=[[:space:]]*wifi_utility\//+obj-$(CONFIG_MTK_WIFI_UTILITY_RBUS) += wifi_utility\//g' "$rbus_patch"
  fi

  grep -q '^+obj-$(CONFIG_MTK_WIFI_UTILITY_RBUS)[[:space:]]*+=[[:space:]]*wifi_utility/' "$rbus_patch" || \
    die "MTK wifi_utility rbus patch guard verification failed"
}

ensure_libcrypt_compat_package() {
  local pkg_dir="package/libs/libcrypt-compat"
  local pkg_makefile="$pkg_dir/Makefile"

  if grep -Rqs 'Package/libcrypt-compat' package feeds 2>/dev/null; then
    return 0
  fi

  log "Adding libcrypt-compat compatibility package stub"
  mkdir -p "$pkg_dir"
  cat > "$pkg_makefile" <<'EOF'
include $(TOPDIR)/rules.mk

PKG_NAME:=libcrypt-compat
PKG_RELEASE:=1
PKG_LICENSE:=Public-Domain

include $(INCLUDE_DIR)/package.mk

define Package/libcrypt-compat
  SECTION:=libs
  CATEGORY:=Libraries
  TITLE:=libcrypt compatibility provider
  DEPENDS:=@USE_GLIBC
  PKGARCH:=all
endef

define Package/libcrypt-compat/description
Compatibility provider for packages that reference libcrypt-compat on glibc builds.
Musl-based targets do not select this package, but its definition keeps package
dependency scanning consistent with newer upstream Makefiles.
endef

define Build/Compile
endef

define Package/libcrypt-compat/install
endef

$(eval $(call BuildPackage,libcrypt-compat))
EOF
}

verify_mtwifi_patch() {
  local cfg_file="package/mtk/applications/mtwifi-cfg/files/mtwifi-cfg/mtwifi_cfg"
  local netifd_file="package/mtk/applications/mtwifi-cfg/files/netifd/mtwifi.sh"

  [ -f "$cfg_file" ] || die "Missing mtwifi_cfg after source update"
  [ -f "$netifd_file" ] || die "Missing netifd mtwifi.sh after source update"

  grep -q 'function vif_is_enabled' "$cfg_file" || die "MTK WiFi patch verification failed: vif_is_enabled missing"
  grep -q 'function sorted_vif_indices' "$cfg_file" || die "MTK WiFi patch verification failed: sorted_vif_indices missing"
  grep -q 'dats.BssidNum = effective_bssid_num' "$cfg_file" || die "MTK WiFi patch verification failed: dynamic BssidNum missing"
  grep -q 'resolve_apcli_macaddr' "$cfg_file" || die "MTK WiFi patch verification failed: APCLI MAC resolver missing"
  # Check that disabled guard exists within each function: disabled on one line, return on the next
  awk '/mtwifi_vif_ap_set_data\(\)/,/^}/ { if (/disabled/) ap_disabled=1; if (ap_disabled && /^[[:space:]]*\}/) { ap_ok=1; exit 0 } } END { exit(ap_ok ? 0 : 1) }' "$netifd_file" || die "MTK WiFi patch verification failed: AP set_data disabled guard missing"
  awk '/mtwifi_vif_sta_set_data\(\)/,/^}/ { if (/disabled/) sta_disabled=1; if (sta_disabled && /^[[:space:]]*\}/) { sta_ok=1; exit 0 } } END { exit(sta_ok ? 0 : 1) }' "$netifd_file" || die "MTK WiFi patch verification failed: STA set_data disabled guard missing"
}

install_golang_feed() {
  local golang_dir="feeds/packages/lang/golang"
  golang_feed_is_go124() {
    [ -f "$golang_dir/golang/Makefile" ] && grep -Eq 'PKG_VERSION:=1\.24\.|GO_VERSION[^:=]*:?=1\.24(\.|$)' "$golang_dir/golang/Makefile"
  }
  clean_stale_golang_host() {
    local go_bin go_version
    for go_bin in staging_dir/hostpkg/bin/go staging_dir/host/bin/go; do
      [ -x "$go_bin" ] || continue
      go_version="$($go_bin version 2>/dev/null || true)"
      case "$go_version" in
        *' go1.24.'*) return 0 ;;
        *' go1.'*)
          log "Removing stale host Go toolchain: $go_version"
          rm -rf \
            staging_dir/hostpkg/bin/go staging_dir/hostpkg/bin/gofmt staging_dir/hostpkg/lib/go \
            staging_dir/host/bin/go staging_dir/host/bin/gofmt staging_dir/host/lib/go \
            build_dir/hostpkg/golang-* build_dir/host/golang-* build_dir/host/go-* \
            tmp/.packageinfo tmp/info/.packageinfo* tmp/.config-package.in 2>/dev/null || true
          return 0
          ;;
      esac
    done
  }

  if ! golang_feed_is_go124; then
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    log "Installing Go 1.24 feed for Go packages"
    if ! git_clone_retry https://github.com/sbwml/packages_lang_golang 24.x "$tmp_dir" 1; then
      rm -rf "$tmp_dir"
      die "Unable to clone packages_lang_golang 24.x"
    fi
    mkdir -p "$(dirname "$golang_dir")"
    rm -rf "$golang_dir"
    mv "$tmp_dir" "$golang_dir"
  fi

  [ -f "$golang_dir/golang/Makefile" ] && [ -f "$golang_dir/golang-package.mk" ] || die "packages_lang_golang repository layout changed"
  golang_feed_is_go124 || die "packages_lang_golang 24.x does not provide Go 1.24"

  rm -rf package/feeds/packages/golang
  mkdir -p package/feeds/packages
  ln -s ../../../feeds/packages/lang/golang/golang package/feeds/packages/golang
  clean_stale_golang_host
  rm -rf tmp/.packageinfo tmp/info/.packageinfo* tmp/.config-package.in 2>/dev/null || true
}

apply_package_fixes() {
  log "Applying package fixes"
  cd "$ROOT_DIR/$SOURCE_DIR"

  patch_mtk_wifi_utility_rbus_for_h5000m
  patch_mtwifi_apcli_bssid_budget
  verify_mtwifi_patch
  patch_mtk_hnat_local_dest
  patch_mtwifi7_sta_mgmt_assoc_hostapd_guard
  if is_true "$ENABLE_QMODEM"; then
    patch_qmodem_makefile
  fi

  local ebtables_makefile="package/network/utils/ebtables/Makefile"
  if [ -f "$ebtables_makefile" ] && grep -qE 'git(://|s://git\.)netfilter\.org/ebtables' "$ebtables_makefile"; then
    log "Patching ebtables Makefile to use GitHub mirror"
    sed -i 's|https://git.netfilter.org/ebtables|https://github.com/netfilter/ebtables.git|g' "$ebtables_makefile"
    sed -i 's|git://git.netfilter.org/ebtables|https://github.com/netfilter/ebtables.git|g' "$ebtables_makefile"
    sed -i 's|^PKG_MIRROR_HASH:=.*|PKG_MIRROR_HASH:=skip|g' "$ebtables_makefile"
  fi

  fix_qmi_driver "package/mtk/applications/5g-modem/fibocom_QMI_WWAN/qmi_wwan_f.c"
  fix_qmi_driver "package/mtk/applications/5g-modem/fibocom_QMI_WWAN/src/qmi_wwan_f.c"
  fix_qmi_driver "package/mtk/applications/5g-modem/quectel_QMI_WWAN/qmi_wwan_q.c"
  fix_qmi_driver "package/mtk/applications/5g-modem/quectel_QMI_WWAN/src/qmi_wwan_q.c"
  fix_qmi_driver "package/mtk/applications/5g-modem/simcom_QMI_WWAN/qmi_wwan_s.c"
  fix_qmi_driver "package/mtk/applications/5g-modem/simcom_QMI_WWAN/src/qmi_wwan_s.c"

  if [ -d "feeds/luci/applications/luci-app-modem" ] || [ -d "package/feeds/luci/luci-app-modem" ]; then
    # upstream luci-app-modem supports standard QMI/ModemManager modems,
    # including Quectel RG501Q-EU/RM5xxQ series. No patching required.
    log "luci-app-modem detected; using upstream ModemManager for 5G modems"
  fi

  # QModem ships its own ndisc6 / rdisc6 / traceroute6 / rdnssd under
  # feeds/qmodem/application/ndisc6/Makefile (PKG_NAME:=ndisc6). The upstream
  # mt7987_mt7992.config ships the same package at
  # package/mtk/applications/5g-modem/ndisc/ as a core repository package.
  # When both are present the OpenWrt Kconfig parser emits a
  # "recursive dependency detected!" error in tmp/.config-package.in because
  # PACKAGE_ndisc6 appears twice (one source-Makefile in package/feeds/qmodem,
  # one in package/mtk/applications/5g-modem/ndisc). The build still produces
  # a working .config but the Kconfig error pollutes CI logs. We always drop
  # the mt798x fork; feeds/packages net/ndisc6 or QModem's own copy provides
  # PACKAGE_ndisc6 instead.
  if [ -d "package/mtk/applications/5g-modem/ndisc" ]; then
    log "Removing duplicate ndisc6 provider at package/mtk/applications/5g-modem/ndisc"
    rm -rf package/mtk/applications/5g-modem/ndisc
  fi

  if is_true "$ENABLE_MOSDNS"; then
    rm -rf \
      feeds/packages/net/mosdns \
      feeds/packages/net/v2ray-geodata \
      package/feeds/packages/mosdns \
      package/feeds/packages/v2ray-geodata \
      package/feeds/packages/v2ray-geoip \
      package/feeds/packages/v2ray-geosite 2>/dev/null || true
    [ ! -d "package/mosdns" ] && git_clone_retry https://github.com/sbwml/luci-app-mosdns v5 package/mosdns 1
    patch_mosdns_go124
    [ ! -d "package/v2ray-geodata" ] && git_clone_retry https://github.com/sbwml/v2ray-geodata "" package/v2ray-geodata 1
    patch_v2ray_geodata_downloads
  fi

  rm -rf package/feeds/packages/{exim,onionshare-cli,python-zope-event,python-zope-interface,python-gevent,python-twisted} 2>/dev/null || true

  if is_true "$ENABLE_NIKKI"; then
    rm -rf feeds/nikki/mihomo-alpha package/feeds/nikki/mihomo-alpha 2>/dev/null || true
    [ -f "feeds/nikki/mihomo-meta/Makefile" ] && sed -i '/^[[:space:]]*CONFLICTS:=mihomo-alpha/d' "feeds/nikki/mihomo-meta/Makefile" || true
    [ -f "package/feeds/nikki/mihomo-meta/Makefile" ] && sed -i '/^[[:space:]]*CONFLICTS:=mihomo-alpha/d' "package/feeds/nikki/mihomo-meta/Makefile" || true
    rm -rf tmp/.config* tmp/.packageinfo tmp/info/.packageinfo* 2>/dev/null || true
  fi

  [ -f "package/mtk/drivers/mt_hwifi/Makefile" ] && sed -i 's/+kmod-mt_wifi_osal//g' "package/mtk/drivers/mt_hwifi/Makefile" || true

  # luci-app-turboacc-mtk and luci-app-Airpifanctrl are not in the upstream
  # feeds wired up in feeds.conf.default (immortalwrt-24.10 + openwrt routing +
  # telephony + nikki + qmodem). Without these clones, both CONFIG_PACKAGE
  # lines in h5000m.extra.config get silently dropped by make defconfig, so
  # the LuCI Network Acceleration / Fan control panels are absent even
  # though .config requests them.
  #
  # Both apps are pure LuCI + UCI; turboacc toggles kernel HNAT/SFE/Shortcut
  # flags via UCI -> sysfs and exposes buttons to clear conntrack / reset
  # the offload engine; Airpifanctrl fans out PWM via sysfs. So we can drop
  # them under package/mtk/applications/<name>/ and they will be picked up
  # by ./scripts/feeds install as plain package directories.
  if [ ! -d "package/mtk/applications/luci-app-turboacc-mtk" ]; then
    rm -rf /tmp/luci-app-turboacc-mtk
    git_clone_retry https://github.com/hanwckf/immortalwrt-mt798x.git master /tmp/luci-app-turboacc-mtk 1 || \
      log "WARNING: failed to clone luci-app-turboacc-mtk; LuCI network acceleration panel will be missing"
    if [ -d "/tmp/luci-app-turboacc-mtk/package/mtk/applications/luci-app-turboacc-mtk" ]; then
      mkdir -p package/mtk/applications
      cp -r /tmp/luci-app-turboacc-mtk/package/mtk/applications/luci-app-turboacc-mtk \
        package/mtk/applications/luci-app-turboacc-mtk
    fi
    rm -rf /tmp/luci-app-turboacc-mtk
  fi
  if [ ! -d "package/mtk/applications/luci-app-Airpifanctrl" ]; then
    rm -rf /tmp/luci-app-Airpifanctrl
    # Airpifanctrl lived in the older padavanonly/immortalwrt-mt798x-6.6
    # branch; fetch that repo and copy the application subdir.
    git_clone_retry https://github.com/padavanonly/immortalwrt-mt798x-6.6.git mt798x-mt799x-6.6-mtwifi /tmp/luci-app-Airpifanctrl 1 || \
      log "WARNING: failed to clone luci-app-Airpifanctrl; LuCI fan control panel will be missing"
    if [ -d "/tmp/luci-app-Airpifanctrl/package/mtk/applications/luci-app-Airpifanctrl" ]; then
      mkdir -p package/mtk/applications
      cp -r /tmp/luci-app-Airpifanctrl/package/mtk/applications/luci-app-Airpifanctrl \
        package/mtk/applications/luci-app-Airpifanctrl
    fi
    rm -rf /tmp/luci-app-Airpifanctrl
  fi
}

feed_install_pkg() {
  local pkg="$1"
  run_with_timeout "$FEEDS_TIMEOUT" "feeds install $pkg" ./scripts/feeds install -f "$pkg" || die "Unable to install feed package: $pkg"
}

require_package_file() {
  local feature_name="$1"
  local file_path="$2"
  [ -f "$file_path" ] || die "$feature_name required package file is missing: $file_path"
}

install_selected_packages() {
  log "Installing selected feed packages"
  cd "$ROOT_DIR/$SOURCE_DIR"

  if is_true "$ENABLE_NIKKI"; then
    feed_install_pkg nikki
    feed_install_pkg luci-app-nikki
    feed_install_pkg mihomo-meta

    # Disable test_profile to avoid mihomo MMDB download at startup (pure-LAN fails with DNS error)
    # Handle any quoting style: 'test_profile' '1', "test_profile" "1", test_profile 1
    local nikki_conf="feeds/nikki/nikki/files/nikki.conf"
    if [ -f "$nikki_conf" ]; then
      sed -i \
        -e "s/\(option[[:space:]]\+test_profile[[:space:]]\+\)[r'\"][01]['\"]/\10/" \
        -e "s/\(option[[:space:]]\+test_profile[[:space:]]\+\)1\($\)/\10/" \
        "$nikki_conf"
    fi

    # Nikki/mihomo stability: increase timeouts to handle occasional connection issues
    local nikki_init="feeds/nikki/nikki/files/etc/init.d/nikki"
    if [ -f "$nikki_init" ]; then
      # Backup original init script
      cp "$nikki_init" "$nikki_init.bak"
      # Add stability environment variables at the top
      sed -i '1i\
# Nikki stability: increase timeouts for flaky connections\
export MIHOMO_DNS_TIMEOUT="10"\
export MIHOMO_POOL_TIMEOUT="300"\
export MIHOMO_TCP_KEEPALIVE="1"\
' "$nikki_init"
      log "Nikki stability overrides applied"
    fi
  fi

  if is_true "$ENABLE_UPNP"; then
    feed_install_pkg miniupnpd-nftables
    feed_install_pkg luci-app-upnp
  fi

  if is_true "$ENABLE_QMODEM"; then
    # QModem packages live at feeds/qmodem/<package>/ (top-level package
    # directory layout). feed_install_pkg wires them into
    # package/feeds/qmodem/ via ./scripts/feeds install -f so make defconfig
    # can resolve CONFIG_PACKAGE_luci-app-qmodem-*. Default to *-next.
    feed_install_pkg qmodem
    feed_install_pkg ubus-at-daemon
    feed_install_pkg tom_modem
    feed_install_pkg sms-tool_q
    feed_install_pkg modem_scan
    feed_install_pkg quectel-CM-5G-M || true
    if is_true "$ENABLE_QMODEM_NEXT"; then
      feed_install_pkg luci-app-qmodem-next || log "WARNING: luci-app-qmodem-next not available in feed (upstream renamed?)"
      feed_install_pkg sms-forwarder-next || true
    fi
    if is_true "$ENABLE_QMODEM_LUA"; then
      feed_install_pkg luci-app-qmodem || true
    fi
  fi

  if is_true "$ENABLE_MOSDNS"; then
    require_package_file "MosDNS LuCI" "package/mosdns/luci-app-mosdns/Makefile"
    require_package_file "MosDNS core" "package/mosdns/mosdns/Makefile"
    require_package_file "MosDNS v2ray geodata" "package/v2ray-geodata/Makefile"
  fi

  if is_true "$ENABLE_LUCKY"; then
    feed_install_pkg lucky
    feed_install_pkg luci-app-lucky
  fi

  rm -rf tmp/.config* tmp/.packageinfo tmp/info/.packageinfo* 2>/dev/null || true
}

config_enable() {
  local symbol="$1"
  if ./scripts/config --file .config -e "$symbol" 2>/dev/null; then
    :
  elif grep -q "^CONFIG_${symbol}=" .config || grep -q "^# CONFIG_${symbol} is not set" .config; then
    sed -i "/^CONFIG_${symbol}=/d; /^# CONFIG_${symbol} is not set/d" .config
    echo "CONFIG_${symbol}=y" >> .config
  else
    echo "CONFIG_${symbol}=y" >> .config
  fi
}

# Set a config symbol to a specific value (not just y/n). Useful for int/string
# configs like CONFIG_MTK_HWIFI_MT7992_RRO_MODE=4.
config_set_symbol() {
  local symbol="$1"
  local value="$2"
  if grep -q "^CONFIG_${symbol}=" .config; then
    sed -i "s|^CONFIG_${symbol}=.*|CONFIG_${symbol}=${value}|" .config
  elif grep -q "^# CONFIG_${symbol} is not set" .config; then
    sed -i "/^# CONFIG_${symbol} is not set/d" .config
    echo "CONFIG_${symbol}=${value}" >> .config
  else
    echo "CONFIG_${symbol}=${value}" >> .config
  fi
}

config_disable() {
  local symbol="$1"
  if ./scripts/config --file .config -d "$symbol" 2>/dev/null; then
    :
  elif grep -q "^CONFIG_${symbol}=" .config || grep -q "^# CONFIG_${symbol} is not set" .config; then
    sed -i "/^CONFIG_${symbol}=/d; /^# CONFIG_${symbol} is not set/d" .config
    echo "# CONFIG_${symbol} is not set" >> .config
  else
    echo "# CONFIG_${symbol} is not set" >> .config
  fi
}

enable_upnp_stack_config() {
  config_enable PACKAGE_luci-app-upnp
  config_enable PACKAGE_luci-i18n-upnp-zh-cn
  config_enable PACKAGE_miniupnpd-nftables
  config_enable PACKAGE_rpcd-mod-ucode
  config_enable PACKAGE_libcap-ng
  config_enable PACKAGE_libmnl
  config_enable PACKAGE_libuuid
  config_enable PACKAGE_libnftnl
}

# Enable the modem stack (original luci-app-modem and/or QModem).
#
# The original luci-app-modem (Siriling 1.4.5) has a comprehensive LUCI_DEPENDS
# that is auto-promoted to DEPENDS by feeds/luci/luci.mk, so the generic
# USB/PCIe QMI modules (kmod-usb-net-qmi-wwan, kmod-usb-serial-option,
# kmod-pcie_mhi, kmod-usb-net-cdc-mbim, quectel-CM-5G, sms-tool, ...) are
# pulled in automatically. However:
#   1. Quectel 5G modules (RG501Q-EU / RM5xxQ series) need vendor-specific
#      QMI drivers. There are two sources:
#        - feeds/packages/kernel/{quectel-qmi-wwan,fibocom-qmi-wwan}  → CONFIG_PACKAGE_kmod-usb-net-qmi-wwan-{quectel,fibocom}
#        - FUjr/QModem driver/{quectel,fibocom,meig}_QMI_WWAN         → CONFIG_PACKAGE_kmod-qmi_wwan_{q,f,m}
#      Both expose the SAME kernel module name (qmi_wwan_q.ko, qmi_wwan_f.ko);
#      loading both at boot causes a duplicate-module panic, so we must
#      pick exactly one source per stack and stick to it.
#   2. The PCI modem path needs kmod-mhi-wwan-{ctrl,mbim} which the upstream
#      mt7987_mt7992.config explicitly disables.
#   3. For QModem-based deployment (FUjr/QModem), the package needs
#      modemmanager + modemmanager-rpcd + luci-proto-modemmanager which are
#      all `# is not set` in the upstream base.config, plus dbus + glib2.
# This function forces all of those =y regardless of upstream base.config
# defaults, and verifies post-defconfig that the critical kernel modules
# actually survived dependency resolution.
enable_modem_stack_config() {
  # Generic USB/PCIe QMI / serial infrastructure. Covered by LUCI_DEPENDS
  # for luci-app-modem, but we force =y so a base.config flip does not
  # silently drop them when QModem is selected (which has no LUCI_DEPENDS).
  config_enable PACKAGE_kmod-usb-core
  config_enable PACKAGE_kmod-usb-ehci
  config_enable PACKAGE_kmod-usb-xhci-hcd
  config_enable PACKAGE_kmod-usb-xhci-mtk
  config_enable PACKAGE_kmod-usb2
  config_enable PACKAGE_kmod-usb3
  config_enable PACKAGE_kmod-usb-ohci
  config_enable PACKAGE_kmod-usb-net
  config_enable PACKAGE_kmod-usb-net-qmi-wwan
  config_enable PACKAGE_kmod-usb-net-cdc-ether
  config_enable PACKAGE_kmod-usb-net-cdc-mbim
  config_enable PACKAGE_kmod-usb-net-cdc-ncm
  config_enable PACKAGE_kmod-usb-net-rndis
  config_enable PACKAGE_kmod-usb-wdm
  config_enable PACKAGE_kmod-usb-serial
  config_enable PACKAGE_kmod-usb-serial-option
  config_enable PACKAGE_kmod-usb-serial-qualcomm
  config_enable PACKAGE_kmod-usb-serial-wwan
  config_enable PACKAGE_kmod-usb-sierrawireless
  config_enable PACKAGE_kmod-usb-acm
  config_enable PACKAGE_kmod-pcie_mhi
  config_enable PACKAGE_kmod-ppp-synctty
  # USB Mass Storage (needed for firmware update sticks / external storage)
  config_enable PACKAGE_kmod-usb-storage
  config_enable PACKAGE_kmod-usb-storage-extras
  config_enable PACKAGE_kmod-usb-storage-uas
  config_enable PACKAGE_kmod-nls-base
  config_enable PACKAGE_kmod-nls-cp437
  config_enable PACKAGE_kmod-nls-iso8859-1
  config_enable PACKAGE_kmod-nls-utf8
  # Network stack
  config_enable PACKAGE_kmod-mii
  config_enable PACKAGE_kmod-libphy
  config_enable PACKAGE_kmod-phylink
  config_enable PACKAGE_kmod-macvlan
  config_enable PACKAGE_kmod-ppp
  config_enable PACKAGE_kmod-pppoe
  config_enable PACKAGE_kmod-pppox
  config_enable PACKAGE_kmod-slhc
  config_enable PACKAGE_kmod-mppe
  # Generic netfilter / nftables building blocks for fw4 + QModem
  config_enable PACKAGE_kmod-nf-conntrack
  config_enable PACKAGE_kmod-nf-conntrack6
  config_enable PACKAGE_kmod-nf-conntrack-netlink
  config_enable PACKAGE_kmod-nf-flow
  config_enable PACKAGE_kmod-nf-ipt
  config_enable PACKAGE_kmod-nf-nat
  config_enable PACKAGE_kmod-nf-nathelper
  config_enable PACKAGE_kmod-nf-nathelper-extra
  config_enable PACKAGE_kmod-nf-log
  config_enable PACKAGE_kmod-nf-log6
  config_enable PACKAGE_kmod-nf-reject
  config_enable PACKAGE_kmod-nf-reject6
  config_enable PACKAGE_kmod-nfnetlink
  config_enable PACKAGE_kmod-nft-core
  config_enable PACKAGE_kmod-nft-compat
  config_enable PACKAGE_kmod-nft-fib
  config_enable PACKAGE_kmod-nft-nat
  config_enable PACKAGE_kmod-nft-offload
  config_enable PACKAGE_kmod-ipt-core
  config_enable PACKAGE_kmod-ebtables
  # WiFi cfg80211 + kernel crypto (needed for WPA3/Saikai crypto)
  config_enable PACKAGE_kmod-cfg80211
  config_enable PACKAGE_kmod-crypto-aead
  config_enable PACKAGE_kmod-crypto-hash
  config_enable PACKAGE_kmod-crypto-hmac
  config_enable PACKAGE_kmod-crypto-sha256
  config_enable PACKAGE_kmod-crypto-sha512
  config_enable PACKAGE_kmod-crypto-sha1
  config_enable PACKAGE_kmod-crypto-md5
  config_enable PACKAGE_kmod-crypto-sha3
  config_enable PACKAGE_kmod-crypto-des
  config_enable PACKAGE_kmod-crypto-ecb
  config_enable PACKAGE_kmod-crypto-null
  config_enable PACKAGE_kmod-crypto-arc4
  config_enable PACKAGE_kmod-crypto-manager
  config_enable PACKAGE_kmod-crypto-user
  config_enable PACKAGE_kmod-crypto-rng
  config_enable PACKAGE_kmod-crypto-authenc
  config_enable PACKAGE_kmod-crypto-crc32c
  # Filesystem modules for USB / SD storage
  config_enable PACKAGE_kmod-fs-exfat
  config_enable PACKAGE_kmod-fs-ext4
  config_enable PACKAGE_kmod-fs-vfat
  config_enable PACKAGE_kmod-fs-ntfs3
  # Misc kernel infrastructure
  config_enable PACKAGE_kmod-gpio-button-hotplug
  config_enable PACKAGE_kmod-leds-gpio
  config_enable PACKAGE_kmod-hwmon-core
  config_enable PACKAGE_kmod-i2c-core
  config_enable PACKAGE_kmod-lib-crc16
  config_enable PACKAGE_kmod-lib-crc32c
  config_enable PACKAGE_kmod-lib-crc-ccitt
  config_enable PACKAGE_kmod-lib-textsearch
  config_enable PACKAGE_kmod-sched-core
  config_enable PACKAGE_kmod-scsi-core
  config_enable PACKAGE_kmod-asn1-decoder
  config_enable PACKAGE_kmod-ifb
  # TCP BBR (goodputs Nikki / MosDNS)
  config_enable PACKAGE_kmod-tcp-bbr
  # ---- Original luci-app-modem (Siriling) — only when not running QModem ----
  if is_true "$ENABLE_ORIGINAL_MODEM"; then
    config_enable PACKAGE_luci-app-modem
    config_enable PACKAGE_luci-i18n-modem-zh-cn
    # Generic Quectel/Fibocom QMI drivers from immortalwrt feeds (these
    # conflict with QModem's vendor drivers, hence the mutual exclusion
    # enforced in resolve_modem_stack()).
    config_enable PACKAGE_kmod-usb-net-qmi-wwan-quectel
    config_enable PACKAGE_kmod-usb-net-qmi-wwan-fibocom
    # Dialer + tools used by luci-app-modem
    config_enable PACKAGE_quectel-CM-5G
    config_enable PACKAGE_sms-tool
    config_enable PACKAGE_bc
    config_enable PACKAGE_jq
    config_enable PACKAGE_ndisc6
    config_enable PACKAGE_rdisc6
    config_enable PACKAGE_usbutils
    config_enable PACKAGE_pciutils
    config_enable PACKAGE_pciids
  fi
  # ---- QModem (FUjr) — only when not running the original modem ----
  if is_true "$ENABLE_QMODEM"; then
    # Pick exactly one frontend. ENABLE_QMODEM_NEXT wins by default;
    # ENABLE_QMODEM_LUA can be opted in if a user needs the classic Lua UI.
    if is_true "$ENABLE_QMODEM_NEXT"; then
      config_enable PACKAGE_luci-app-qmodem-next
      config_enable PACKAGE_luci-i18n-qmodem-next-zh-cn
    fi
    if is_true "$ENABLE_QMODEM_LUA"; then
      config_enable PACKAGE_luci-app-qmodem
      config_enable PACKAGE_luci-i18n-qmodem-zh-cn
    fi
    # Core QModem package (always required regardless of which UI).
    config_enable PACKAGE_qmodem
    # QModem ships vendor-specific QMI drivers under driver/ that match
    # kmod-qmi_wwan_{q,f,s}. Use ONLY QModem's drivers when QModem is on
    # (resolve_modem_stack guarantees the original-modem path is off, so
    # the immortalwrt feeds quectel-qmi-wwan / fibocom-qmi-wwan packages
    # are NOT selected here; selecting both would duplicate qmi_wwan_q.ko).
    config_enable PACKAGE_kmod-qmi_wwan_q
    config_enable PACKAGE_kmod-qmi_wwan_f
    config_enable PACKAGE_kmod-qmi_wwan_s
    # qmodem 核心包硬依赖（来自 feeds/qmodem/application/qmodem/Makefile）
    config_enable PACKAGE_ubus-at-daemon
    config_enable PACKAGE_tom_modem
    config_enable PACKAGE_sms-tool_q
    config_enable PACKAGE_modem_scan
    config_enable PACKAGE_terminfo
    config_enable PACKAGE_xxd
    config_enable PACKAGE_coreutils-stat
    # luci-app-qmodem-next 额外依赖 sms-forwarder-next
    config_enable PACKAGE_sms-forwarder-next
    # luci-app-qmodem (Lua) / luci-app-qmodem-next (JS) 通用运行时依赖
    config_enable PACKAGE_luci-compat
    # luci-app-qmodem (Lua) IPv6 ND 工具 (Makefile 中有 ndisc6 / rdisc6 选项)
    if is_true "$ENABLE_QMODEM_LUA"; then
      config_enable PACKAGE_ndisc6
    fi
    # ModemManager + libqmi + libmbim are required by QModem's mbim/qmi
    # helpers. dbus + glib2 are hard ModemManager build dependencies.
    config_enable PACKAGE_dbus
    config_enable PACKAGE_libdbus
    config_enable PACKAGE_glib2
    config_enable PACKAGE_jansson
    config_enable PACKAGE_libqmi
    config_enable PACKAGE_libmbim
    config_enable PACKAGE_qmi-utils
    config_enable PACKAGE_modemmanager
    config_enable PACKAGE_modemmanager-rpcd
    config_enable PACKAGE_luci-proto-modemmanager
    # uqmi is the legacy userspace QMI tool used by QModem's netifd procd
    # helper scripts even when ModemManager is the primary controller.
    config_enable PACKAGE_uqmi
    # QModem 推荐：Tom 定制版拨号工具 quectel-CM-5G-M（包含在 QModem 仓库）
    config_enable PACKAGE_quectel-CM-5G-M
  fi
}

enable_h5000m_wifi_driver_config() {
  config_enable USE_RFKILL
  config_enable PACKAGE_blkid
  config_enable PACKAGE_kmod-mt_wifi_cmn
  config_enable PACKAGE_kmod-mt_wifi7
  config_enable PACKAGE_kmod-mt_hwifi
  # MTK HWIFI core configuration - aligned with upstream mt7987_mt7992.defconfig
  config_enable MTK_HWIFI_PCI_SUPPORT
  config_enable MTK_HWIFI_CONNAC_IF_SUPPORT
  config_enable MTK_HWIFI_WED_SUPPORT
  config_enable MTK_HWIFI_MT7992
  config_enable MTK_HWIFI_MT799A
  # MT7992 specific tuning parameters (from upstream) - these need specific values, not just =y
  config_set_symbol MTK_HWIFI_MT7992_RRO_MODE 4
  config_set_symbol MTK_HWIFI_MT7992_OPTION_TYPE 0
  config_set_symbol MTK_HWIFI_MT7992_INTR_OPTION_SET 0
  # RX processing configuration
  config_enable MTK_HWIFI_RX_PROCESS_WORKQUEUE
  # MTK WIFI7 driver configuration - fully aligned with upstream mt7987_mt7992.defconfig (110 config items)
  config_enable MTK_WIFI7_SUPPORT_OPENWRT
  config_enable MTK_WIFI7_DRIVER
  config_enable MTK_WIFI7_UNIFIED_COMMAND
  config_enable MTK_WIFI7_DOT11_N_SUPPORT
  config_enable MTK_WIFI7_DOT11_AX_SUPPORT
  config_enable MTK_WIFI7_DOT11_BE_SUPPORT
  config_enable MTK_WIFI7_MT_MAC
  config_enable MTK_WIFI7_CHIP_MT7992
  config_enable MTK_WIFI7_FIRST_IF_MT7992
  config_enable MTK_WIFI7_SECOND_IF_MT7992
  config_enable MTK_WIFI7_THIRD_IF_NONE
  # WIFI7 feature switches - network and radio features
  config_enable MTK_WIFI7_PROXYARP_SUPPORT
  config_enable MTK_WIFI7_OFFCHANNEL_SUPPORT
  config_enable MTK_WIFI7_BS_MAP_BL_SUPPORT
  config_enable MTK_WIFI7_MULTI_INF_SUPPORT
  config_enable MTK_WIFI7_BASIC_FUNC
  config_enable MTK_WIFI7_DOT11_VHT_AC
  config_enable MTK_WIFI7_DOT11_HE_AX
  config_enable MTK_WIFI7_DOT11_EHT_BE
  config_enable MTK_WIFI7_FIRST_IF_EEPROM_FLASH
  # RF offsets
  config_set_symbol MTK_WIFI7_FIRST_IF_RF_OFFSET 0xc0000
  config_set_symbol MTK_WIFI7_SECOND_IF_RF_OFFSET 0xc8000
  config_set_symbol MTK_WIFI7_RT_FIRST_IF_RF_OFFSET 0xc0000
  config_set_symbol MTK_WIFI7_RT_SECOND_IF_RF_OFFSET 0xc8000
  config_set_symbol MTK_WIFI7_RT_THIRD_IF_RF_OFFSET 0xd0000
  # WIFI7 additional features from upstream
  config_enable MTK_WIFI7_AIR_MONITOR
  config_enable MTK_WIFI7_APCLI_SUPPORT
  config_enable MTK_WIFI7_APCLI_CERT_SUPPORT
  config_enable MTK_WIFI7_ATE_SUPPORT
  config_enable MTK_WIFI7_BACKGROUND_SCAN_SUPPORT
  config_enable MTK_WIFI7_BAND_STEERING
  config_enable MTK_WIFI7_CAL_BIN_FILE_SUPPORT
  config_enable MTK_WIFI7_CFG_SUPPORT_FALCON_MURU
  config_enable MTK_WIFI7_CFG_SUPPORT_FALCON_PP
  config_enable MTK_WIFI7_CFG_SUPPORT_FALCON_SR
  config_enable MTK_WIFI7_CFG_SUPPORT_FALCON_TXCMD_DBG
  config_enable MTK_WIFI7_CON_WPS_SUPPORT
  config_enable MTK_WIFI7_CTXD_MEM_CPY_SUPPORT
  config_enable MTK_WIFI7_DATA_TXPWR_CTRL
  config_enable MTK_WIFI7_DBDC_MODE
  config_enable MTK_WIFI7_DOT11K_RRM_SUPPORT
  config_enable MTK_WIFI7_DOT11R_FT_SUPPORT
  config_enable MTK_WIFI7_DOT11W_PMF_SUPPORT
  config_enable MTK_WIFI7_DSCP_PRI_SUPPORT
  config_enable MTK_WIFI7_EAP_FEATURE
  config_enable MTK_WIFI7_FAST_NAT_SUPPORT
  config_enable MTK_WIFI7_FIRST_IF_IPAILNA
  config_enable MTK_WIFI7_G_BAND_256QAM_SUPPORT
  config_enable MTK_WIFI7_GREENAP_SUPPORT
  config_enable MTK_WIFI7_HDR_TRANS_RX_SUPPORT
  config_enable MTK_WIFI7_HDR_TRANS_TX_SUPPORT
  config_enable MTK_WIFI7_HIGH_PRIO_QUEUE_SUPPORT
  config_enable MTK_WIFI7_ICAP_SUPPORT
  config_enable MTK_WIFI7_IGMP_SNOOP_SUPPORT
  config_enable MTK_WIFI7_INTERWORKING
  config_enable MTK_WIFI7_LED_CONTROL_SUPPORT
  config_enable MTK_WIFI7_LINUX_NET_TXQ_SUPPORT
  config_enable MTK_WIFI7_MAC_REPEATER_SUPPORT
  config_enable MTK_WIFI7_MAP_SUPPORT
  config_enable MTK_WIFI7_MBO_SUPPORT
  config_enable MTK_WIFI7_MBSS_SUPPORT
  config_enable MTK_WIFI7_MCAST_RATE_SPECIFIC
  config_enable MTK_WIFI7_MLME_MULTI_QUEUE_SUPPORT
  config_set_symbol MTK_WIFI7_MODE_AP m
  config_set_symbol MTK_WIFI7_MODE_BOTH m
  config_set_symbol MTK_WIFI7_MODE_STA m
  config_set_symbol MTK_WIFI7_MT_AP_SUPPORT m
  config_enable MTK_WIFI7_MT_DFS_SUPPORT
  config_enable MTK_WIFI7_MULTI_PROFILE_SUPPORT
  config_enable MTK_WIFI7_MUMIMO_SUPPORT
  config_enable MTK_WIFI7_MU_RA_SUPPORT
  config_enable MTK_WIFI7_MWDS
  config_enable MTK_WIFI7_OCE_SUPPORT
  config_enable MTK_WIFI7_OFFCHANNEL_SCAN_FEATURE
  config_enable MTK_WIFI7_OWE_SUPPORT
  config_enable MTK_WIFI7_PCIE_ASPM_DYM_CTRL_SUPPORT
  config_enable MTK_WIFI7_PHY_ICS_SUPPORT
  config_enable MTK_WIFI7_QOS_R1_SUPPORT
  config_enable MTK_WIFI7_RTMP_FLASH_SUPPORT
  config_enable MTK_WIFI7_RTMP_PCI_SUPPORT
  config_enable MTK_WIFI7_RTMP_WLAN_HOOK_SUPPORT
  config_enable MTK_WIFI7_SCS_FW_OFFLOAD
  config_enable MTK_WIFI7_SECOND_IF_IPAILNA
  config_enable MTK_WIFI7_SINGLE_SKU
  config_enable MTK_WIFI7_SMART_CARRIER_SENSE_SUPPORT
  config_enable MTK_WIFI7_SNIFFER_RADIOTAP_SUPPORT
  config_enable MTK_WIFI7_SPECTRUM_SUPPORT
  config_enable MTK_WIFI7_TPC_SUPPORT
  config_enable MTK_WIFI7_TR181_SUPPORT
  config_enable MTK_WIFI7_TXBF_SUPPORT
  config_enable MTK_WIFI7_UAPSD
  config_enable MTK_WIFI7_UNIFIED_COUNTRY_CONFIG_SUPPORT
  config_enable MTK_WIFI7_VLAN_SUPPORT
  config_enable MTK_WIFI7_VOW_SUPPORT
  config_enable MTK_WIFI7_WARP_V2
  config_enable MTK_WIFI7_WDS_SUPPORT
  config_enable MTK_WIFI7_WIFI_TWT_SUPPORT
  config_enable MTK_WIFI7_WLAN_HOOK
  config_enable MTK_WIFI7_WLAN_SERVICE
  config_enable MTK_WIFI7_WNM_SUPPORT
  config_enable MTK_WIFI7_WPA3_SUPPORT
  config_enable MTK_WIFI7_WSC_INCLUDED
  config_enable MTK_WIFI7_WSC_V2_SUPPORT
  config_enable MTK_WIFI7_ZERO_PKT_LOSS_SUPPORT
  # MTK_WIFI7 module and path
  config_set_symbol MTK_WIFI7_MT_WIFI m
  config_set_symbol MTK_WIFI7_MT_WIFI_PATH '"mt_wifi"'
  config_set_symbol MTK_WIFI7_FW_LOG_TYPE '"idx_log"'
  config_set_symbol MTK_WIFI7_SKU_TYPE '"BE5040"'
  # Wireless HNAT support for WIFI7
  config_set_symbol MTK_WIFI7_WHNAT_SUPPORT m
  config_enable PACKAGE_kmod-mtk_pci
  config_enable PACKAGE_kmod-mtk_wed
  config_enable PACKAGE_kmod-connac_if
  config_enable PACKAGE_kmod-mt7992
  config_enable PACKAGE_kmod-mt799a
  config_enable PACKAGE_mtwifi-cfg
  config_enable PACKAGE_luci-app-mtwifi-cfg
  config_enable PACKAGE_luci-i18n-mtwifi-cfg-zh-cn
  config_enable PACKAGE_wireless-regdb
}

diagnose_upnp_config() {
  log "Diagnosing UPnP package state"
  for pkg_file in \
    package/feeds/luci/luci-app-upnp/Makefile \
    package/feeds/packages/miniupnpd/Makefile \
    feeds/luci/applications/luci-app-upnp/Makefile \
    feeds/packages/net/miniupnpd/Makefile; do
    if [ -f "$pkg_file" ]; then
      echo "--- $pkg_file"
      grep -nE 'LUCI_DEPENDS|DEPENDS|PROVIDES|VARIANT|DEFAULT_VARIANT|CONFLICTS' "$pkg_file" || true
    fi
  done
  grep -nE 'PACKAGE_(luci-app-upnp|miniupnpd|miniupnpd-nftables|miniupnpd-iptables|rpcd-mod-ucode|libcap-ng|libmnl|libuuid|libnftnl)' .config || true
}

retry_upnp_config_if_needed() {
  if ! is_true "$ENABLE_UPNP"; then return 0; fi

  if grep -q '^CONFIG_PACKAGE_luci-app-upnp=y$' .config && grep -q '^CONFIG_PACKAGE_miniupnpd-nftables=y$' .config; then
    return 0
  fi

  diagnose_upnp_config
  log "Retrying UPnP package selection with explicit nftables stack"
  feed_install_pkg miniupnpd-nftables
  feed_install_pkg luci-app-upnp
  rm -rf tmp/.config* tmp/.packageinfo tmp/info/.packageinfo* 2>/dev/null || true
  config_disable PACKAGE_miniupnpd-iptables
  config_disable PACKAGE_luci-app-upnp
  config_disable PACKAGE_miniupnpd-nftables
  enable_upnp_stack_config
  run_with_timeout "$CONFIG_TIMEOUT" "make defconfig after UPnP retry" make FORCE=1 defconfig -j"${THREADS}"
  diagnose_upnp_config
}

configure_build() {
  log "Configuring build"
  cd "$ROOT_DIR/$SOURCE_DIR"

  curl_fetch_retry "$CONFIG_URL" base.config || {
    [ -f "defconfig/mt7987_mt7992.config" ] && cp defconfig/mt7987_mt7992.config base.config
  }
  [ -f base.config ] || die "Unable to fetch or locate base config"

  cp base.config .config
  [ -f "$ROOT_DIR/h5000m.extra.config" ] && cat "$ROOT_DIR/h5000m.extra.config" >> .config
  echo "CONFIG_PACKAGE_luci-i18n-mtwifi-cfg-zh-cn=y" >> .config
  cat >> .config <<'EOF'
CONFIG_USE_RFKILL=y
CONFIG_PACKAGE_blkid=y
CONFIG_PACKAGE_kmod-mt_wifi_cmn=y
CONFIG_PACKAGE_kmod-mt_wifi7=y
CONFIG_PACKAGE_kmod-mt_hwifi=y
# MTK HWIFI core configuration - aligned with upstream mt7987_mt7992.defconfig
CONFIG_MTK_HWIFI_PCI_SUPPORT=y
CONFIG_MTK_HWIFI_CONNAC_IF_SUPPORT=y
CONFIG_MTK_HWIFI_WED_SUPPORT=y
CONFIG_MTK_HWIFI_MT7992=y
CONFIG_MTK_HWIFI_MT799A=y
# MT7992 specific tuning parameters (from upstream)
CONFIG_MTK_HWIFI_MT7992_RRO_MODE=4
CONFIG_MTK_HWIFI_MT7992_OPTION_TYPE=0
CONFIG_MTK_HWIFI_MT7992_INTR_OPTION_SET=0
# RX processing configuration
CONFIG_MTK_HWIFI_RX_PROCESS_WORKQUEUE=y
# MTK WIFI7 driver configuration - fully aligned with upstream mt7987_mt7992.defconfig (110 config items)
CONFIG_MTK_WIFI7_SUPPORT_OPENWRT=y
CONFIG_MTK_WIFI7_DRIVER=y
CONFIG_MTK_WIFI7_UNIFIED_COMMAND=y
CONFIG_MTK_WIFI7_DOT11_N_SUPPORT=y
CONFIG_MTK_WIFI7_DOT11_AX_SUPPORT=y
CONFIG_MTK_WIFI7_DOT11_BE_SUPPORT=y
CONFIG_MTK_WIFI7_MT_MAC=y
CONFIG_MTK_WIFI7_CHIP_MT7992=y
CONFIG_MTK_WIFI7_FIRST_IF_MT7992=y
CONFIG_MTK_WIFI7_SECOND_IF_MT7992=y
CONFIG_MTK_WIFI7_THIRD_IF_NONE=y
# RF offsets
CONFIG_MTK_WIFI7_FIRST_IF_RF_OFFSET=0xc0000
CONFIG_MTK_WIFI7_SECOND_IF_RF_OFFSET=0xc8000
CONFIG_MTK_WIFI7_RT_FIRST_IF_RF_OFFSET=0xc0000
CONFIG_MTK_WIFI7_RT_SECOND_IF_RF_OFFSET=0xc8000
CONFIG_MTK_WIFI7_RT_THIRD_IF_RF_OFFSET=0xd0000
# WIFI7 additional features from upstream
CONFIG_MTK_WIFI7_PROXYARP_SUPPORT=y
CONFIG_MTK_WIFI7_OFFCHANNEL_SUPPORT=y
CONFIG_MTK_WIFI7_BS_MAP_BL_SUPPORT=y
CONFIG_MTK_WIFI7_MULTI_INF_SUPPORT=y
CONFIG_MTK_WIFI7_BASIC_FUNC=y
CONFIG_MTK_WIFI7_DOT11_VHT_AC=y
CONFIG_MTK_WIFI7_DOT11_HE_AX=y
CONFIG_MTK_WIFI7_DOT11_EHT_BE=y
CONFIG_MTK_WIFI7_FIRST_IF_EEPROM_FLASH=y
CONFIG_MTK_WIFI7_AIR_MONITOR=y
CONFIG_MTK_WIFI7_APCLI_SUPPORT=y
CONFIG_MTK_WIFI7_APCLI_CERT_SUPPORT=y
CONFIG_MTK_WIFI7_ATE_SUPPORT=y
CONFIG_MTK_WIFI7_BACKGROUND_SCAN_SUPPORT=y
CONFIG_MTK_WIFI7_BAND_STEERING=y
CONFIG_MTK_WIFI7_CAL_BIN_FILE_SUPPORT=y
CONFIG_MTK_WIFI7_CFG_SUPPORT_FALCON_MURU=y
CONFIG_MTK_WIFI7_CFG_SUPPORT_FALCON_PP=y
CONFIG_MTK_WIFI7_CFG_SUPPORT_FALCON_SR=y
CONFIG_MTK_WIFI7_CFG_SUPPORT_FALCON_TXCMD_DBG=y
CONFIG_MTK_WIFI7_CON_WPS_SUPPORT=y
CONFIG_MTK_WIFI7_CTXD_MEM_CPY_SUPPORT=y
CONFIG_MTK_WIFI7_DATA_TXPWR_CTRL=y
CONFIG_MTK_WIFI7_DBDC_MODE=y
CONFIG_MTK_WIFI7_DOT11K_RRM_SUPPORT=y
CONFIG_MTK_WIFI7_DOT11R_FT_SUPPORT=y
CONFIG_MTK_WIFI7_DOT11W_PMF_SUPPORT=y
CONFIG_MTK_WIFI7_DSCP_PRI_SUPPORT=y
CONFIG_MTK_WIFI7_EAP_FEATURE=y
CONFIG_MTK_WIFI7_FAST_NAT_SUPPORT=y
CONFIG_MTK_WIFI7_FIRST_IF_IPAILNA=y
CONFIG_MTK_WIFI7_G_BAND_256QAM_SUPPORT=y
CONFIG_MTK_WIFI7_GREENAP_SUPPORT=y
CONFIG_MTK_WIFI7_HDR_TRANS_RX_SUPPORT=y
CONFIG_MTK_WIFI7_HDR_TRANS_TX_SUPPORT=y
CONFIG_MTK_WIFI7_HIGH_PRIO_QUEUE_SUPPORT=y
CONFIG_MTK_WIFI7_ICAP_SUPPORT=y
CONFIG_MTK_WIFI7_IGMP_SNOOP_SUPPORT=y
CONFIG_MTK_WIFI7_INTERWORKING=y
CONFIG_MTK_WIFI7_LED_CONTROL_SUPPORT=y
CONFIG_MTK_WIFI7_LINUX_NET_TXQ_SUPPORT=y
CONFIG_MTK_WIFI7_MAC_REPEATER_SUPPORT=y
CONFIG_MTK_WIFI7_MAP_SUPPORT=y
CONFIG_MTK_WIFI7_MBO_SUPPORT=y
CONFIG_MTK_WIFI7_MBSS_SUPPORT=y
CONFIG_MTK_WIFI7_MCAST_RATE_SPECIFIC=y
CONFIG_MTK_WIFI7_MLME_MULTI_QUEUE_SUPPORT=y
CONFIG_MTK_WIFI7_MODE_AP=m
CONFIG_MTK_WIFI7_MODE_BOTH=m
CONFIG_MTK_WIFI7_MODE_STA=m
CONFIG_MTK_WIFI7_MT_AP_SUPPORT=m
CONFIG_MTK_WIFI7_MT_DFS_SUPPORT=y
CONFIG_MTK_WIFI7_MULTI_PROFILE_SUPPORT=y
CONFIG_MTK_WIFI7_MUMIMO_SUPPORT=y
CONFIG_MTK_WIFI7_MU_RA_SUPPORT=y
CONFIG_MTK_WIFI7_MWDS=y
CONFIG_MTK_WIFI7_OCE_SUPPORT=y
CONFIG_MTK_WIFI7_OFFCHANNEL_SCAN_FEATURE=y
CONFIG_MTK_WIFI7_OWE_SUPPORT=y
CONFIG_MTK_WIFI7_PCIE_ASPM_DYM_CTRL_SUPPORT=y
CONFIG_MTK_WIFI7_PHY_ICS_SUPPORT=y
CONFIG_MTK_WIFI7_QOS_R1_SUPPORT=y
CONFIG_MTK_WIFI7_RTMP_FLASH_SUPPORT=y
CONFIG_MTK_WIFI7_RTMP_PCI_SUPPORT=y
CONFIG_MTK_WIFI7_RTMP_WLAN_HOOK_SUPPORT=y
CONFIG_MTK_WIFI7_SCS_FW_OFFLOAD=y
CONFIG_MTK_WIFI7_SECOND_IF_IPAILNA=y
CONFIG_MTK_WIFI7_SINGLE_SKU=y
CONFIG_MTK_WIFI7_SMART_CARRIER_SENSE_SUPPORT=y
CONFIG_MTK_WIFI7_SNIFFER_RADIOTAP_SUPPORT=y
CONFIG_MTK_WIFI7_SPECTRUM_SUPPORT=y
CONFIG_MTK_WIFI7_TPC_SUPPORT=y
CONFIG_MTK_WIFI7_TR181_SUPPORT=y
CONFIG_MTK_WIFI7_TXBF_SUPPORT=y
CONFIG_MTK_WIFI7_UAPSD=y
CONFIG_MTK_WIFI7_UNIFIED_COUNTRY_CONFIG_SUPPORT=y
CONFIG_MTK_WIFI7_VLAN_SUPPORT=y
CONFIG_MTK_WIFI7_VOW_SUPPORT=y
CONFIG_MTK_WIFI7_WARP_V2=y
CONFIG_MTK_WIFI7_WDS_SUPPORT=y
CONFIG_MTK_WIFI7_WIFI_TWT_SUPPORT=y
CONFIG_MTK_WIFI7_WLAN_HOOK=y
CONFIG_MTK_WIFI7_WLAN_SERVICE=y
CONFIG_MTK_WIFI7_WNM_SUPPORT=y
CONFIG_MTK_WIFI7_WPA3_SUPPORT=y
CONFIG_MTK_WIFI7_WSC_INCLUDED=y
CONFIG_MTK_WIFI7_WSC_V2_SUPPORT=y
CONFIG_MTK_WIFI7_ZERO_PKT_LOSS_SUPPORT=y
# MTK_WIFI7 module and path
CONFIG_MTK_WIFI7_MT_WIFI=m
CONFIG_MTK_WIFI7_MT_WIFI_PATH="mt_wifi"
CONFIG_MTK_WIFI7_FW_LOG_TYPE="idx_log"
CONFIG_MTK_WIFI7_SKU_TYPE="BE5040"
# Wireless HNAT support for WIFI7
CONFIG_MTK_WIFI7_WHNAT_SUPPORT=m
CONFIG_PACKAGE_kmod-mtk_pci=y
CONFIG_PACKAGE_kmod-connac_if=y
CONFIG_PACKAGE_kmod-mt7992=y
CONFIG_PACKAGE_kmod-mt799a=y
CONFIG_PACKAGE_mtwifi-cfg=y
CONFIG_PACKAGE_luci-app-mtwifi-cfg=y
CONFIG_PACKAGE_wireless-regdb=y
EOF

  # Respect WED setting from h5000m.extra.config: if user commented out
  # CONFIG_PACKAGE_kmod-mtk_wed (i.e. "is not set"), also disable the kernel
  # CONFIG_MTK_HWIFI_WED_SUPPORT to avoid compilation mismatches. Disabling WED
  # via kmod-mtk_wed alone leaves CONFIG_MTK_HWIFI_WED_SUPPORT=y in .config,
  # which can cause build warnings or runtime inconsistencies.
  if grep -q '^# CONFIG_PACKAGE_kmod-mtk_wed is not set$' "$ROOT_DIR/h5000m.extra.config" 2>/dev/null || \
     grep -q '^CONFIG_PACKAGE_kmod-mtk_wed is not set$' "$ROOT_DIR/h5000m.extra.config" 2>/dev/null; then
    log "WED disabled via h5000m.extra.config; disabling WED support in .config"
    # Remove the WED package and kernel support; upstream base.config may have
    # CONFIG_MTK_HWIFI_WED_SUPPORT=y, so we override it to is-not-set.
    sed -i '/^CONFIG_PACKAGE_kmod-mtk_wed=y$/d' .config
    grep -v '^CONFIG_MTK_HWIFI_WED_SUPPORT=y$' .config > .config.tmp && mv .config.tmp .config
    echo '# CONFIG_MTK_HWIFI_WED_SUPPORT is not set' >> .config
  else
    echo "CONFIG_PACKAGE_kmod-mtk_wed=y" >> .config
  fi

  local disabled_pkgs=("luci-app-sms-tool-lite" "luci-app-3ginfo-lite")

  if is_true "$ENABLE_NIKKI"; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_nikki=y
CONFIG_PACKAGE_luci-app-nikki=y
CONFIG_PACKAGE_luci-i18n-nikki-zh-cn=y
# CONFIG_PACKAGE_mihomo-alpha is not set
CONFIG_PACKAGE_mihomo-meta=y
CONFIG_PACKAGE_ca-bundle=y
CONFIG_PACKAGE_curl=y
CONFIG_PACKAGE_yq=y
CONFIG_PACKAGE_firewall4=y
CONFIG_PACKAGE_ip-full=y
CONFIG_PACKAGE_kmod-inet-diag=y
CONFIG_PACKAGE_kmod-nft-socket=y
CONFIG_PACKAGE_kmod-nft-tproxy=y
CONFIG_PACKAGE_kmod-tun=y
CONFIG_PACKAGE_kmod-dummy=y
EOF
  else
    disabled_pkgs+=("nikki" "luci-app-nikki" "luci-i18n-nikki-zh-cn" "luci-i18n-nikki-en")
  fi

  if is_true "$ENABLE_UPNP"; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_luci-app-upnp=y
CONFIG_PACKAGE_luci-i18n-upnp-zh-cn=y
CONFIG_PACKAGE_miniupnpd-nftables=y
CONFIG_PACKAGE_rpcd-mod-ucode=y
CONFIG_PACKAGE_libcap-ng=y
CONFIG_PACKAGE_libmnl=y
CONFIG_PACKAGE_libuuid=y
CONFIG_PACKAGE_libnftnl=y
EOF
  else
    disabled_pkgs+=("luci-app-upnp" "luci-i18n-upnp-zh-cn" "miniupnpd-nftables" "miniupnpd-iptables")
  fi

  if is_true "$ENABLE_MOSDNS"; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_luci-app-mosdns=y
CONFIG_PACKAGE_luci-i18n-mosdns-zh-cn=y
CONFIG_PACKAGE_mosdns=y
CONFIG_PACKAGE_v2ray-geoip=y
CONFIG_PACKAGE_v2ray-geosite=y
EOF
  else
    disabled_pkgs+=("luci-app-mosdns" "luci-i18n-mosdns-zh-cn" "mosdns" "v2ray-geoip" "v2ray-geosite")
  fi

  if is_true "$ENABLE_DOCKERMAN"; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_luci-app-dockerman=y
CONFIG_PACKAGE_luci-i18n-dockerman-zh-cn=y
CONFIG_PACKAGE_luci-lib-docker=y
CONFIG_PACKAGE_docker=y
CONFIG_PACKAGE_dockerd=y
CONFIG_PACKAGE_containerd=y
CONFIG_PACKAGE_runc=y
EOF
  else
    disabled_pkgs+=("luci-app-dockerman" "luci-i18n-dockerman-zh-cn" "luci-lib-docker")
  fi

  if is_true "$ENABLE_WIREGUARD"; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_wireguard-tools=y
CONFIG_PACKAGE_kmod-wireguard=y
CONFIG_PACKAGE_luci-proto-wireguard=y
EOF
  else
    disabled_pkgs+=("wireguard-tools" "kmod-wireguard" "luci-proto-wireguard")
  fi

  if is_true "$ENABLE_DUFS"; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_dufs=y
CONFIG_PACKAGE_luci-app-dufs=y
CONFIG_PACKAGE_luci-i18n-dufs-zh-cn=y
EOF
  else
    disabled_pkgs+=("dufs" "luci-app-dufs" "luci-i18n-dufs-zh-cn")
  fi

  if is_true "$ENABLE_IPSEC"; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_strongswan=y
CONFIG_PACKAGE_strongswan-minimal=y
CONFIG_PACKAGE_strongswan-mod-xauth-generic=y
CONFIG_PACKAGE_strongswan-mod-kernel-libipsec=y
CONFIG_PACKAGE_luci-app-ipsec-vpnd=y
CONFIG_PACKAGE_luci-i18n-ipsec-vpnd-zh-cn=y
CONFIG_PACKAGE_kmod-tun=y
CONFIG_PACKAGE_kmod-ipsec=y
CONFIG_PACKAGE_kmod-ipsec4=y
CONFIG_PACKAGE_kmod-ipsec6=y
EOF
  else
    # kmod-tun is shared with Nikki (tun device for mihomo-meta), so it is
    # intentionally NOT added to disabled_pkgs here — disabling it would
    # break Nikki if IPsec is off but Nikki is on.
    disabled_pkgs+=("strongswan" "strongswan-minimal" "strongswan-mod-xauth-generic" "strongswan-mod-kernel-libipsec" "luci-app-ipsec-vpnd" "luci-i18n-ipsec-vpnd-zh-cn" "kmod-ipsec" "kmod-ipsec4" "kmod-ipsec6")
  fi

  if is_true "$ENABLE_LUCKY"; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_lucky=y
CONFIG_PACKAGE_luci-app-lucky=y
CONFIG_PACKAGE_luci-i18n-lucky-zh-cn=y
EOF
  else
    disabled_pkgs+=("lucky" "luci-app-lucky" "luci-i18n-lucky-zh-cn")
  fi

  # Modem stack — mutually exclusive Original vs QModem (resolved in
  # resolve_modem_stack). enable_modem_stack_config declares the kernel
  # modules + userspace tools + LUCI panel for whichever path is active.
  if is_true "$ENABLE_ORIGINAL_MODEM" || is_true "$ENABLE_QMODEM"; then
    enable_modem_stack_config
  fi
  if ! is_true "$ENABLE_ORIGINAL_MODEM"; then
    disabled_pkgs+=("luci-app-modem" "luci-i18n-modem-zh-cn" "luci-i18n-modem-en")
    # When QModem is on, also disable the immortalwrt feeds QMI vendor
    # drivers that conflict with QModem's driver/{quectel,fibocom}_QMI_WWAN.
    disabled_pkgs+=("quectel-qmi-wwan" "fibocom-qmi-wwan")
  fi
  if ! is_true "$ENABLE_QMODEM"; then
    disabled_pkgs+=("luci-app-qmodem" "luci-i18n-qmodem-zh-cn" "luci-app-qmodem-next" "luci-i18n-qmodem-next-zh-cn" "qmodem" "ubus-at-daemon" "tom_modem" "sms-tool_q" "modem_scan" "quectel-CM-5G-M" "sms-forwarder-next")
  fi

  local all_disabled=("luci-app-wrtbwmon" "luci-app-rclone" "rclone" "rclone-ng" "rclone-webui-react" "${disabled_pkgs[@]}")
  local pkg
  for pkg in "${all_disabled[@]}"; do
    sed -i "/^CONFIG_PACKAGE_${pkg}=/d" .config
    echo "# CONFIG_PACKAGE_${pkg} is not set" >> .config
  done

  if is_true "$ENABLE_NIKKI"; then
    config_disable PACKAGE_mihomo-alpha
    config_enable PACKAGE_mihomo-meta
    config_enable PACKAGE_nikki
    config_enable PACKAGE_luci-app-nikki
    config_enable PACKAGE_luci-i18n-nikki-zh-cn
  fi

  config_enable PACKAGE_luci-i18n-mtwifi-cfg-zh-cn
  enable_h5000m_wifi_driver_config

  if is_true "$ENABLE_MOSDNS"; then
    config_enable PACKAGE_luci-app-mosdns
    config_enable PACKAGE_luci-i18n-mosdns-zh-cn
    config_enable PACKAGE_mosdns
    config_enable PACKAGE_v2ray-geoip
    config_enable PACKAGE_v2ray-geosite
  fi

  if is_true "$ENABLE_UPNP"; then
    config_disable PACKAGE_miniupnpd-iptables
    enable_upnp_stack_config
  fi

  run_with_timeout "$CONFIG_TIMEOUT" "make defconfig" make FORCE=1 defconfig -j"${THREADS}"
  retry_upnp_config_if_needed

  verify_enabled_pkg "Nikki" "luci-app-nikki" "$ENABLE_NIKKI"
  verify_enabled_pkg "Nikki zh-cn" "luci-i18n-nikki-zh-cn" "$ENABLE_NIKKI"
  verify_enabled_pkg "Nikki core" "nikki" "$ENABLE_NIKKI"
  verify_enabled_pkg "Nikki mihomo-meta" "mihomo-meta" "$ENABLE_NIKKI"
  verify_enabled_pkg "UPnP" "luci-app-upnp" "$ENABLE_UPNP"
  verify_enabled_pkg "UPnP zh-cn" "luci-i18n-upnp-zh-cn" "$ENABLE_UPNP"
  verify_enabled_pkg "UPnP miniupnpd" "miniupnpd-nftables" "$ENABLE_UPNP"
  verify_enabled_pkg "MosDNS" "luci-app-mosdns" "$ENABLE_MOSDNS"
  verify_enabled_pkg "MosDNS zh-cn" "luci-i18n-mosdns-zh-cn" "$ENABLE_MOSDNS"
  verify_enabled_pkg "MosDNS core" "mosdns" "$ENABLE_MOSDNS"
  verify_enabled_pkg "MosDNS geoip" "v2ray-geoip" "$ENABLE_MOSDNS"
  verify_enabled_pkg "MosDNS geosite" "v2ray-geosite" "$ENABLE_MOSDNS"
  verify_enabled_pkg "DockerMan" "luci-app-dockerman" "$ENABLE_DOCKERMAN"
  verify_enabled_pkg "DockerMan zh-cn" "luci-i18n-dockerman-zh-cn" "$ENABLE_DOCKERMAN"
  verify_enabled_pkg "WireGuard tools" "wireguard-tools" "$ENABLE_WIREGUARD"
  verify_enabled_pkg "WireGuard kmod" "kmod-wireguard" "$ENABLE_WIREGUARD"
  verify_enabled_pkg "WireGuard LuCI proto" "luci-proto-wireguard" "$ENABLE_WIREGUARD"
  verify_enabled_pkg "dufs" "dufs" "$ENABLE_DUFS"
  verify_enabled_pkg "dufs LuCI" "luci-app-dufs" "$ENABLE_DUFS"
  verify_enabled_pkg "dufs zh-cn" "luci-i18n-dufs-zh-cn" "$ENABLE_DUFS"
  verify_enabled_pkg "IPsec strongswan" "strongswan" "$ENABLE_IPSEC"
  verify_enabled_pkg "IPsec strongswan-minimal" "strongswan-minimal" "$ENABLE_IPSEC"
  verify_enabled_pkg "IPsec LuCI" "luci-app-ipsec-vpnd" "$ENABLE_IPSEC"
  verify_enabled_pkg "IPsec zh-cn" "luci-i18n-ipsec-vpnd-zh-cn" "$ENABLE_IPSEC"
  verify_enabled_pkg "IPsec kmod" "kmod-ipsec" "$ENABLE_IPSEC"
  verify_enabled_pkg "lucky" "lucky" "$ENABLE_LUCKY"
  verify_enabled_pkg "lucky LuCI" "luci-app-lucky" "$ENABLE_LUCKY"
  verify_enabled_pkg "lucky zh-cn" "luci-i18n-lucky-zh-cn" "$ENABLE_LUCKY"
  verify_enabled_pkg "Original Modem" "luci-app-modem" "$ENABLE_ORIGINAL_MODEM"
  verify_enabled_pkg "Original Modem zh-cn" "luci-i18n-modem-zh-cn" "$ENABLE_ORIGINAL_MODEM"
  # Modem kernel module verification — these MUST survive defconfig
  # because luci-app-modem/QModem both assume the QMI/PCIe/MHI stack is
  # present. Without them, Quectel RG501Q-EU cannot enumerate.
  if is_true "$ENABLE_ORIGINAL_MODEM" || is_true "$ENABLE_QMODEM"; then
    verify_enabled_pkg "Modem QMI WWAN" "kmod-usb-net-qmi-wwan" true
    verify_enabled_pkg "Modem USB serial option" "kmod-usb-serial-option" true
    verify_enabled_pkg "Modem PCIe MHI" "kmod-pcie_mhi" true
    if is_true "$ENABLE_ORIGINAL_MODEM"; then
      verify_enabled_pkg "Original Modem Quectel driver" "kmod-usb-net-qmi-wwan-quectel" true
      verify_enabled_pkg "Original Modem Fibocom driver" "kmod-usb-net-qmi-wwan-fibocom" true
      verify_enabled_pkg "Modem quectel dial" "quectel-CM-5G" true
    fi
    if is_true "$ENABLE_QMODEM"; then
      verify_enabled_pkg "QModem Quectel driver" "kmod-qmi_wwan_q" true
      verify_enabled_pkg "QModem Fibocom driver" "kmod-qmi_wwan_f" true
      verify_enabled_pkg "QModem ModemManager" "modemmanager" true
      verify_enabled_pkg "QModem dbus" "dbus" true
    fi
  fi
  # QModem (FUjr) verification — frontend depends on ENABLE_QMODEM_NEXT vs LUA
  verify_enabled_pkg "QModem core" "qmodem" "$ENABLE_QMODEM"
  if is_true "$ENABLE_QMODEM_NEXT"; then
    verify_enabled_pkg "QModem-Next LuCI" "luci-app-qmodem-next" true
    verify_enabled_pkg "QModem-Next zh-cn" "luci-i18n-qmodem-next-zh-cn" true
    verify_enabled_pkg "QModem-Next sms-forwarder-next" "sms-forwarder-next" true
  fi
  if is_true "$ENABLE_QMODEM_LUA"; then
    verify_enabled_pkg "QModem-Lua LuCI" "luci-app-qmodem" true
    verify_enabled_pkg "QModem-Lua zh-cn" "luci-i18n-qmodem-zh-cn" true
  fi
  verify_enabled_pkg "MT WiFi zh-cn" "luci-i18n-mtwifi-cfg-zh-cn" true
  # Network acceleration (turboacc-mtk) and fan control (Airpifanctrl) are
  # always-on base options in h5000m.extra.config; if the upstream package
  # trees got renamed/moved the clones in apply_package_fixes will be
  # missing and these checks will fail loudly instead of silently dropping
  # the .config symbol.
  verify_enabled_pkg "turboacc-mtk LuCI" "luci-app-turboacc-mtk" true
  verify_enabled_pkg "Airpifanctrl LuCI" "luci-app-Airpifanctrl" true
  verify_enabled_pkg "nlbwmon" "nlbwmon" true
  verify_enabled_pkg "nlbwmon LuCI" "luci-app-nlbwmon" true
  verify_enabled_pkg "nlbwmon zh-cn" "luci-i18n-nlbwmon-zh-cn" true
  verify_enabled_pkg "nlbwmon conntrack netlink" "kmod-nf-conntrack-netlink" true
  verify_enabled_pkg "kmod-mediatek_hnat" "kmod-mediatek_hnat" true
  verify_config_symbol "H5000M USE_RFKILL dependency" "CONFIG_USE_RFKILL=y"
  verify_enabled_pkg "H5000M blkid dependency" "blkid" true
  verify_enabled_pkg "H5000M MT WiFi common" "kmod-mt_wifi_cmn" true
  verify_enabled_pkg "H5000M MT WiFi7 driver" "kmod-mt_wifi7" true
  verify_enabled_pkg "H5000M MT HWIFI driver" "kmod-mt_hwifi" true
  # MTK HWIFI core configuration verification
  verify_config_symbol "H5000M HWIFI PCI support" "CONFIG_MTK_HWIFI_PCI_SUPPORT=y"
  verify_config_symbol "H5000M HWIFI CONNAC interface" "CONFIG_MTK_HWIFI_CONNAC_IF_SUPPORT=y"
  verify_config_symbol "H5000M HWIFI WED support" "CONFIG_MTK_HWIFI_WED_SUPPORT=y"
  verify_config_symbol "H5000M MT7992 Kconfig" "CONFIG_MTK_HWIFI_MT7992=y"
  verify_config_symbol "H5000M MT799A Kconfig" "CONFIG_MTK_HWIFI_MT799A=y"
  # MT7992 specific tuning parameters (from upstream)
  verify_config_symbol "H5000M MT7992 RRO mode" "CONFIG_MTK_HWIFI_MT7992_RRO_MODE=4"
  verify_config_symbol "H5000M MT7992 option type" "CONFIG_MTK_HWIFI_MT7992_OPTION_TYPE=0"
  verify_config_symbol "H5000M MT7992 interrupt option" "CONFIG_MTK_HWIFI_MT7992_INTR_OPTION_SET=0"
  verify_config_symbol "H5000M RX process workqueue" "CONFIG_MTK_HWIFI_RX_PROCESS_WORKQUEUE=y"
  # MTK WIFI7 driver configuration verification
  verify_config_symbol "H5000M WIFI7 openwrt support" "CONFIG_MTK_WIFI7_SUPPORT_OPENWRT=y"
  verify_config_symbol "H5000M WIFI7 driver support" "CONFIG_MTK_WIFI7_DRIVER=y"
  verify_config_symbol "H5000M WIFI7 unified command" "CONFIG_MTK_WIFI7_UNIFIED_COMMAND=y"
  verify_config_symbol "H5000M WIFI7 chip MT7992" "CONFIG_MTK_WIFI7_CHIP_MT7992=y"
  verify_config_symbol "H5000M WIFI7 first if MT7992" "CONFIG_MTK_WIFI7_FIRST_IF_MT7992=y"
  verify_config_symbol "H5000M WIFI7 second if MT7992" "CONFIG_MTK_WIFI7_SECOND_IF_MT7992=y"
  verify_config_symbol "H5000M WIFI7 third if none" "CONFIG_MTK_WIFI7_THIRD_IF_NONE=y"
  verify_config_symbol "H5000M WIFI7 WHNAT support" "CONFIG_MTK_WIFI7_WHNAT_SUPPORT=m"
  verify_enabled_pkg "H5000M MTK PCI driver" "kmod-mtk_pci" true
  verify_enabled_pkg "H5000M MTK WED driver" "kmod-mtk_wed" true
  verify_enabled_pkg "H5000M Connac interface" "kmod-connac_if" true
  verify_enabled_pkg "H5000M MT7992 chip driver" "kmod-mt7992" true
  verify_enabled_pkg "H5000M MT799A chip driver" "kmod-mt799a" true
}

verify_enabled_pkg() {
  local feature_name="$1"
  local config_name="$2"
  local enabled="$3"
  if is_true "$enabled" && ! grep -q "^CONFIG_PACKAGE_${config_name}=y$" .config; then
    echo "${feature_name} requested but CONFIG_PACKAGE_${config_name}=y is not active after defconfig" >&2
    grep -n "PACKAGE_${config_name}" .config || true
    exit 1
  fi
}

verify_config_symbol() {
  local feature_name="$1"
  local expected_line="$2"
  if ! grep -q "^${expected_line}$" .config; then
    echo "${feature_name} required but ${expected_line} is not active after defconfig" >&2
    grep -n "${expected_line%%=*}" .config || true
    exit 1
  fi
}

prefetch_and_toolchain() {
  cd "$ROOT_DIR/$SOURCE_DIR"
  if ! is_true "$SKIP_DOWNLOAD"; then
    log "Downloading package sources"
    find dl -size -1024c -delete 2>/dev/null || true
    for attempt in 1 2 3; do
      run_with_timeout "$DOWNLOAD_TIMEOUT" "make download attempt $attempt" make FORCE=1 download -j"$THREADS" && break
      find dl -size -1024c -delete 2>/dev/null || true
      [ "$attempt" -eq 3 ] && echo "WARNING: make download did not complete cleanly"
    done
  fi

  toolchain_cache_valid() {
    # Check build_dir (not staging_dir) — OpenWrt places actual toolchain compiler
    # and binutils in build_dir/toolchain-<triple>/gcc-<ver>/; staging_dir only gets
    # stub copies after make world.  Validate the real binaries to avoid false cache hits.
    [ -n "$(find build_dir/toolchain-* -maxdepth 3 -name 'gcc' -type f 2>/dev/null | head -1)" ] && return 0
    [ -n "$(find build_dir/toolchain-* -maxdepth 3 -name 'ld' -type f 2>/dev/null | head -1)" ] && return 0
    return 1
  }

  staging_dir_toolchain_has_linker() {
    # staging_dir/toolchain-*/lib/ is where the final musl linker is copied by
    # the toolchain/package/libs/toolchain compile step.  Verify this exists.
    [ -n "$(find staging_dir/toolchain-* -maxdepth 2 -name 'ld-musl-*.so*' 2>/dev/null | head -1)" ] && return 0
    [ -n "$(find staging_dir/toolchain-* -maxdepth 2 -name 'ld-linux-*.so*' 2>/dev/null | head -1)" ] && return 0
    return 1
  }

  # GCC 13's libcody uses S2C(u8"...") which is char8_t[N] in C++20 (GCC 16).
  # GCC 16 rejects this because S2C's template only accepts char const(&)[I].
  # Add a char8_t overload so the code compiles under GCC 16's C++20 mode.
  patch_toolchain_gcc_char8t() {
    local cody_hh
    cody_hh=$(find build_dir/toolchain-* -path '*/gcc-13.3.0/libcody/cody.hh' 2>/dev/null | head -1)
    if [ -z "$cody_hh" ]; then
      echo "WARNING: gcc-13.3.0 libcody cody.hh not found, skipping char8_t patch"
      return
    fi
    if grep -q 'char8_t const.*S2C' "$cody_hh" 2>/dev/null; then
      echo "char8_t S2C overload already present in cody.hh"
      return
    fi
    echo "Patching cody.hh to add char8_t S2C overload for GCC 16 compatibility"
    sed -i '/^template<unsigned I>$/,/^}$/{ /^}$/a\
template<unsigned I>\
constexpr char S2C (char8_t const (\&s)[I])\
{\
  static_assert (I == 2, "only single octet strings may be converted");\
  return static_cast<char>(s[0]);\
}
}' "$cody_hh"
  }

  if ! is_true "$SKIP_TOOLCHAIN"; then
    log "Validating prebuilt toolchain cache"
    if toolchain_cache_valid; then
      echo "Toolchain build directories look usable"
    else
      log "Toolchain build incomplete; rebuilding toolchain"
      rm -rf staging_dir/toolchain-* build_dir/toolchain-* 2>/dev/null || true
      # Patch gcc-13.3.0 libcody before building — needed when host uses GCC 16+
      patch_toolchain_gcc_char8t
      # Build the full toolchain.  make world compiles libc, gcc, binutils into
      # build_dir/toolchain-*, then copies stubs into staging_dir/toolchain-*.
      run_with_timeout "$TOOLCHAIN_TIMEOUT" "make world" make FORCE=1 world -j"$THREADS"
    fi
    # Double-check: if staging_dir is still empty after make world, something is wrong.
    # Force a targeted toolchain install to populate staging_dir.
    if ! staging_dir_toolchain_has_linker; then
      log "WARNING: staging_dir/toolchain linker missing after make world — forcing toolchain install"
      run_with_timeout "$TOOLCHAIN_TIMEOUT" "make toolchain/install" make FORCE=1 toolchain/install -j"$THREADS" || true
    fi
    if ! staging_dir_toolchain_has_linker; then
      die "Toolchain staging_dir still missing linker after toolchain/install. Check build errors above."
    fi
  fi
}

clean_go_mod_cache() {
  rm -rf dl/go-mod-cache tmp/go-build 2>/dev/null || true
}

clean_v2ray_geodata_build() {
  ! is_true "$ENABLE_MOSDNS" && return 0
  rm -rf build_dir/target-*/v2ray-geodata 2>/dev/null || true
  rm -f staging_dir/target-*/stamp/.v2ray-geoip_installed staging_dir/target-*/stamp/.v2ray-geosite_installed 2>/dev/null || true
}

compile_firmware() {
  log "Compiling firmware with ${THREADS} threads"
  cd "$ROOT_DIR/$SOURCE_DIR"
  sanitize_path
  enable_ccache

  log "Cleaning Go module cache before Go package builds"
  clean_go_mod_cache
  clean_v2ray_geodata_build

  local start_time end_time duration
  start_time="$(date +%s)"
  if run_with_timeout "$COMPILE_TIMEOUT" "make firmware" make FORCE=1 -j"$THREADS" IGNORE_ERRORS=n; then
    end_time="$(date +%s)"
    duration=$((end_time - start_time))
    echo "Build succeeded in ${duration}s"
  else
    echo "Parallel build failed; running focused diagnostics before single-thread retry"
    run_with_timeout "$COMPILE_TIMEOUT" "make firmware single-thread diagnostics" make FORCE=1 -j1 V=s
  fi
}

collect_artifacts() {
  log "Collecting firmware artifacts"
  cd "$ROOT_DIR"
  rm -rf "$ARTIFACTS_DIR"
  mkdir -p "$ARTIFACTS_DIR"

  find "$SOURCE_DIR/bin/targets" -type f \( -name '*.bin' -o -name '*.img.gz' \) -exec cp -f {} "$ARTIFACTS_DIR/" \;
  find "$SOURCE_DIR/bin/targets" -type f -name '*hiveton-h5000m*.manifest' -exec cp -f {} "$ARTIFACTS_DIR/openwrt-image.manifest" \; -quit
  if [ -z "$(ls -A "$ARTIFACTS_DIR" 2>/dev/null)" ]; then
    die "No firmware artifacts found under $SOURCE_DIR/bin/targets"
  fi
  [ -f "$ARTIFACTS_DIR/openwrt-image.manifest" ] || die "H5000M OpenWrt image manifest was not generated"

  local image_pkg
  for image_pkg in \
    kmod-mt_wifi_cmn \
    kmod-mt_wifi7 \
    kmod-mt_hwifi \
    kmod-mtk_pci \
    kmod-mtk_wed \
    kmod-connac_if \
    kmod-mt7992 \
    kmod-mt799a \
    mtwifi-cfg \
    luci-app-mtwifi-cfg \
    luci-i18n-mtwifi-cfg-zh-cn; do
    grep -q "^${image_pkg}[[:space:]-]" "$ARTIFACTS_DIR/openwrt-image.manifest" || \
      die "Firmware image manifest is missing required package: ${image_pkg}"
  done

  if is_true "$ENABLE_QMODEM" && is_true "$ENABLE_QMODEM_NEXT" && ! grep -q '^luci-app-qmodem-next[[:space:]-]' "$ARTIFACTS_DIR/openwrt-image.manifest"; then
    die "Firmware image manifest is missing required package: luci-app-qmodem-next"
  fi
  if is_true "$ENABLE_QMODEM" && is_true "$ENABLE_QMODEM_LUA" && ! grep -q '^luci-app-qmodem[[:space:]-]' "$ARTIFACTS_DIR/openwrt-image.manifest"; then
    die "Firmware image manifest is missing required package: luci-app-qmodem"
  fi

  {
    echo "ImmortalWrt H5000M local build"
    echo "Build time: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Source: $REPO_URL ($REPO_BRANCH)"
    echo
    echo "Artifacts:"
    (cd "$ARTIFACTS_DIR" && ls -lh | sed 's/^/  /')
  } > "$ARTIFACTS_DIR/MANIFEST.txt"

  cp -f "$SOURCE_DIR/.config" "$ARTIFACTS_DIR/build.config"
  grep '^CONFIG_PACKAGE_.*=y$' "$SOURCE_DIR/.config" | sort > "$ARTIFACTS_DIR/enabled-packages.txt"

  tar -czf artifacts.tar.gz "$ARTIFACTS_DIR"
  ls -lh "$ARTIFACTS_DIR"
  echo "Artifacts archive: $ROOT_DIR/artifacts.tar.gz"
}

main() {
  cd "$ROOT_DIR"
  is_true "$INSTALL_DEPS" && install_deps
  check_environment
  resolve_modem_stack
  show_features
  prepare_source
  prepare_feeds
  apply_package_fixes
  install_selected_packages
  configure_build
  is_true "$PREPARE_ONLY" && { log "Prepare-only requested; stopping before downloads/build"; exit 0; }
  is_true "$CONFIG_ONLY" && { log "Config-only requested; stopping before downloads/build"; exit 0; }
  enable_ccache
  prefetch_and_toolchain
  compile_firmware
  collect_artifacts
}

main "$@"
