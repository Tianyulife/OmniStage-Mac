#!/bin/zsh
set -eu
cd "${0:A:h}"
[[ -x .build/ost-receiver ]] || ./build.sh
mkdir -p logs
while true; do
  if .build/ost-receiver "${1:-192.0.2.1}" "${2:-47186}"; then
    exit 0
  else
    receiver_rc=$?
  fi
  print -r -- "接收会话已退出（状态 $receiver_rc），2 秒后重新连接；新会话会重置全部音频和对象状态。"
  sleep 2
done
