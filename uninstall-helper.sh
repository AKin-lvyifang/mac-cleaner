#!/bin/sh
# 仅用于移除旧版 Mac Cleaner 的管理员助手和授权。
set -eu
[ "$(/usr/bin/id -u)" = 0 ] || { echo "请用 sudo 运行"; exit 1; }
/bin/rm -f /etc/sudoers.d/maccleaner \
  /Library/PrivilegedHelperTools/io.github.maccleaner.helper \
  /Library/PrivilegedHelperTools/io.github.maccleaner.helper-pid
echo "已卸载旧版管理员助手"
