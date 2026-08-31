#!/bin/sh
# 固件首次启动时运行的脚本，最终位于固件内的 /etc/uci-defaults/99-custom.sh
# 由 local-build.sh 的 apply_package_fixes() 复制进 files/etc/uci-defaults/。

uci set network.lan.ipaddr='192.168.1.1'
uci commit network

exit 0
