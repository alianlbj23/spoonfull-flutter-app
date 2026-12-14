#!/usr/bin/env bash
# 組出實驗用 .deb。Architecture: all → 同一個檔案 arm64 / x64 都能裝。
# control 一律用英文:0.0.1 的中文說明在 KDE 點兩下時被當成 Latin-1 顯示成亂碼。
# 用 xz 壓縮:Ubuntu 24.04 的 dpkg-deb 預設 zstd,Pi OS Bookworm / Ubuntu 22.04 (JetPack 6) 的舊 dpkg 不一定讀得懂。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ICON="${1:?usage: build.sh path/to/app_icon.png}"
PKG="$HERE/pkg"
rm -rf "$PKG"
install -d "$PKG/DEBIAN" "$PKG/usr/bin" "$PKG/usr/share/applications" "$PKG/usr/share/pixmaps"

cat > "$PKG/DEBIAN/control" <<'EOF'
Package: spoonfull-deb-test
Version: 0.0.2
Architecture: all
Section: misc
Priority: optional
Maintainer: Spoonfull <noreply@example.invalid>
Description: Spoonfull install experiment (safe to remove)
 Tests what happens when a browser-downloaded .deb is double-clicked on
 Jetson / Raspberry Pi 5 / Ubuntu. Adds a menu and desktop icon and logs
 the install environment to /var/log/spoonfull-deb-test.log.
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
fakeroot dpkg-deb -Zxz --build "$PKG" "$HERE/out/spoonfull-deb-test_0.0.2_all.deb"
