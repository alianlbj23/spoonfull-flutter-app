#!/usr/bin/env bash
# 把 Spoonfull App 裝到「目前使用者」的桌面 (不需要 sudo)。
#
# 和 deploy/spoonfull.py 的「1 安裝 / 更新機台」不同:這支不裝系統套件、不設 kiosk 服務,
# 只把 App 放到家目錄並在桌面放一個圖示,適合開發機或想先試用的機台。
# App 裝在使用者可寫的資料夾,所以 App 內建的自動更新照樣可以運作。
#
# 用法:
#   deploy/install-desktop.sh                 從 GitHub Release (latest) 下載本機架構的版本
#   deploy/install-desktop.sh --bundle DIR    改裝本機編好的 bundle (build/linux/<arch>/release/bundle)
#   deploy/install-desktop.sh --uninstall     移除 App 與桌面圖示 (本機資料與設定不動)
#
# 環境變數:
#   SPOONFULL_RELEASE_URL  下載位置 (預設本 repo 的 releases/latest/download)
#   SPOONFULL_HOME         安裝位置 (預設 ~/.local/share/spoonfull)
#   SPOONFULL_KIOSK=1      桌面圖示改成全螢幕 kiosk 模式開啟
set -euo pipefail

RELEASE_URL="${SPOONFULL_RELEASE_URL:-https://github.com/alianlbj23/spoonfull-flutter-app/releases/latest/download}"
HOME_DIR="${SPOONFULL_HOME:-$HOME/.local/share/spoonfull}"
APP_DIR="$HOME_DIR/app"
BIN_NAME="spoonfull_flutter_app"
APPS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
DESKTOP_DIR="$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")"
LAUNCHER="spoonfull.desktop"

say() { printf '[spoonfull] %s\n' "$*" >&2; }
die() { printf '[spoonfull] 錯誤:%s\n' "$*" >&2; exit 1; }

arch() {
  case "$(uname -m)" in
    aarch64 | arm64) echo arm64 ;;
    x86_64 | amd64) echo x64 ;;
    *) die "不支援的 CPU 架構 $(uname -m) (只有 arm64 與 x64)" ;;
  esac
}

uninstall() {
  rm -f "$APPS_DIR/$LAUNCHER" "$DESKTOP_DIR/$LAUNCHER"
  rm -rf "$APP_DIR"
  say "已移除 App 與桌面圖示 (設定與紀錄在 ~/.local/share/com.example.spoonfull_flutter_app,沒有刪)"
}

# 下載 latest Release 的 tarball,並用 version.json 的 SHA-256 驗證。
fetch_release() {
  local tmp="$1" a file
  a="$(arch)"
  file="spoonfull-linux-$a.tar.gz"
  command -v curl >/dev/null || die "需要 curl"
  say "下載 $RELEASE_URL/$file"
  curl -fL --progress-bar --retry 3 -o "$tmp/$file" "$RELEASE_URL/$file" || die "下載失敗"
  if curl -fsSL -o "$tmp/version.json" "$RELEASE_URL/version.json"; then
    local want got
    want="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["assets"]["linux-"+sys.argv[2]]["sha256"])' "$tmp/version.json" "$a" 2>/dev/null || true)"
    got="$(sha256sum "$tmp/$file" | cut -d' ' -f1)"
    if [ -n "$want" ] && [ "$want" != "$got" ]; then
      die "檔案雜湊不符 (version.json $want,下載 $got),請重試"
    fi
    [ -n "$want" ] && say "SHA-256 相符 (build $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["build"])' "$tmp/version.json"))"
  else
    say "沒有 version.json,略過雜湊檢查"
  fi
  tar -xzf "$tmp/$file" -C "$tmp"
  [ -x "$tmp/bundle/$BIN_NAME" ] || die "壓縮檔裡沒有 bundle/$BIN_NAME"
  echo "$tmp/bundle"
}

install_bundle() {
  local src="$1" staging old
  [ -x "$src/$BIN_NAME" ] || die "$src 不是 Flutter Linux bundle (找不到 $BIN_NAME)"
  mkdir -p "$HOME_DIR"
  staging="$HOME_DIR/app.new"
  old="$HOME_DIR/app.old"
  rm -rf "$staging" "$old"
  cp -a "$src/." "$staging/"
  # 先放好新版再換名,中途失敗時舊版仍在。
  if [ -d "$APP_DIR" ]; then mv "$APP_DIR" "$old"; fi
  mv "$staging" "$APP_DIR"
  rm -rf "$old"
  say "App 已裝到 $APP_DIR"
}

write_launcher() {
  local icon="$APP_DIR/data/flutter_assets/assets/icon/app_icon.png" exec_line
  exec_line="$APP_DIR/$BIN_NAME"
  if [ "${SPOONFULL_KIOSK:-}" = "1" ]; then exec_line="env SPOONFULL_KIOSK=1 $exec_line"; fi
  mkdir -p "$APPS_DIR"
  cat > "$APPS_DIR/$LAUNCHER" <<EOF
[Desktop Entry]
Type=Application
Version=1.0
Name=Spoonfull 送餐紀錄
Name[en]=Spoonfull
Comment=RealSense 便當攝食量測 (機台端)
Exec=$exec_line
Path=$APP_DIR
Icon=$icon
Terminal=false
Categories=Utility;
StartupWMClass=com.example.spoonfull_flutter_app
EOF
  chmod 755 "$APPS_DIR/$LAUNCHER"
  mkdir -p "$DESKTOP_DIR"
  install -m 755 "$APPS_DIR/$LAUNCHER" "$DESKTOP_DIR/$LAUNCHER"
  # 讓桌面 (pcmanfm / GNOME) 把它當成可信任的啟動器,雙擊直接開,不跳「要執行嗎」。
  if command -v gio >/dev/null; then
    gio set "$DESKTOP_DIR/$LAUNCHER" metadata::trusted true 2>/dev/null || true
  fi
  say "桌面圖示:$DESKTOP_DIR/$LAUNCHER (應用程式選單也有)"
}

main() {
  local bundle=""
  case "${1:-}" in
    --uninstall) uninstall; return ;;
    --bundle) [ -n "${2:-}" ] || die "--bundle 後面要接 bundle 資料夾"; bundle="$(cd "$2" && pwd)" ;;
    "") ;;
    -h | --help) sed -n '2,17p' "$0"; return ;;
    *) die "不認識的參數 $1 (見 --help)" ;;
  esac
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  if [ -z "$bundle" ]; then bundle="$(fetch_release "$TMP_DIR" | tail -n 1)"; fi
  install_bundle "$bundle"
  write_launcher
  if ! python3 -c 'import numpy, cv2' 2>/dev/null; then
    say "提醒:相機程式需要 numpy 與 OpenCV (sudo apt install python3-numpy python3-opencv)"
  fi
  if ! python3 -c 'import pyrealsense2' 2>/dev/null; then
    say "提醒:沒有 pyrealsense2,接 RealSense 前先跑 deploy/spoonfull.py 選單 6 → 4"
  fi
  say "完成"
}

main "$@"
