#!/bin/zsh
set -eu
cd "${0:A:h}"
if (( $# > 0 )); then
  print -u2 -- "OST-L2 不使用 IP 或端口。请在 App 中选择雷电接口。"
  exit 2
fi
[[ -x 'dist/OmniStage spatial receiver.app/Contents/MacOS/ost-l2-capture' ]] || ./build-app.sh
open 'dist/OmniStage spatial receiver.app'
