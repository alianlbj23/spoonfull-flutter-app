#!/usr/bin/env bash
# 實驗:在 CI (沒有相機) 檢查組好的相機套件能不能用。
# 用法:spike/realsense-arm64/smoke_test.sh BUNDLE_DIR
set -euo pipefail
B="$(cd "${1:?usage: smoke_test.sh BUNDLE_DIR}" && pwd)"
PY="$B/python/bin/python3"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

echo "== 1/4 載入 pyrealsense2 / numpy / cv2"
"$PY" -s -E - <<'EOF'
import cv2, numpy, pyrealsense2 as rs
m = rs if hasattr(rs, "__version__") else rs.pyrealsense2
print("pyrealsense2", m.__version__, "| numpy", numpy.__version__, "| cv2", cv2.__version__,
      "| aruco", hasattr(cv2, "aruco"))
# 沒有相機時應該回 0 台,而不是當掉:確認 USB 後端能初始化
print("devices:", len(m.context().query_devices()))
EOF

echo "== 2/4 pyrealsense2 的動態連結 (不能有 not found;略過只有除錯資訊的 .so.debug)"
missing=0
while IFS= read -r so; do
  echo "-- ${so#"$B"/}"
  out="$(ldd "$so")"
  echo "$out" | grep -E 'realsense|usb|not found' || true
  if echo "$out" | grep -q 'not found'; then missing=1; fi
done < <(find "$B/python/lib" -path '*pyrealsense2*' \( -name '*.so' -o -name '*.so.[0-9]*' \) -type f)
[[ $missing -eq 0 ]] || { echo "有找不到的動態函式庫" >&2; exit 1; }

echo "== 3/4 bridge --mock --probe"
"$B/bin/realsense-bridge" --mock --probe

echo "== 4/4 bridge --mock --once,檢查輸出格式"
"$B/bin/realsense-bridge" --mock --once "$T/c.png" "$T/d.png" "$T/m.json"
"$PY" -s -E - "$T" <<'EOF'
import json, sys, cv2
t = sys.argv[1]
meta = json.load(open(f"{t}/m.json"))
assert meta["format"] == "spoonfull-rgbd/2", meta["format"]
c = cv2.imread(f"{t}/c.png", cv2.IMREAD_UNCHANGED)
d = cv2.imread(f"{t}/d.png", cv2.IMREAD_UNCHANGED)
assert c.shape[:2] == (720, 1280), c.shape
assert d.shape == (480, 848) and d.dtype.name == "uint16", (d.shape, d.dtype)
print("ok: meta", meta["format"], "| color", c.shape, "| depth", d.shape, d.dtype)
EOF
echo "smoke test 全部通過"
