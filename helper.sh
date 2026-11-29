#!/bin/sh
# Mac Cleaner 管理员助手（以 root 运行）
# 只做一件事：重启下面写死的几个系统服务，系统会自动重开干净的。其他参数一律拒绝。
for name in "$@"; do
  case "$name" in
    fseventsd|audiomxd|coreaudiod|mds|mds_stores)
      /usr/bin/killall -TERM "$name" 2>/dev/null && echo "ok $name" || echo "fail $name" ;;
    *) echo "refused $name" ;;
  esac
done
