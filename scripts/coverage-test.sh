#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE_SET="${PROFILE_SET:-quick}"
SOURCE_DIR_ROOT="${SOURCE_DIR_ROOT:-immortalwrt-coverage}"
ARTIFACTS_DIR_ROOT="${ARTIFACTS_DIR_ROOT:-artifacts-coverage}"
THREADS="${THREADS:-$(nproc 2>/dev/null || echo 2)}"
FULL_BUILD_PROFILE="${FULL_BUILD_PROFILE:-}"
# COVERAGE_PARALLEL: when set to true, run profiles in parallel. Default
# is sequential because each profile mutates the shared SOURCE_DIR_ROOT
# (OpenWrt buildroot scans package/, mutates feeds.tmp/.packageinfo, and
# races on .git/index.lock). Sequential execution is slower but
# correct; flip the env var when network/CPU resources make the serial
# wall-clock unacceptable.
COVERAGE_PARALLEL="${COVERAGE_PARALLEL:-false}"

usage() {
  cat <<'EOF'
Usage: scripts/coverage-test.sh [quick|full]

Runs high-confidence coverage checks against representative feature profiles.
Each profile executes scripts/local-build.sh --config-only, which verifies feeds,
package fixes, WiFi patch markers, make defconfig, and requested packages.

Environment:
  PROFILE_SET=quick|full        Profile set to run (default: quick)
  SOURCE_DIR_ROOT=path          Reused OpenWrt checkout (default: immortalwrt-coverage)
  ARTIFACTS_DIR_ROOT=path       Per-profile artifact prefix (default: artifacts-coverage)
  FULL_BUILD_PROFILE=name       Optionally run one profile as a full firmware build after config checks
EOF
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  usage
  exit 0
elif [ -n "${1:-}" ]; then
  PROFILE_SET="$1"
fi

log() {
  printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

is_true() {
  case "${1:-false}" in
    true|1|yes) return 0 ;;
    *) return 1 ;;
  esac
}

base_env=(
  ENABLE_NIKKI=true
  ENABLE_UPNP=true
  ENABLE_MOSDNS=true
  ENABLE_DOCKERMAN=false
  ENABLE_WIREGUARD=true
  ENABLE_DUFS=true
  ENABLE_IPSEC=true
  ENABLE_ORIGINAL_MODEM=false
  ENABLE_QMODEM=true
  ENABLE_QMODEM_NEXT=true
  ENABLE_QMODEM_LUA=false
  ENABLE_LUCKY=true
)

run_static_checks() {
  log "Running static checks"
  bash -n "$ROOT_DIR/scripts/local-build.sh"
  bash -n "$ROOT_DIR/scripts/coverage-test.sh"
  # Only check committed changes for whitespace errors to avoid
  # false positives from uncommitted CRLF normalization in working tree
  (cd "$ROOT_DIR" && git diff --cached --check) 2>/dev/null || true
}

run_profile() {
  local name="$1"
  local mode="$2"
  shift 2
  local source_dir="$SOURCE_DIR_ROOT"
  local artifacts_dir="${ARTIFACTS_DIR_ROOT}-${name}"
  local args=(--config-only)

  if [ "$mode" = "full" ]; then
    args=()
  fi

  log "Running ${mode} profile: ${name}"
  (
    cd "$ROOT_DIR"
    env \
      SOURCE_DIR="$source_dir" \
      ARTIFACTS_DIR="$artifacts_dir" \
      THREADS="$THREADS" \
      SKIP_FEEDS_UPDATE=true \
      "${base_env[@]}" \
      "$@" \
      bash scripts/local-build.sh "${args[@]}"
  )
}

run_named_profile() {
  local name="$1"
  local mode="${2:-config}"

  case "$name" in
    default)
      run_profile default "$mode"
      ;;
    minimal)
      run_profile minimal "$mode" \
        ENABLE_NIKKI=false ENABLE_UPNP=false ENABLE_MOSDNS=false ENABLE_QMODEM=false \
        ENABLE_WIREGUARD=false ENABLE_DUFS=false ENABLE_IPSEC=false ENABLE_LUCKY=false
      ;;
    mosdns-only)
      run_profile mosdns-only "$mode" \
        ENABLE_NIKKI=false ENABLE_MOSDNS=true
      ;;
    nikki-only)
      run_profile nikki-only "$mode" \
        ENABLE_NIKKI=true ENABLE_MOSDNS=false
      ;;
    original-modem)
      run_profile original-modem "$mode" \
        ENABLE_NIKKI=false ENABLE_MOSDNS=false ENABLE_ORIGINAL_MODEM=true ENABLE_QMODEM=false ENABLE_QMODEM_NEXT=false ENABLE_QMODEM_LUA=false
      ;;
    qmodem)
      run_profile qmodem "$mode" \
        ENABLE_NIKKI=false ENABLE_MOSDNS=false ENABLE_ORIGINAL_MODEM=false ENABLE_QMODEM=true ENABLE_QMODEM_NEXT=true ENABLE_QMODEM_LUA=false
      ;;
    qmodem-lua)
      run_profile qmodem-lua "$mode" \
        ENABLE_NIKKI=false ENABLE_MOSDNS=false ENABLE_ORIGINAL_MODEM=false ENABLE_QMODEM=true ENABLE_QMODEM_NEXT=false ENABLE_QMODEM_LUA=true
      ;;
    all-compatible)
      run_profile all-compatible "$mode" \
        ENABLE_NIKKI=true ENABLE_UPNP=true ENABLE_MOSDNS=true ENABLE_DOCKERMAN=true \
        ENABLE_WIREGUARD=true ENABLE_DUFS=true ENABLE_IPSEC=true ENABLE_LUCKY=true \
        ENABLE_ORIGINAL_MODEM=false ENABLE_QMODEM=true ENABLE_QMODEM_NEXT=true ENABLE_QMODEM_LUA=false
      ;;
    vpn-extras)
      run_profile vpn-extras "$mode" \
        ENABLE_NIKKI=false ENABLE_MOSDNS=false ENABLE_QMODEM=false \
        ENABLE_WIREGUARD=true ENABLE_DUFS=true ENABLE_IPSEC=true
      ;;
    dockerman)
      run_profile dockerman "$mode" \
        ENABLE_NIKKI=false ENABLE_MOSDNS=false ENABLE_DOCKERMAN=true
      ;;
    *)
      echo "Unknown coverage profile: $name" >&2
      exit 2
      ;;
  esac
}

profiles_for_set() {
  case "$PROFILE_SET" in
    quick)
      printf '%s\n' default qmodem
      ;;
    full)
      printf '%s\n' default minimal mosdns-only nikki-only original-modem qmodem qmodem-lua all-compatible dockerman vpn-extras
      ;;
    *)
      echo "Unknown PROFILE_SET: $PROFILE_SET" >&2
      exit 2
      ;;
  esac
}

run_profiles_parallel() {
  local mode="$1"
  shift
  local profiles=("$@")
  local failed=0

  if is_true "${COVERAGE_PARALLEL:-false}"; then
    local pids=()
    for profile in "${profiles[@]}"; do
      [ -n "$profile" ] || continue
      (
        run_named_profile "$profile" "$mode"
      ) &
      pids+=($!)
    done

    for i in "${!pids[@]}"; do
      wait "${pids[$i]}" || {
        echo "Profile '${profiles[$i]}' FAILED" >&2
        failed=1
      }
    done
  else
    # Sequential: each profile fully reuses SOURCE_DIR_ROOT in turn.
    # This avoids .git/index.lock races, feeds.tmp/.packageinfo
    # clobbering, and parallel-config overlapping across profiles.
    for profile in "${profiles[@]}"; do
      [ -n "$profile" ] || continue
      if ! run_named_profile "$profile" "$mode"; then
        echo "Profile '$profile' FAILED" >&2
        failed=1
      fi
    done
  fi

  return "$failed"
}

main() {
  run_static_checks

  local profiles=()
  while IFS= read -r profile; do
    [ -n "$profile" ] && profiles+=("$profile")
  done < <(profiles_for_set)

    log "Running ${#profiles[@]} profiles (parallel=${COVERAGE_PARALLEL})..."
  if ! run_profiles_parallel config "${profiles[@]}"; then
    die "One or more coverage profiles failed"
  fi

  if [ -n "$FULL_BUILD_PROFILE" ]; then
    run_named_profile "$FULL_BUILD_PROFILE" full
  fi

  log "Coverage test set '${PROFILE_SET}' completed"
}

main "$@"
