#!/bin/zsh
# ScreenStream 启动器：双击 → 选择现有屏幕或创建虚拟屏 → 开始串流。关闭这个终端窗口即停止（虚拟屏也会随之移除）。
# 可以在桌面放它的替身/符号链接：会自动找到原目录里的 sender。
DIR="${SCREENSTREAM_DIR:-$(cd "$(dirname "$(readlink -f "$0")")" && pwd)}"
SENDER="$DIR/sender"
PREFS="$HOME/.screenstream_launcher"   # 记住上次的选择

if [[ ! -x "$SENDER" && -f "$DIR/sender.swift" ]]; then
  echo "首次运行，正在编译 sender…"
  "$DIR/build.sh" || exit 1
fi
if [[ ! -x "$SENDER" ]]; then
  osascript -e 'display alert "找不到 sender" message "请把本脚本放在 sender 所在的目录中，或设置 SCREENSTREAM_DIR。"'
  exit 1
fi

# 已经在串流的话先停掉旧的（否则端口被占用；旧的虚拟屏也会随之移除）
pkill -f "$SENDER --" 2>/dev/null && sleep 0.8

LAST_MODE="创建虚拟屏幕"; LAST_RES="1504 × 846"; LAST_HIDPI="开启 HiDPI"; LAST_FPS="65"
[[ -f "$PREFS" ]] && source "$PREFS"

# 选择帧率：结果放在 FPS；取消则返回非 0
choose_fps() {  # $1 = 提示里附加的说明
  local items=("60 fps" "65 fps" "75 fps" "90 fps" "120 fps" "144 fps" "自定义…")
  local def="${items[(r)$LAST_FPS fps]:-自定义…}"
  local c=$(osascript - "$def" "$1" "${items[@]}" <<'APPLESCRIPT'
on run argv
  set c to choose from list (items 3 thru -1 of argv) with title "ScreenStream" with prompt "帧率：" & (item 2 of argv) default items {item 1 of argv} OK button name "开始串流" cancel button name "取消"
  if c is false then return ""
  return item 1 of c
end run
APPLESCRIPT
)
  [[ -z "$c" ]] && return 1
  if [[ "$c" == "自定义…" ]]; then
    while true; do
      c=$(osascript - "$LAST_FPS" <<'APPLESCRIPT'
on run argv
  try
    set r to display dialog "输入帧率（1–240）：" default answer (item 1 of argv) with title "ScreenStream" buttons {"取消", "确定"} default button "确定" cancel button "取消"
    return text returned of r
  on error
    return ""
  end try
end run
APPLESCRIPT
)
      [[ -z "$c" ]] && return 1
      [[ "$c" == <1-240> ]] && break
      osascript -e 'display alert "请输入 1 到 240 之间的整数"' >/dev/null
    done
    FPS="$c"
  else
    FPS="${c% fps}"
  fi
}

# 1. 现有屏幕还是虚拟屏
MODE=$(osascript - "$LAST_MODE" <<'APPLESCRIPT'
on run argv
  try
    set r to display dialog "要串流哪种屏幕？" & return & return & "创建虚拟屏幕：新建一块只用来串流的屏幕，停止串流时自动移除。" with title "ScreenStream" buttons {"取消", "现有屏幕", "创建虚拟屏幕"} default button (item 1 of argv) cancel button "取消"
    return button returned of r
  on error
    return ""
  end try
end run
APPLESCRIPT
)
[[ -z "$MODE" ]] && { echo "已取消"; exit 0; }

if [[ "$MODE" == "创建虚拟屏幕" ]]; then
  # 2. 分辨率（逻辑分辨率，即「看起来像」的尺寸）
  RESOLUTIONS=(
    "1280 × 720  (16:9)" "1366 × 768  (16:9)" "1504 × 846  (16:9)" "1600 × 900  (16:9)"
    "1920 × 1080  (16:9)" "2048 × 1152  (16:9)" "2560 × 1440  (16:9)" "3200 × 1800  (16:9)" "3840 × 2160  (16:9)"
    "1280 × 800  (16:10)" "1440 × 900  (16:10)" "1680 × 1050  (16:10)" "1920 × 1200  (16:10)"
    "2560 × 1600  (16:10)" "2880 × 1800  (16:10)" "3840 × 2400  (16:10)"
  )
  DEFAULT_RES="${RESOLUTIONS[(r)$LAST_RES *]:-${RESOLUTIONS[3]}}"
  RES=$(osascript - "$DEFAULT_RES" "${RESOLUTIONS[@]}" <<'APPLESCRIPT'
on run argv
  set c to choose from list (items 2 thru -1 of argv) with title "ScreenStream" with prompt "虚拟屏幕分辨率（开启 HiDPI 时为「看起来像」的尺寸）：" default items {item 1 of argv} OK button name "下一步" cancel button name "取消"
  if c is false then return ""
  return item 1 of c
end run
APPLESCRIPT
)
  [[ -z "$RES" ]] && { echo "已取消"; exit 0; }
  RES_KEY="${RES%%  \(*}"                       # "1504 × 846"
  W="${RES_KEY%% ×*}"; H="${RES_KEY##*× }"

  # 3. HiDPI（实际宽度超过 6400 时 M2 无法采集，提示并默认不开启）
  NOTE=""; DEF_HIDPI="$LAST_HIDPI"
  if (( W * 2 > 6400 )); then
    NOTE="注意：开启后实际宽度 $((W * 2)) 像素，超过了 M2 的屏幕采集上限（6400），大概率无法串流，建议不开启。"
    DEF_HIDPI="不开启"
  elif (( W * H * 4 > 3840 * 2160 )); then
    NOTE="提示：开启后超过 4K，会缩放到 4K 以内再编码传输（M2 编码器 60fps 的上限）。"
  fi
  HIDPI=$(osascript - "$DEF_HIDPI" "$W" "$H" "$((W * 2))" "$((H * 2))" "$NOTE" <<'APPLESCRIPT'
on run argv
  set {d, w, h, w2, h2, note} to argv
  set msg to "是否开启 HiDPI？" & return & return & "开启：看起来像 " & w & "×" & h & "，实际 " & w2 & "×" & h2 & " 像素，文字清晰锐利（推荐）。" & return & "不开启：实际 " & w & "×" & h & " 像素。"
  if note is not "" then set msg to msg & return & return & note
  try
    set r to display dialog msg with title "ScreenStream" buttons {"取消", "不开启", "开启 HiDPI"} default button d cancel button "取消"
    return button returned of r
  on error
    return ""
  end try
end run
APPLESCRIPT
)
  [[ -z "$HIDPI" ]] && { echo "已取消"; exit 0; }
  PX=$(( W * H )); [[ "$HIDPI" == "开启 HiDPI" ]] && PX=$(( PX * 4 ))
  choose_fps "虚拟屏的刷新率会设成同样的值。$( (( PX > 6000000 )) && echo "（这个分辨率下 M2 编码约 12ms/帧，超过 75fps 会自动丢帧）")" || { echo "已取消"; exit 0; }
  ARGS=(--virtual "${W}x${H}" --fps "$FPS")
  [[ "$HIDPI" == "开启 HiDPI" ]] && ARGS+=(--hidpi)
  DESC="虚拟屏 ${W}×${H}$([[ "$HIDPI" == "开启 HiDPI" ]] && echo " HiDPI") @ ${FPS}fps"
  printf 'LAST_MODE=%q\nLAST_RES=%q\nLAST_HIDPI=%q\nLAST_FPS=%q\n' "$MODE" "$RES_KEY" "$HIDPI" "$FPS" > "$PREFS"
else
  SCREENS=("${(@f)$("$SENDER" --list 2>/dev/null | grep '^\[')}")
  if [[ -z "${SCREENS[1]}" ]]; then
    echo "无法获取屏幕列表。请在 系统设置 → 隐私与安全性 → 屏幕与系统音频录制 中允许「终端」，然后重新打开终端。"
    exit 1
  fi
  CHOICE=$(osascript - "${SCREENS[@]}" <<'APPLESCRIPT'
on run argv
  set c to choose from list argv with title "ScreenStream" with prompt "选择要串流到 Windows 的屏幕：" default items {item 1 of argv} OK button name "下一步" cancel button name "取消"
  if c is false then return ""
  return item 1 of c
end run
APPLESCRIPT
)
  [[ -z "$CHOICE" ]] && { echo "已取消"; exit 0; }
  choose_fps "实际帧率不会超过这块屏幕的刷新率（大多数是 60Hz）。" || { echo "已取消"; exit 0; }
  ARGS=(--display "${${CHOICE#\[}%%\]*}" --fps "$FPS")
  DESC="$CHOICE @ ${FPS}fps"
  printf 'LAST_MODE=%q\nLAST_RES=%q\nLAST_HIDPI=%q\nLAST_FPS=%q\n' "$MODE" "$LAST_RES" "$LAST_HIDPI" "$FPS" > "$PREFS"
fi

clear
echo "正在串流：$DESC"
echo
echo "Windows 端输入的 IP 地址："
for ifc in $(ifconfig -l); do
  ip=$(ipconfig getifaddr $ifc 2>/dev/null) && [[ -n "$ip" ]] && echo "   $ip   ($ifc)"
done
echo
echo "关闭这个窗口或按 Ctrl+C 停止串流。"
echo "────────────────────────────────────────"
"$SENDER" "${ARGS[@]}" 2>&1 | grep --line-buffered -v "AVCaptureDeviceType"
