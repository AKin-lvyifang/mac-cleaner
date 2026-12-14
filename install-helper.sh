#!/bin/zsh
# 安装管理员助手：让 Mac Cleaner 不输密码就能重启 fseventsd 等 root 系统服务
# 用法：sudo ./install-helper.sh      卸载：sudo ./install-helper.sh --uninstall
set -e
cd "$(dirname "$0")"
HELPER="/Library/PrivilegedHelperTools/io.github.maccleaner.helper"
RULE="/etc/sudoers.d/maccleaner"
[ "$(id -u)" = 0 ] || { echo "请用 sudo 运行"; exit 1; }
if [ "$1" = "--uninstall" ]; then rm -f "$HELPER" "$HELPER-pid" "$RULE"; echo "已卸载管理员助手"; exit 0; fi
WHO="${SUDO_USER:-$1}"          # 从 App 菜单安装时，用户名作为参数传进来
[[ "$WHO" =~ '^[A-Za-z_][A-Za-z0-9._-]*$' && "$WHO" != root ]] || { echo "用户名无效"; exit 1; }

# 应用包随附已编译的专用助手，从源码安装时先以普通用户身份编译。
BINARY=./MacCleanerHelper
if [[ -f ./MacCleaner.swift ]]; then BINARY=./build/MacCleanerHelper; fi
[[ -x "$BINARY" ]] || { echo "未找到新版助手，请先编译 MacCleanerHelper"; exit 1; }

# 助手放在只有 root 能改的目录，防止被替换成别的程序
install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
install -o root -g wheel -m 755 "$BINARY" "$HELPER-pid"
install -o root -g wheel -m 755 helper.sh "$HELPER"

# 只放行这一个程序，写完先让系统校验语法，不通过就不生效
TMP=$(mktemp)
echo "$WHO ALL=(root) NOPASSWD: $HELPER" > "$TMP"
visudo -cf "$TMP" >/dev/null
install -o root -g wheel -m 440 "$TMP" "$RULE"; rm -f "$TMP"
echo "已安装：$HELPER（仅 $WHO 可免密码调用）"
