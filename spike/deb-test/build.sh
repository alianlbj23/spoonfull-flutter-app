#!/usr/bin/env bash
# 組出實驗用 .deb。Architecture: all → 同一個檔案 arm64 / x64 都能裝。
# 用 xz 壓縮:Ubuntu 24.04 的 dpkg-deb 預設 zstd,Pi OS Bookworm / Ubuntu 22.04 (JetPack 6) 的舊 dpkg 不一定讀得懂。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ICON="${1:?usage: build.sh path/to/app_icon.png}"
PKG="$HERE/pkg"
rm -rf "$PKG"
install -d "$PKG/DEBIAN" "$PKG/usr/bin" "$PKG/usr/share/applications" "$PKG/usr/share/pixmaps"

cat > "$PKG/DEBIAN/control" <<'EOF'
Package: spoonfull-deb-test
Version: 0.0.1
Architecture: all
Section: misc
Priority: optional
Maintainer: Spoonfull <noreply@example.invalid>
Description: Spoonfull 安裝方式實驗 (可刪除)
 只用來測試「瀏覽器下載 .deb 後點兩下」在 Jetson / Pi 5 / Ubuntu 上的行為。
 會在選單與桌面放一個圖示,並記錄安裝環境到 /var/log/spoonfull-deb-test.log。
EOF

install -m 755 "$HERE/src/postinst" "$PKG/DEBIAN/postinst"
install -m 755 "$HERE/src/postrm" "$PKG/DEBIAN/postrm"
install -m 755 "$HERE/src/spoonfull-deb-test" "$PKG/usr/bin/spoonfull-deb-test"
install -m 644 "$ICON" "$PKG/usr/share/pixmaps/spoonfull-deb-test.png"

cat > "$PKG/usr/share/applications/spoonfull-deb-test.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Spoonfull 安裝測試
Comment=顯示安裝時記錄的環境資訊
Exec=/usr/bin/spoonfull-deb-test
Icon=/usr/share/pixmaps/spoonfull-deb-test.png
Terminal=false
Categories=Utility;
EOF

mkdir -p "$HERE/out"
fakeroot dpkg-deb -Zxz --build "$PKG" "$HERE/out/spoonfull-deb-test_0.0.1_all.deb"
