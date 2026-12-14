#!/usr/bin/env bash
# 實驗:組裝 arm64 相機套件,不編譯 librealsense。
#   可攜式 Python (python-build-standalone) + PyPI 官方 wheel (pyrealsense2 有 manylinux2014 aarch64)
#   + deploy/realsense_bridge.py、realsense_tool.py + librealsense 的 udev 規則。
# 版本全部固定;Python 本體與 udev 規則比對 SHA-256。
#
# 用法 (在 aarch64 Linux 上):spike/realsense-arm64/assemble.sh OUT_DIR
# 產出:OUT_DIR/spoonfull-realsense/ 與 OUT_DIR/spoonfull-realsense-linux-arm64.tar.gz
set -euo pipefail

OUT="${1:?usage: assemble.sh OUT_DIR}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

PY_URL="https://github.com/astral-sh/python-build-standalone/releases/download/20261211/cpython-3.12.16%2B20261211-aarch64-unknown-linux-gnu-install_only.tar.gz"
PY_SHA256="8a128b065cf47c8bc1a1d2174b590e5a0243f0d9fb70387b006d78129f4934a1"
UDEV_URL="https://raw.githubusercontent.com/realsenseai/librealsense/v2.59.2/config/99-realsense-libusb.rules"
UDEV_SHA256="34c287000862710b60732aea942bda6f51faf7436b5b53f66fbfd021bc8c22dd"
PIP_PKGS=(pyrealsense2==2.59.2.11152 numpy==2.5.5 opencv-python==4.14.0.94)

say() { printf '== %s\n' "$*"; }
die() { printf '錯誤:%s\n' "$*" >&2; exit 1; }

[[ "$(uname -m)" == aarch64 ]] || die "只能在 aarch64 上組裝 (現在是 $(uname -m))"

fetch() {  # fetch URL DEST SHA256
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "$2" "$1"
  echo "$3  $2" | sha256sum -c - || die "$2 的 SHA-256 不符,停止"
}

B="$OUT/spoonfull-realsense"
rm -rf "$B"
mkdir -p "$B/bin" "$B/udev" "$OUT/dl"

say "1/5 下載可攜式 Python"
fetch "$PY_URL" "$OUT/dl/python.tar.gz" "$PY_SHA256"
tar -xzf "$OUT/dl/python.tar.gz" -C "$B"   # 解出 $B/python/
PY="$B/python/bin/python3"
"$PY" --version

say "2/5 安裝 wheel (只收現成的 binary,不從原始碼編)"
"$PY" -m pip install --no-cache-dir --only-binary=:all: --disable-pip-version-check "${PIP_PKGS[@]}"

say "3/5 相機程式"
install -m 644 "$ROOT/deploy/realsense_bridge.py" "$ROOT/deploy/realsense_tool.py" "$B/"
for name in bridge tool; do
  cat > "$B/bin/realsense-$name" <<EOF
#!/bin/sh
# -s -E:不讀 ~/.local 與 PYTHON* 環境變數,避免機器上原有的套件混進來
HERE="\$(cd "\$(dirname "\$0")/.." && pwd)"
exec "\$HERE/python/bin/python3" -s -E "\$HERE/realsense_$name.py" "\$@"
EOF
  chmod 755 "$B/bin/realsense-$name"
done

say "4/5 udev 規則"
fetch "$UDEV_URL" "$B/udev/99-realsense-libusb.rules" "$UDEV_SHA256"
install -m 755 "$ROOT/spike/realsense-arm64/test-on-device.sh" "$B/"

say "5/5 版本紀錄與打包"
{
  echo "commit: ${GITHUB_SHA:-$(git -C "$ROOT" rev-parse HEAD)}"
  echo "python: $("$PY" --version 2>&1)"
  "$PY" -m pip freeze --disable-pip-version-check
} > "$B/VERSIONS.txt"
cat "$B/VERSIONS.txt"
tar -czf "$OUT/spoonfull-realsense-linux-arm64.tar.gz" -C "$OUT" spoonfull-realsense
du -sh "$B" "$OUT/spoonfull-realsense-linux-arm64.tar.gz"
