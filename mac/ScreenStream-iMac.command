#!/bin/zsh
# 双击启动：把 5K iMac 当扩展屏（iMac 上打开 ScreenStream.app）。关闭这个窗口即停止
cd "${0:A:h}"
[[ -x sender ]] || ./build.sh || exit 1
pkill -f 'sender --imac' && sleep 1
exec ./sender --imac "$@"
