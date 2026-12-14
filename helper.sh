#!/bin/sh
# maccleaner-helper-pid-v2
# sudo 只放行此入口。专用程序再次从内核核对 PID、启动时间、UID 和实际系统路径。
set -eu
[ "$#" -eq 4 ] || exit 1
case "$1" in ''|*[!0-9]*|0|1) exit 1 ;; esac
case "$4" in
  /System/Library/*/fseventsd|/System/Library/*/mds|/System/Library/*/mds_stores|/usr/libexec/audiomxd|/usr/sbin/coreaudiod) ;;
  *) exit 1 ;;
esac
exec /Library/PrivilegedHelperTools/io.github.maccleaner.helper-pid "$@"
