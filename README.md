# ImmortalWrt H5000M 自动编译

[![Build](https://github.com/iuu6/Hiveton-H5000M/actions/workflows/build.yml/badge.svg)](https://github.com/iuu6/Hiveton-H5000M/actions/workflows/build.yml)

基于 [`padavanonly/immortalwrt-mt798x-24.10`](https://github.com/padavanonly/immortalwrt-mt798x-24.10) 的 `mt798x-mt799x-6.6-mtwifi` 分支，为 **Hiveton H5000M (MT7992 filogic)** 自动编译固件。

固件下载：[Releases](https://github.com/iuu6/Hiveton-H5000M/releases)

本仓库只通过 **GitHub Actions** 编译，不提供本地/Windows 编译脚本。

| 项目 | 值 |
| --- | --- |
| 默认地址 | `192.168.6.1` / `immortalwrt.lan` |
| 用户名 | `root` |
| 密码 | `admin` |

---

## 仓库结构

```
.
├── .github/workflows/build.yml   # 唯一的 GitHub Actions 工作流
├── feeds.conf.default            # OpenWrt feeds 配置（含 Nikki / QModem 第三方源）
├── h5000m.extra.config           # 追加到 .config 的本机特定配置
├── patches/
│   ├── mtwifi-apcli-active-only.patch # MTK WiFi AP/APCLI active-only 持久补丁
│   └── mtk-hnat-local-dest.patch      # MTK HNAT 本地地址不卸载补丁（修复 WiFi 访问后台）
└── scripts/
    ├── local-build.sh    # CI 唯一的构建入口（GitHub Actions 直接调用）
    ├── coverage-test.sh  # 覆盖性配置测试
    └── check-deps.sh     # 依赖自检脚本
```

---

## 功能开关

工作流手动触发（`workflow_dispatch`）时可勾选/取消以下功能；定时构建与 push/PR 触发使用下表默认值。

| 变量 / input | 默认 | 说明 |
| --- | --- | --- |
| `enable_nikki` | `true` | Nikki / mihomo-meta 代理 |
| `enable_upnp` | `true` | UPnP IGD |
| `enable_mosdns` | `true` | MosDNS + v2ray-geodata |
| `enable_dockerman` | `false` | DockerMan + dockerd |
| `enable_wireguard` | `true` | WireGuard（`wireguard-tools` + `kmod-wireguard` + `luci-proto-wireguard`，在 网络→接口 里新建 WireGuard 协议接口即可配置） |
| `enable_dufs` | `true` | dufs（Rust 静态文件服务器 + LuCI 面板，支持上传/下载/WebDAV）。首次编译需要构建 Rust host 工具链，**会显著增加编译时间** |
| `enable_ipsec` | `true` | IPsec（strongSwan + `luci-app-ipsec-vpnd`，IKEv1 PSK/Xauth 站点/漫游 VPN 服务端，含内核 `kmod-ipsec`/`kmod-ipsec4`/`kmod-ipsec6`） |
| `enable_original_modem` | `false` | 上游原版 modem（luci-app-modem + ModemManager，支持 Quectel RG501Q-EU/RM5xxQ 等 QMI 5G 模块）。与 QModem **互斥**——同时启用会被自动关闭 |
| `enable_qmodem` | `true` | QModem（FUjr/QModem，Quectel/Fibocom/MEIG/SIMCOM 5G modem LuCI 面板）。与原版 modem **互斥** |
| `enable_qmodem_next` | `true` | QModem 新版 JS LuCI (`luci-app-qmodem-next`)。与 `enable_qmodem_lua` 互斥——默认启用新版 |
| `enable_qmodem_lua` | `false` | QModem 经典 Lua LuCI (`luci-app-qmodem`)。与 `enable_qmodem_next` 互斥 |
| `enable_lucky` | `true` | lucky（`gdy666/lucky`：端口转发/反向代理/DDNS/IPv4 STUN 内网穿透 + LuCI 面板）。第三方 feed，`lucky` 本体是预编译二进制（非源码编译，`PKG_HASH:=skip` 无校验和锁定）。不像官方 feed 的包，这个没法以后 `opkg install` 装——不编进去的话以后想用得重新编译+刷机，所以默认开启（体积成本几乎为零） |

对应到本地环境变量（`scripts/local-build.sh` 直接读取）：`ENABLE_NIKKI` / `ENABLE_UPNP` / `ENABLE_MOSDNS` / `ENABLE_DOCKERMAN` / `ENABLE_WIREGUARD` / `ENABLE_DUFS` / `ENABLE_IPSEC` / `ENABLE_LUCKY` / `ENABLE_ORIGINAL_MODEM` / `ENABLE_QMODEM` / `ENABLE_QMODEM_NEXT` / `ENABLE_QMODEM_LUA`。

### 固件升级

本仓库不集成 Attended Sysupgrade（该功能需要自建 ASU 服务器才能识别本仓库的自定义插件组合，对个人 fork 不划算）。升级固件的方式：去 [Releases](https://github.com/iuu6/Hiveton-H5000M/releases) 手动下载最新 `.bin`，然后在 LuCI「系统 → 备份/升级 → 刷写新固件镜像」页面上传该文件刷入即可——这是 LuCI 自带能力，无需额外插件。

---

## GitHub Actions

- **触发条件**：
  - 每周五 16:00 UTC（北京时间周六 00:00）定时构建；
  - `push` 到 `main` 分支；
  - 针对 `main` 分支的 `pull_request`（用于在合并前验证改动）；
  - Actions 页面手动 `workflow_dispatch`。
- 手动触发时所有 `enable_*` 与 `publish_release` 都是布尔输入；不勾选 `publish_release` 时只上传 Artifact，不创建 Release。
- 勾选 `publish_release` 时发布到固定 `latest` tag，并标记为 GitHub Latest Release；不会再作为 pre-release 发布。PR 触发时始终跳过发布，只构建 + 上传 Artifact 用于验证。
- 手动触发时可勾选 `run_config_coverage`，并选择 `coverage_profile_set=quick/full`；需要固件级冒烟时填写 `full_build_smoke_profile`。
- coverage 配置测试与固件编译并行运行，不阻塞 Release 发布时间。
- feeds 更新失败会直接中止，避免在 GitHub Actions 中生成缺插件/缺依赖的固件。
- Artifact 内会包含 `build.config` 与 `enabled-packages.txt`，可直接确认 WiFi 补丁、MosDNS、Nikki、QModem 等功能是否进入最终配置。
- 运行器可在手动触发时选择：`github-hosted`（默认）或 `self-hosted`。选择 `self-hosted` 走你自己注册的 runner（详见下节），避免 free 账户被锁或分钟数不够时编译中断。

覆盖测试能显著降低回归风险，但不能证明固件"完全没有 bug"。无线环境、硬件状态、运营商网络、插件上游服务、运行时配置和客户端行为仍需要刷机后的真实设备验证。

---

## Self-hosted runner（free 账户被锁时仍能编译）

GitHub Actions 的免费额度（私有仓 2000 分钟/月）或 billing 锁定时，github-hosted runner 会被拒绝拉 job。本 workflow 支持 `runner_type=self-hosted` 走你自己的机器。

### 1. 在仓库上添加 runner

1. 进入仓库页面 → **Settings** → **Actions** → **Runners** → **New self-hosted runner**
2. 选择 Linux x64，GitHub 会给出一段注册脚本。推荐同时勾选"Disable default runners on this repo"以外的额外能力。
3. 在 runner 标签处至少加：`linux`, `x64`, `h5000m`（默认值。如需加 GPU/快存机器也可自定义标签，运行时在 workflow_dispatch 的 `self_hosted_labels` 里填入）。

### 2. 准备 runner 环境

```bash
# Ubuntu 22.04/24.04 推荐。Runner 需要以下依赖（参考 local-build.sh "安装编译依赖"步骤）：
sudo apt-get update && sudo apt-get install -y --no-install-recommends \
  build-essential ccache python3 libncurses5-dev libssl-dev libgmp3-dev libmbedtls-dev \
  zlib1g-dev autoconf automake libtool patch gcc g++ gawk gettext unzip file wget curl \
  rsync zstd golang-go rustc cargo git ack antlr3 asciidoc binutils bison bzip2 clang cmake \
  cpio device-tree-compiler fastjar flex gcc-multilib g++-multilib gnutls-dev gperf haveged \
  help2man intltool lib32gcc-s1 libc6-dev-i386 libelf-dev libfuse-dev libglib2.0-dev \
  libltdl-dev libmpc-dev libmpfr-dev libncursesw5-dev libpython3-dev libreadline-dev lld llvm \
  lrzsz mkisofs msmtp nano ninja-build p7zip p7zip-full pkgconf python3-pip python3-ply \
  python3-pyelftools python3-setuptools qemu-utils re2c scons squashfs-tools subversion swig \
  texinfo uglifyjs upx-ucl vim xmlto xxd

# 起码 30 GB 空闲磁盘（ccache 拉满可上 50 GB）。
```

### 3. 启动 runner

```bash
mkdir -p ~/actions-runner && cd ~/actions-runner
# （从 GitHub 页面拷贝的 ./config.sh --url ... --token ...）
./config.sh --labels linux,x64,h5000m
./svc.sh install && ./svc.sh start    # 作为 systemd 服务运行
```

### 4. 手动触发走 self-hosted

Actions → Run workflow → `runner_type` 选 `self-hosted`（默认 `linux,x64,h5000m` 标签）→ Run。任务会在你自己的 runner 上跑，不走 GitHub 额度。

### 5. 重要限制

- 如果 GitHub **org 整体**被锁定（例如未付款超过某些阈值），self-hosted runner 也可能拉不到 job——这种情况必须先在 https://github.com/settings/billing 解锁。
- self-hosted runner 必须是本 workflow 信任的机器。GitHub 仓库的设置默认要求组织所有者批准新 runner。
- 不要让 runner 以 root 运行（用普通用户 + sudo；脚本里 `apt-get` / 磁盘清理步骤会在 self-hosted 下自动跳过）。

---

## 持久修复要点

`patches/mtwifi-apcli-active-only.patch` 解决 MTK WiFi AP/APCLI 在禁用部分 VIF 时仍占用 BSSID 预算导致 AP 无法起来的问题：

- `mtwifi_cfg` 增加 `cfg_is_true` / `vif_is_enabled` / `sorted_vif_indices`；按启用 VIF 计算 `BssidNum` 并跳过 disabled VIF；
- `netifd/mtwifi.sh` 中 `mtwifi_vif_ap_set_data` / `mtwifi_vif_sta_set_data` 对 `disabled="1"` 早退；
- 应用方式：`local-build.sh` 在 `apply_package_fixes` 阶段对 `immortalwrt/` 执行幂等 forward / reverse dry-run；重复运行安全。

`patches/mtk-hnat-local-dest.patch` 修复开启 HNAT 后 WiFi 客户端无法访问路由器后台（且无线本地流量被误卸载）的问题：

- 在 `mtk_hnat` 驱动的 `is_ppe_support_type()` 里对 IPv4 / IPv6 增加"目的地址为本地地址（`RTN_LOCAL` / `ipv6_chk_addr`）则不卸载"的判断；
- 该函数是 IPv4 / IPv6 / bridge 三个 pre-routing hook 的公共闸门，因此一处修复覆盖所有无线/有线入口，转发流量不受影响；
- 应用方式同 `mtwifi` 补丁：`apply_package_fixes` 幂等 forward / reverse dry-run + `grep` 校验，重复运行安全。

其它内嵌修复：QMI WWAN 驱动适配 Linux 6.6、Go feed 强制 `sbwml/packages_lang_golang -b 24.x`、`mihomo-meta` 冲突剥离、`ebtables` 源镜像在匹配到 netfilter URL 时才替换。MosDNS 的 Go 1.24 兼容不再用逐条硬编码依赖版本降级：脚本会在补丁层归一化（mosdns 剥掉 update-dependencies 补丁里的 go.mod/go.sum hunk），并在 `Build/Prepare` 里用通用正则重新钉住 `go`/`toolchain` 指令，上游再次升级版本时不会静默失效，而是被归一化或直接报错。

插件源码修复：启用 Nikki 时会在 feed 更新失败/缺失后补拉 `nikkinikki-org/OpenWrt-nikki`，并校验 `nikki` / `mihomo-meta`；启用 QModem 时会在 feed 更新失败/缺失后补拉 `FUjr/QModem`，并对其 Makefile 中引用的、immortalwrt-24.10 里不存在的 Qualcomm MHI/NSS 依赖（`kmod-mhi-wwan*`、`kmod-qca-nss-drv`）做剥离，避免 feeds install 阶段刷屏 WARNING。`luci-app-turboacc-mtk`（MTK HNAT / SFE / Shortcut-FE LuCI 面板）与 `luci-app-Airpifanctrl` 不在所用 feeds 中（immortalwrt 24.10 luci 与 immortalwrt-mt798x-24.10 上游分支都未携带），脚本会从 `hanwckf/immortalwrt-mt798x` 与 `padavanonly/immortalwrt-mt798x-6.6` 仓库拉取后拷贝到 `package/mtk/applications/` 下，并加上 verify 校验，避免 `.config` 静默丢失。

流量统计：老版本常见的 `luci-app-wrtbwmon` 已经从 ImmortalWrt/OpenWrt 官方 feed 里彻底移除（`packages`/`luci` 两个源全量搜索均未命中），本仓库改用官方 feed 里现役维护的 `nlbwmon`（`net/nlbwmon` + `applications/luci-app-nlbwmon`）常驻开启，走 netlink 读取内核已有的 conntrack 字节计数器统计每台设备的上传/下载流量，LuCI 面板在「状态」分类下按 MAC/主机名展示图表化的日/周/月统计。显式声明了 `libubox`/`libnl-tiny`/`zlib`/`kmod-nf-conntrack-netlink` 这几个 DEPENDS 并加了 `verify_enabled_pkg` 校验，防止上游 base.config 把某个依赖静默关掉导致面板装了但用不了。

UPnP 修复：`luci-app-upnp` 依赖虚拟包 `miniupnpd`，fw4 构建中显式选择 `miniupnpd-nftables` 与 `rpcd-mod-ucode`，避免 `defconfig` 将 `luci-app-upnp` 自动关闭。若上游源码引用 `libcrypt-compat` 但当前 feeds 未定义该包，构建脚本会补一个 glibc 条件下的兼容包定义，避免包扫描阶段刷屏 warning。

WireGuard / dufs / IPsec：三者均来自 `feeds.conf.default` 里已经配置好的官方 `packages` / `luci` feed（immortalwrt/packages、immortalwrt/luci），不需要额外的 `src-git` 源，也不需要像 Nikki/QModem 那样手动补拉。`wireguard-tools` + `kmod-wireguard` 直接来自 OpenWrt 源码树（内核 6.6 原生支持 WireGuard，`CONFIG_PACKAGE_kmod-wireguard=y` 即可开启），`luci-proto-wireguard` 提供在「网络 → 接口」里新建 WireGuard 接口的 LuCI 支持。dufs 是 Rust 编写的静态文件服务器（`net/dufs`），依赖 OpenWrt buildroot 自带的 `rust/host` 工具链编译，**首次构建会显著拉长编译时间**（Rust host 工具链本身编译较慢，其后 ccache 可复用）。IPsec 选用 `luci-app-ipsec-vpnd`（IKEv1 PSK/Xauth 服务端）而非更底层的 `luci-app-strongswan-swanctl`，因为前者有完整的 LuCI 表单和 zh-cn 翻译，配置门槛更低；同时显式开启内核 `kmod-ipsec` / `kmod-ipsec4` / `kmod-ipsec6`，保证走内核 XFRM 路径而非纯用户态处理，转发性能更好。

lucky（默认开启，`ENABLE_LUCKY=false` 关闭）：端口转发/反向代理/DDNS/IPv4 STUN 内网穿透 + LuCI 面板，来自 `gdy666/luci-app-lucky` 第三方 `src-git` feed（不在 immortalwrt 官方 feed 里，接入方式跟 Nikki/QModem 一样，`ENABLE_LUCKY=false` 时脚本会把这个 feed 从 `feeds.conf.default` 里剔除并清理已拉取的目录）。不像官方 feed 的包能靠 `opkg install` 后装，这类自定义 feed 的包只能在编译时选中，所以默认开启——反正就是下载一个几 MB 的预编译二进制，不用编译，成本很低。DDNS/WOL 这类跟原生 `luci-app-ddns`/`etherwake` 重叠的功能没有额外意义，lucky 的价值主要在没有公网 IP、需要端口转发/内网穿透的场景。**注意**：`lucky` 这个包本身是从 GitHub Release 下载预编译的按架构区分的二进制（本仓库用的是 arm64），不是从源码编译，且 `PKG_HASH:=skip` 没有校验和锁定——上游源码是公开的（Go，GPL-3.0），但打包方式选择了预编译二进制而非源码编译，属于信任 GitHub Release 内容不被篡改的模式，跟之前移除的 AdGuardHome 是同一套路数。

Modem 二选一：`ENABLE_ORIGINAL_MODEM` 与 `ENABLE_QMODEM` 互斥，由 `resolve_modem_stack()` 在 `local-build.sh` 启动早期强制仲裁（同时开启时自动关闭原版 modem，并打印告警）。原版 modem 走上游 `luci-app-modem` + `modemmanager` + `libqmi`，底层驱动来自 immortalwrt feeds 的 `quectel-qmi-wwan` / `fibocom-qmi-wwan`；QModem 走 `FUjr/QModem` 自带的 `kmod-qmi_wwan_{q,f,s}` 驱动，覆盖 Quectel RG501Q-EU / RM5xxQ、Fibocom FM350、MEIG SLM320、SIMCom SIM8200 等更广的 5G 模块型号（USB qmi/gobinet/ecm/mbim/rndis/ncm + PCIe qmi/gobinet/mbim）。两者的内核模块同名（`qmi_wwan_q.ko` 等），因此不能同时加载，`enable_modem_stack_config()` 只会为当前生效的一路声明依赖。QModem 默认使用新版纯 JS LuCI（`luci-app-qmodem-next`），可通过 `ENABLE_QMODEM_LUA=true ENABLE_QMODEM_NEXT=false` 切换回经典 Lua 版。`coverage-test.sh` 提供 `original-modem`、`qmodem`、`qmodem-lua` 三个 profile 分别验证。

IPv6 基础设施：上游 `mt7987_mt7992.config` 默认开启了 `IPV6=y` 但保留 IPv6 netfilter 链路（kmod-ip6tables / kmod-ipt-nat6 / libip6tc / ip6tables-extra 等）全部 `is not set`。本项目同时启用多代组件（Nikki / MosDNS），它们都在 IPv6 路由转发时调用 ip6tables / ip6tables-mod-nat，若不补齐 IPv6 netfilter 栈，运行时会拿到 `can't initialize iptables table 'filter'` + 模块缺失。`h5000m.extra.config` 默认补齐 `kmod-nf-ipt6` / `kmod-ip6tables` / `kmod-ip6tables-extra` / `kmod-ipt-nat6` / `kmod-nf-nat6` / `kmod-ip6-tunnel` / `libip6tc` / `ip6tables-mod-nat` / `ip6tables-extra` / `ip6tables-nft` / `ip6tables-zz-legacy`，使 LAN/WAN IPv6 RA+DHCPv6、NDP、IPv6 NAT、fw4 IPv6 转发均能工作。

MTK HNAT / 网络加速：MT798x 默认启用 `kmod-mediatek_hnat`（硬件 NAT offload），`mtk_hnat_nf_hook` 在 `NF_INET_PRE_ROUTING @ NF_IP_PRI_MANGLE-1` 与 `NF_INET_PRE_ROUTING @ NF_IP_PRI_FIRST+1` 等多个优先级点向 netfilter 注册 hook，在命中硬件流表时调用 `dev_queue_xmit` 直接转发，避免 fw4 / nftables 介入。

**本仓库已内置修复**：`patches/mtk-hnat-local-dest.patch` 在 `is_ppe_support_type()`（IPv4/IPv6/bridge 三个 pre-routing hook 的公共入口）里加入"目的地址是本地地址（`RTN_LOCAL`）就不卸载"的判断。这样发往路由器自身 IP（192.168.6.1）的流永远不会被 HNAT 变成 LAN→WAN 硬件捷径，而是正常走 INPUT 链。转发型 LAN↔WAN 流量不受影响（其目的地址不是 `RTN_LOCAL`）。`local-build.sh` 在 `apply_package_fixes` 阶段幂等应用并校验该补丁。

修复前的问题表现：

- **从 LAN（插线）访问路由器后台**（192.168.6.1）：包被识别为本地 INPUT，HNAT hook 返回 NF_ACCEPT，流走 INPUT 链。正常工作。
- **从 WiFi 客户端访问路由器后台**（192.168.6.1）：HNAT 为该流（5 元组）生成 hardware shortcut 后，后续包被 `do_hnat_ge_to_ext()` → `dev_queue_xmit()` 直接转走，跳过 INPUT 链。表现是 `curl http://192.168.6.1/` 超时/拒接、浏览器白页，同时无线客户端侧的网络加速也可能把本地流量误卸载导致无线网络异常。

`luci-app-turboacc-mtk` 面板中的"软件流卸载" / "HNAT"开关实际控制 UCI 选项转 sysfs 写入（`/sys/kernel/debug/hnat/`）。若刷入的是未带本补丁的旧固件，临时规避方式：路由器后台 → 网络 → Turbo ACC → 取消启用 **Software flow offloading**（Shortcut-FE）和 **Hardware NAT** → "Apply"；或运行 `echo 0 > /sys/kernel/debug/hnat/hooks` 临时挂起 HNAT hook。

---

## 许可证

继承上游 ImmortalWrt 项目许可证。
