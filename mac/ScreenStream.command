#!/bin/zsh
# ScreenStream 启动器：双击 → 选择屏幕 → 开始串流。关闭这个终端窗口即停止。
# 可以复制到桌面使用：会在 SCREENSTREAM_DIR（默认是本脚本所在目录）里找 sender。
DIR="${SCREENSTREAM_DIR:-$(cd "$(dirname "$0")" && pwd)}"
[[ -x "$DIR/sender" ]] || DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
SENDER="$DIR/sender"

if [[ ! -x "$SENDER" && -f "$DIR/sender.swift" ]]; then
  echo "首次运行，正在编译 sender…"
  "$DIR/build.sh" || exit 1
fi
if [[ ! -x "$SENDER" ]]; then
  osascript -e 'display alert "找不到 sender" message "请把本脚本放在 sender 所在的 mac 目录中，或设置 SCREENSTREAM_DIR。"'
  exit 1
fi

# 已经在串流的话先停掉旧的（否则端口被占用）
pkill -f "$SENDER --display" 2>/dev/null && sleep 0.5

SCREENS=("${(@f)$("$SENDER" --list 2>/dev/null | grep '^\[')}")
if [[ -z "${SCREENS[1]}" ]]; then
  echo "无法获取屏幕列表。请在 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 中允许「终端」，然后重新打开终端。"
  exit 1
fi

CHOICE=$(osascript - "${SCREENS[@]}" <<'APPLESCRIPT'
on run argv
  set c to choose from list argv with title "ScreenStream" with prompt "选择要串流到 Windows 的屏幕：" default items {item 1 of argv} OK button name "开始串流" cancel button name "取消"
  if c is false then return ""
  return item 1 of c
end run
APPLESCRIPT
)
[[ -z "$CHOICE" ]] && { echo "已取消"; exit 0; }
IDX=${${CHOICE#\[}%%\]*}

clear
echo "正在串流：$CHOICE"
echo
echo "Windows 端输入的 IP 地址："
for ifc in $(ifconfig -l); do
  ip=$(ipconfig getifaddr $ifc 2>/dev/null) && [[ -n "$ip" ]] && echo "   $ip   ($ifc)"
done
echo
echo "关闭这个窗口或按 Ctrl+C 停止串流。"
echo "────────────────────────────────────────"
"$SENDER" --display "$IDX" 2>&1 | grep --line-buffered -v "AVCaptureDeviceType"
