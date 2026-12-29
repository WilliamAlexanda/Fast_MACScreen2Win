#!/bin/zsh
# 双击启动：把 5K iMac 当扩展屏。启动后待命，iMac 上打开 ScreenStream.app 才创建虚拟屏，退出后自动撤掉。关闭这个窗口即停止
# 界面大小会记住上次的选择；带参数运行时不弹窗，直接传给 sender --imac
cd "${0:A:h}"
[[ -x sender ]] || ./build.sh || exit 1
if (( $# == 0 )); then
  CONF=~/.screenstream_imac
  SIZES=("1920x1080  图标最大" "2048x1152  较大" "2304x1296  较小" "2560x1440  最小，5K 逐像素最清晰")
  LAST=$(cat $CONF 2>/dev/null); DEF="${SIZES[(r)$LAST *]:-$SIZES[1]}"
  LIST="\"${(j:", ":)SIZES}\""
  C=$(osascript -e "choose from list {$LIST} with title \"iMac 扩展屏\" with prompt \"界面大小（都是 HiDPI）：\" default items {\"$DEF\"} OK button name \"开始\" cancel button name \"取消\"")
  [[ -z "$C" || "$C" == false ]] && exit 0
  echo "${C%% *}" > $CONF
  set -- --virtual "${C%% *}" --hidpi
fi
pkill -f 'sender --imac' && sleep 1
exec ./sender --imac "$@"
