#!/usr/bin/env bash
# 組裝「相機元件」:可攜式 Python (python-build-standalone) + PyPI 官方 wheel
# (pyrealsense2 / numpy / opencv-python),不編譯 librealsense。版本全部固定,Python 本體比對 SHA-256。
# 不含 bridge 腳本 (跟著 App 更新) 與 udev 規則 (跟著 .deb)。設計 §7.6。
#
# 用法:deploy/camera-runtime/assemble.sh <arm64|x64> OUT_DIR   (要在同架構的 Linux 上跑)
# 產出:
#   OUT_DIR/camera-runtime/                      解開後的內容 (python/、camera-version、VERSIONS.txt)
#   OUT_DIR/spoonfull-camera-linux-<arch>.tar.gz 最外層是 camera-runtime/
#   OUT_DIR/asset-linux-<arch>.json              {"file","sha256","size","installed_size"} (給 camera-runtime.json)
set -euo pipefail

ARCH="${1:?usage: assemble.sh <arm64|x64> OUT_DIR}"
OUT="${2:?usage: assemble.sh <arm64|x64> OUT_DIR}"
HERE="$(cd "$(dirname "$0")" && pwd)"

PY_RELEASE="https://github.com/astral-sh/python-build-standalone/releases/download/20261211"
case "$ARCH" in
  arm64)
    MACHINE=aarch64
    PY_FILE="cpython-3.12.16%2B20261211-aarch64-unknown-linux-gnu-install_only.tar.gz"
    PY_SHA256="8a128b065cf47c8bc1a1d2174b590e5a0243f0d9fb70387b006d78129f4934a1"
    ;;
  x64)
    MACHINE=x86_64
    PY_FILE="cpython-3.12.16%2B20261211-x86_64-unknown-linux-gnu-install_only.tar.gz"
    PY_SHA256="cd959f38722c05b785b263c2514ef9fae32ee0f216de415986e673d6af73dda7"
    ;;
  *) echo "錯誤:ARCH 要是 arm64 或 x64 (收到 $ARCH)" >&2; exit 1 ;;
esac
PIP_PKGS=(pyrealsense2==2.59.2.11152 numpy==2.5.5 opencv-python==4.14.0.94)

say() { printf '== %s\n' "$*"; }
die() { printf '錯誤:%s\n' "$*" >&2; exit 1; }

[[ "$(uname -m)" == "$MACHINE" ]] || die "$ARCH 要在 $MACHINE 上組裝 (現在是 $(uname -m))"
VERSION="$(tr -d '[:space:]' < "$HERE/VERSION")"
[[ "$VERSION" =~ ^[0-9]+$ ]] || die "VERSION 不是整數:$VERSION"

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
B="$OUT/camera-runtime"
NAME="spoonfull-camera-linux-$ARCH.tar.gz"
rm -rf "$B" "$OUT/dl" "$OUT/$NAME"
mkdir -p "$B" "$OUT/dl"

say "1/4 下載可攜式 Python"
curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "$OUT/dl/python.tar.gz" "$PY_RELEASE/$PY_FILE"
echo "$PY_SHA256  $OUT/dl/python.tar.gz" | sha256sum -c - || die "Python 的 SHA-256 不符,停止"
tar -xzf "$OUT/dl/python.tar.gz" -C "$B"   # 解出 $B/python/
PY="$B/python/bin/python3"
"$PY" --version

say "2/4 安裝 wheel (只收現成的 binary,不從原始碼編)"
"$PY" -m pip install --no-cache-dir --only-binary=:all: --disable-pip-version-check "${PIP_PKGS[@]}"

say "3/4 版本紀錄"
echo "$VERSION" > "$B/camera-version"
{
  echo "camera-runtime: $VERSION"
  echo "commit: ${GITHUB_SHA:-$(git -C "$HERE" rev-parse HEAD 2>/dev/null || echo unknown)}"
  echo "python: $("$PY" --version 2>&1)"
  "$PY" -m pip freeze --disable-pip-version-check
} > "$B/VERSIONS.txt"
cat "$B/VERSIONS.txt"

say "4/4 打包"
tar -czf "$OUT/$NAME" -C "$OUT" camera-runtime
rm -rf "$OUT/dl"
SHA="$(sha256sum "$OUT/$NAME" | cut -d' ' -f1)"
SIZE="$(stat -c %s "$OUT/$NAME")"
INSTALLED="$(du -sb "$B" | cut -f1)"
printf '{"file": "%s", "sha256": "%s", "size": %s, "installed_size": %s}\n' \
  "$NAME" "$SHA" "$SIZE" "$INSTALLED" > "$OUT/asset-linux-$ARCH.json"
cat "$OUT/asset-linux-$ARCH.json"
du -sh "$B" "$OUT/$NAME"
