#!/usr/bin/env bash
# 實驗:在 Pi 5 / Jetson 上測試 GitHub 組好的相機套件。互動選單,不用記指令。
# 用法:解開 spoonfull-realsense-linux-arm64.tar.gz 後執行 ./spoonfull-realsense/test-on-device.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PY="$HERE/python/bin/python3"
BRIDGE="$HERE/bin/realsense-bridge"
RULES_SRC="$HERE/udev/99-realsense-libusb.rules"
RULES_DST="/etc/udev/rules.d/99-realsense-libusb.rules"

install_udev() {
  if [[ -f "$RULES_DST" ]] && cmp -s "$RULES_SRC" "$RULES_DST"; then
    echo "已經裝過相同的規則,不用再裝。"
    return 0
  fi
  if [[ -f "$RULES_DST" ]]; then
    echo "$RULES_DST 已存在但內容不同 (可能是之前自己編 librealsense 裝的):"
    diff "$RULES_DST" "$RULES_SRC" | head -20
  fi
  read -r -p "要寫入 $RULES_DST 並重新載入 udev 嗎?(需要密碼) [y/N] " ans
  [[ "$ans" == [yY] ]] || { echo "略過。"; return 0; }
  sudo install -m 644 "$RULES_SRC" "$RULES_DST" &&
    sudo udevadm control --reload-rules && sudo udevadm trigger &&
    echo "完成。請把相機拔掉再插回去。" || echo "安裝 udev 規則失敗 (見上方訊息)。"
}

probe() {
  echo "偵測中 (最多 30 秒)…"
  timeout 30 "$BRIDGE" --probe
  echo "結束碼 $? (0 = 找到相機、2 = 找不到、124 = 逾時)"
}

capture() {
  local dir="$HOME/rs-test/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$dir" || { echo "無法建立 $dir"; return 1; }
  echo "拍照中 (最多 60 秒)…"
  if timeout 60 "$BRIDGE" --once "$dir/color.png" "$dir/depth.png" "$dir/meta.json"; then
    echo "完成,檔案在 $dir"
    ls -la "$dir"
  else
    echo "拍照失敗,結束碼 $?"
  fi
}

versions() {
  cat "$HERE/VERSIONS.txt"
  echo "--- 機器"
  uname -m
  (. /etc/os-release && echo "$PRETTY_NAME")
  tr -d '\0' 2>/dev/null < /proc/device-tree/model && echo
  echo "--- 實際載入的 librealsense (確認沒有用到 /usr/local 裡自己編的那份)"
  find "$HERE/python/lib" -path '*pyrealsense2*' \( -name '*.so' -o -name '*.so.[0-9]*' \) -type f -exec ldd {} \; | grep -E 'realsense|usb|not found'
}

run_app() {
  local app=""
  for c in /opt/spoonfull/spoonfull_flutter_app "$HOME/.local/share/spoonfull/app/spoonfull_flutter_app"; do
    [[ -x "$c" ]] && { app="$c"; break; }
  done
  [[ -n "$app" ]] || { echo "找不到已安裝的 App (/opt/spoonfull 或 ~/.local/share/spoonfull/app)。"; return 1; }
  if systemctl is-active --quiet spoonfull-kiosk 2>/dev/null; then
    echo "kiosk 服務正在執行,相機會被占用。請先在 spoonfull.py 選單關掉 App 再試。"
    return 1
  fi
  echo "用這包的 Python 開 App:$app (關掉 App 後回到選單)"
  SPOONFULL_PYTHON="$PY" SPOONFULL_REALSENSE_BRIDGE="$HERE/realsense_bridge.py" "$app"
}

PS3=$'\n請選擇 (輸入數字): '
options=("安裝相機權限規則 (udev,需要密碼)" "偵測相機 (--probe)" "拍一張照片 (--once)" "列出版本與連結的函式庫" "用這包開 App 測試拍照" "離開")
while true; do
  echo
  echo "=== Spoonfull 相機套件測試 ==="
  select opt in "${options[@]}"; do
    case "$REPLY" in
      1) install_udev ;;
      2) probe ;;
      3) capture ;;
      4) versions ;;
      5) run_app ;;
      6) exit 0 ;;
      *) echo "請輸入 1–6。" ;;
    esac
    break
  done
done
