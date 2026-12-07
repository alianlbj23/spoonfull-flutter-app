#!/usr/bin/env python3
"""模擬 server:收機台的 RealSense 上傳,照《RealSense 便當攝食量測實驗流程》S1、S2 檢查後回應。

用途:真正的 server 還沒做 `depth` / `capture_meta` / `calibrations/` 之前,確認機台送出來的東西
server 收得下來、算得動。只做收件檢查與空秤校正的幾何,不做分割與體積。

  python3 tools/mock_vision_server.py [--port 8765] [--save DIR]

端點 (回應信封同 docs/API.md §3:{"success": true, "data": {...}}):
  POST api/machine/records/       S1 第 2～4 步:去重、檢查新欄位,回 depth_status = ok / missing / invalid
  POST api/machine/calibrations/  S2:calibration 建世界座標;daily_check 和最近一筆合格的校正比
                                  (與 PDF S2-9 不同:座標軸跟著相機影像,標記不必照 0 左前…的順序貼)
  GET  _log                       到目前為止每個請求的檢查結果 (JSON 陣列)

需要 numpy 與 OpenCV (含 aruco 模組)。不驗證 token (只看有沒有帶 Authorization)。
"""
from __future__ import annotations

import argparse
import json
import math
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import cv2
import numpy as np

MIN_DEPTH_FILL = 0.30  # S1-3:深度圖非 0 的像素超過 30%
MARKER_CLEARANCE_M = 0.030  # S2-6:離每個標記中心超過 30 mm
RANSAC_THRESHOLD_M = 0.002  # S2-7
RANSAC_ITERATIONS = 1000
MIN_PLATE_POINTS = 5000
MIN_INLIER_RATIO = 0.90  # S2-11
MAX_RMS_MM = 2.0
MAX_MARKER_SHIFT_MM = 3.0  # S2 daily_check
MAX_PLATE_HEIGHT_MM = 2.0

LOG: list[dict] = []
SEEN: dict[str, dict] = {}  # client_record_id → 第一次的回應 data
CALIBRATIONS: list[dict] = []  # 合格的空秤校正 (最新在後)


# ---------------------------------------------------------------- multipart
def parse_multipart(content_type: str, body: bytes) -> tuple[dict[str, str], dict[str, dict]]:
    """回 (文字欄位, 檔案欄位 {name: {filename, content_type, data}})。"""
    boundary = content_type.split("boundary=", 1)[1].strip().strip('"').encode()
    fields: dict[str, str] = {}
    files: dict[str, dict] = {}
    for part in body.split(b"--" + boundary)[1:]:
        if part.startswith(b"--"):
            break
        head, _, data = part.lstrip(b"\r\n").partition(b"\r\n\r\n")
        data = data[:-2] if data.endswith(b"\r\n") else data
        headers = {}
        for line in head.decode("utf-8", "replace").split("\r\n"):
            k, _, v = line.partition(":")
            headers[k.strip().lower()] = v.strip()
        disp = headers.get("content-disposition", "")
        params = dict(p.strip().split("=", 1) for p in disp.split(";")[1:] if "=" in p)
        name = params.get("name", "").strip('"')
        if "filename" in params:
            files[name] = {"filename": params["filename"].strip('"'),
                           "content_type": headers.get("content-type", ""), "data": data}
        else:
            fields[name] = data.decode("utf-8", "replace")
    return fields, files


# ---------------------------------------------------------------- S1 第 3 步
def _intrinsics_ok(v) -> bool:
    return isinstance(v, dict) and all(isinstance(v.get(k), (int, float)) for k in ("fx", "fy", "ppx", "ppy"))


def check_depth(fields: dict, files: dict) -> dict:
    """回 {"depth_status": ok / missing / invalid, "problems": [...], "meta", "color", "depth", ...}。"""
    out: dict = {"depth_status": "ok", "problems": []}
    if "depth" not in files and "capture_meta" not in fields:
        return {"depth_status": "missing", "problems": []}
    problems = out["problems"]

    meta = None
    try:
        meta = json.loads(fields.get("capture_meta", ""))
        assert isinstance(meta, dict)
    except Exception:  # noqa: BLE001
        problems.append("capture_meta 不是 JSON 物件 (要是文字欄位,不是檔案)")
        meta = None
    if "capture_meta" in files:
        problems.append("capture_meta 被當成檔案欄位送出")

    color = depth = None
    if "image" in files:
        color = cv2.imdecode(np.frombuffer(files["image"]["data"], np.uint8), cv2.IMREAD_COLOR)
    if "depth" in files:
        depth = cv2.imdecode(np.frombuffer(files["depth"]["data"], np.uint8), cv2.IMREAD_UNCHANGED)
        if not files["depth"]["data"].startswith(b"\x89PNG"):
            problems.append("depth 不是 PNG")
    else:
        problems.append("沒有 depth 檔")

    if meta is not None:
        d, c = meta.get("depth") or {}, meta.get("color") or {}
        d2c = meta.get("depth_to_color") or {}
        if not _intrinsics_ok(d.get("intrinsics")):
            problems.append("缺 depth.intrinsics")
        if not (isinstance(d.get("depth_scale_m"), (int, float)) and d["depth_scale_m"] > 0):
            problems.append("缺 depth.depth_scale_m")
        if not _intrinsics_ok(c.get("intrinsics")):
            problems.append("缺 color.intrinsics")
        if not (isinstance(d2c.get("rotation"), list) and len(d2c["rotation"]) == 9
                and isinstance(d2c.get("translation_m"), list) and len(d2c["translation_m"]) == 3):
            problems.append("缺 depth_to_color (rotation 9 個數、translation_m 3 個數)")
        if not (meta.get("camera") or {}).get("serial"):
            problems.append("缺 camera.serial")
        if depth is not None:
            if depth.dtype != np.uint16 or depth.ndim != 2:
                problems.append(f"depth 不是 16-bit 單通道 (dtype={depth.dtype}, shape={depth.shape})")
            elif (depth.shape[1], depth.shape[0]) != (d.get("width"), d.get("height")):
                problems.append(f"depth 尺寸 {depth.shape[1]}x{depth.shape[0]} ≠ capture_meta "
                                f"{d.get('width')}x{d.get('height')}")
        if color is None:
            problems.append("image 解不開")
        elif (color.shape[1], color.shape[0]) != (c.get("width"), c.get("height")):
            problems.append(f"image 尺寸 {color.shape[1]}x{color.shape[0]} ≠ capture_meta "
                            f"{c.get('width')}x{c.get('height')}")
    if depth is not None and depth.ndim == 2:
        fill = float((depth > 0).mean())
        out["depth_fill"] = round(fill, 4)
        if fill <= MIN_DEPTH_FILL:
            problems.append(f"深度圖非 0 像素只有 {fill * 100:.0f}% (要 > {MIN_DEPTH_FILL * 100:.0f}%)")
    if problems:
        out["depth_status"] = "invalid"
    out.update(meta=meta, color=color, depth=depth)
    return out


# ---------------------------------------------------------------- S2 / S3 幾何
def color_points(depth, meta) -> tuple[np.ndarray, np.ndarray]:
    """S3 第 3 步:深度圖 → 色彩相機座標的點 (N,3,公尺) 與各點的色彩像素 (N,2)。"""
    d, c, d2c = meta["depth"], meta["color"]["intrinsics"], meta["depth_to_color"]
    di = d["intrinsics"]
    v, u = np.nonzero(depth)
    z = depth[v, u].astype(np.float64) * d["depth_scale_m"]
    keep = (z > 0.15) & (z < 1.0)
    u, v, z = u[keep], v[keep], z[keep]
    pd = np.stack([(u - di["ppx"]) / di["fx"] * z, (v - di["ppy"]) / di["fy"] * z, z], axis=1)
    rot = np.array(d2c["rotation"], dtype=np.float64).reshape(3, 3).T  # librealsense 是 column-major
    pc = pd @ rot.T + np.array(d2c["translation_m"], dtype=np.float64)
    uv = np.stack([c["fx"] * pc[:, 0] / pc[:, 2] + c["ppx"], c["fy"] * pc[:, 1] / pc[:, 2] + c["ppy"]], axis=1)
    return pc, uv


def detect_markers(color) -> dict[int, np.ndarray]:
    """回 {id: 4 個角點 (4,2)},只留 ID 0～3。"""
    gray = cv2.cvtColor(color, cv2.COLOR_BGR2GRAY)
    params = cv2.aruco.DetectorParameters()
    params.cornerRefinementMethod = cv2.aruco.CORNER_REFINE_SUBPIX
    detector = cv2.aruco.ArucoDetector(cv2.aruco.getPredefinedDictionary(cv2.aruco.DICT_4X4_50), params)
    corners, ids, _ = detector.detectMarkers(gray)
    found = {}
    for quad, i in zip(corners, ids.flatten() if ids is not None else []):
        if 0 <= int(i) <= 3:
            found[int(i)] = quad[0].astype(np.float64)
    return found


def marker_quad(centers: dict[int, np.ndarray]) -> np.ndarray:
    """4 個標記中心連成的四邊形 (繞著重心排序,不依賴編號順序)。"""
    pts = np.array(list(centers.values()), dtype=np.float64)
    mid = pts.mean(axis=0)
    order = np.argsort(np.arctan2(pts[:, 1] - mid[1], pts[:, 0] - mid[0]))
    return pts[order].astype(np.float32)


def fit_plane(points: np.ndarray, rng) -> tuple[np.ndarray, float, np.ndarray]:
    """RANSAC + 內點最小平方。回 (法向量 n, d, 內點遮罩);平面是 n·p + d = 0,n 朝相機 (z 分量為負)。"""
    best = None
    for _ in range(RANSAC_ITERATIONS):
        a, b, c = points[rng.choice(len(points), 3, replace=False)]
        n = np.cross(b - a, c - a)
        norm = np.linalg.norm(n)
        if norm < 1e-12:
            continue
        n = n / norm
        inliers = np.abs((points - a) @ n) < RANSAC_THRESHOLD_M
        if best is None or inliers.sum() > best.sum():
            best = inliers
    centroid = points[best].mean(axis=0)
    n = np.linalg.svd(points[best] - centroid, full_matrices=False)[2][-1]
    if n[2] > 0:
        n = -n
    return n, float(-n @ centroid), best


def ray_plane(pixel, intr, n, d) -> np.ndarray:
    ray = np.array([(pixel[0] - intr["ppx"]) / intr["fx"], (pixel[1] - intr["ppy"]) / intr["fy"], 1.0])
    return ray * (-d / (n @ ray))


def world_calibration(color, depth, meta) -> dict:
    """S2 kind=calibration。回 {"status", "reason", "stats", 以及合格時的 "T"、"markers_world_mm"}。"""
    intr = meta["color"]["intrinsics"]
    markers = detect_markers(color)
    stats: dict = {"markers_found": sorted(markers)}
    if len(markers) < 4:
        return {"status": "failed", "reason": "markers_missing", "stats": stats}
    centers = {i: q.mean(axis=0) for i, q in markers.items()}
    pc, uv = color_points(depth, meta)
    quad = marker_quad(centers)
    inside = np.array([cv2.pointPolygonTest(quad, (float(x), float(y)), False) >= 0 for x, y in uv])
    clearance_px = MARKER_CLEARANCE_M * intr["fx"] / float(np.median(pc[:, 2]))
    for c in centers.values():
        inside &= np.linalg.norm(uv - c, axis=1) > clearance_px
    plate = pc[inside]
    stats["plate_points"] = int(len(plate))
    if len(plate) < MIN_PLATE_POINTS:
        return {"status": "failed", "reason": "too_few_points", "stats": stats}
    n, d, inliers = fit_plane(plate, np.random.default_rng(0))
    residual = plate[inliers] @ n + d
    p = {i: ray_plane(centers[i], intr, n, d) for i in range(4)}
    origin = np.mean([p[i] for i in range(4)], axis=0)
    # 座標軸不看標記的編號順序 (PDF S2-9 是用 ID 0→1 當 X,貼的順序不同就 marker_order_wrong):
    # X = 影像的右方投影到秤盤平面,Y = Z × X (影像的上方),所以 4 個標記怎麼擺都可以。
    # 編號只用來認「哪一個是哪一個」(每日檢查逐個比位移)。相機一動本來就要重做校正,軸跟著相機不影響。
    x = np.array([1.0, 0.0, 0.0])
    x = x - (x @ n) * n
    x /= np.linalg.norm(x)
    y = np.cross(n, x)
    rot = np.stack([x, y, n]) * 1000.0
    world = {i: (rot @ (p[i] - origin)).round(2).tolist() for i in range(4)}
    side_mm = [float(np.mean([np.linalg.norm(ray_plane(q[k], intr, n, d) - ray_plane(q[(k + 1) % 4], intr, n, d))
                              for k in range(4)])) * 1000 for q in markers.values()]
    stats.update({
        "inlier_ratio": round(float(inliers.mean()), 4),
        "rms_mm": round(float(np.sqrt(np.mean(residual ** 2))) * 1000, 3),
        "tilt_deg": round(math.degrees(math.acos(min(1.0, abs(float(n[2]))))), 2),
        "camera_height_mm": round(abs(d) * 1000, 1),
        "markers_world_mm": world,
        "marker_side_mm": [round(s, 2) for s in side_mm],  # 列印的標記應為 30 mm:內參與平面都對才會接近
    })
    corner = {i: ("左" if world[i][0] < 0 else "右") + ("前" if world[i][1] < 0 else "後") for i in range(4)}
    stats["marker_layout"] = corner  # 以影像下方為「前」;只是紀錄,不拿來判合格
    if len(set(corner.values())) < 4:  # 兩個標記擠在同一個角 → 圍不出秤盤
        return {"status": "failed", "reason": "markers_missing", "stats": stats}
    if stats["inlier_ratio"] < MIN_INLIER_RATIO or stats["rms_mm"] > MAX_RMS_MM:
        return {"status": "failed", "reason": "plane_quality", "stats": stats}
    return {"status": "ok", "reason": None, "stats": stats,
            "T": {"rot": rot.tolist(), "origin": origin.tolist(), "n": n.tolist(), "d": d},
            "markers_world_mm": world}


def daily_check(color, depth, meta) -> dict:
    """S2 kind=daily_check (簡化:標記位移 + 秤盤區域高度,不做「高於 4 mm 的東西」那一項)。"""
    serial = (meta.get("camera") or {}).get("serial")
    cal = next((c for c in reversed(CALIBRATIONS) if c["serial"] == serial), None)
    if cal is None:
        return {"status": "failed", "reason": "no_calibration", "stats": {}}
    intr = meta["color"]["intrinsics"]
    rot, origin = np.array(cal["T"]["rot"]), np.array(cal["T"]["origin"])
    n, d = np.array(cal["T"]["n"]), cal["T"]["d"]
    markers = detect_markers(color)
    stats: dict = {"markers_found": sorted(markers), "against": cal["calibration_id"]}
    if len(markers) < 4:
        return {"status": "failed", "reason": "markers_missing", "stats": stats}
    centers = {i: q.mean(axis=0) for i, q in markers.items()}
    shifts = {}
    for i, c in centers.items():
        xy = (rot @ (ray_plane(c, intr, n, d) - origin))[:2]
        shifts[i] = round(float(np.linalg.norm(xy - np.array(cal["markers_world_mm"][i][:2]))), 2)
    stats["marker_shift_mm"] = shifts
    pc, uv = color_points(depth, meta)
    quad = marker_quad(centers)
    inside = np.array([cv2.pointPolygonTest(quad, (float(x), float(y)), False) >= 0 for x, y in uv])
    clearance_px = MARKER_CLEARANCE_M * intr["fx"] / float(np.median(pc[:, 2]))
    for c in centers.values():
        inside &= np.linalg.norm(uv - c, axis=1) > clearance_px
    height = (pc[inside] - origin) @ n * 1000.0
    stats["plate_points"] = int(inside.sum())
    stats["height_median_mm"] = round(float(np.median(height)), 2)
    stats["height_abs_p95_mm"] = round(float(np.percentile(np.abs(height), 95)), 2)
    if max(shifts.values()) > MAX_MARKER_SHIFT_MM:
        return {"status": "failed", "reason": "marker_shift", "stats": stats}
    if abs(stats["height_median_mm"]) > MAX_PLATE_HEIGHT_MM:
        return {"status": "failed", "reason": "plate_height", "stats": stats}
    if stats["height_abs_p95_mm"] > MAX_PLATE_HEIGHT_MM:
        return {"status": "failed", "reason": "plate_not_empty", "stats": stats}
    return {"status": "ok", "reason": None, "stats": stats}


# ---------------------------------------------------------------- HTTP
RECORD_FIELDS = ("bed_id", "patient_id", "meal_id", "meal_time_slot", "before_after", "capture_time",
                 "device_id", "client_record_id")


def handle_record(fields: dict, files: dict, entry: dict) -> tuple[int, dict]:
    missing = [k for k in RECORD_FIELDS if not fields.get(k)]
    if "image" not in files:
        missing.append("image")
    if missing:
        return 400, {"success": False, "error": {"code": "VALIDATION_ERROR", "message": f"缺欄位:{missing}"}}
    cid = fields["client_record_id"]
    if cid in SEEN:
        entry["duplicate"] = True
        return 200, {"success": True, "data": {**SEEN[cid], "duplicate": True}}
    check = check_depth(fields, files)
    edge = {}
    try:
        edge = json.loads(fields.get("edge_result", "{}"))
    except ValueError:
        entry["edge_result_invalid"] = True
    entry.update({
        "depth_status": check["depth_status"], "problems": check["problems"],
        "depth_fill": check.get("depth_fill"), "weight_g": fields.get("weight_g"),
        "weight_source": edge.get("weight_source"), "edge_result": edge,
        "image": {"bytes": len(files["image"]["data"]), "content_type": files["image"]["content_type"]},
        "depth": ({"bytes": len(files["depth"]["data"]), "content_type": files["depth"]["content_type"]}
                  if "depth" in files else None),
        "capture_meta_keys": sorted(check["meta"]) if check.get("meta") else None,
    })
    data = {"record_id": str(len(SEEN) + 1), "ai_status": "pending", "depth_status": check["depth_status"]}
    SEEN[cid] = data
    return 200, {"success": True, "data": data}


def handle_calibration(fields: dict, files: dict, entry: dict) -> tuple[int, dict]:
    kind = fields.get("kind")
    missing = [k for k in ("device_id", "capture_time", "client_record_id") if not fields.get(k)]
    if kind not in ("calibration", "daily_check") or missing:
        return 400, {"success": False, "error": {"code": "VALIDATION_ERROR",
                                                 "message": f"kind={kind!r} 缺欄位:{missing}"}}
    cid = fields["client_record_id"]
    if cid in SEEN:
        entry["duplicate"] = True
        return 200, {"success": True, "data": SEEN[cid]}
    check = check_depth(fields, files)
    entry.update({"kind": kind, "depth_status": check["depth_status"], "problems": check["problems"]})
    calibration_id = "CAL-" + uuid.uuid4().hex[:8]
    if check["depth_status"] != "ok":
        result = {"status": "failed", "reason": "invalid_upload", "stats": {"problems": check["problems"]}}
    elif kind == "calibration":
        result = world_calibration(check["color"], check["depth"], check["meta"])
        if result["status"] == "ok":
            CALIBRATIONS.append({"calibration_id": calibration_id, "serial": check["meta"]["camera"]["serial"],
                                 "T": result["T"], "markers_world_mm": result["markers_world_mm"]})
    else:
        result = daily_check(check["color"], check["depth"], check["meta"])
    data = {"calibration_id": calibration_id, "status": result["status"], "reason": result["reason"],
            "stats": result["stats"]}
    entry.update({"status": data["status"], "reason": data["reason"], "stats": data["stats"]})
    SEEN[cid] = data
    return 200, {"success": True, "data": data}


class Handler(BaseHTTPRequestHandler):
    save_dir: Path | None = None

    def log_message(self, *args) -> None:  # 安靜;結果看 _log
        pass

    def _send(self, status: int, body) -> None:
        raw = json.dumps(body, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self) -> None:
        if self.path.strip("/") == "_log":
            self._send(200, LOG)
        else:
            self._send(404, {"success": False, "error": {"code": "NOT_FOUND", "message": self.path}})

    def do_POST(self) -> None:
        path = self.path.split("?")[0].strip("/")
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        entry: dict = {"path": path, "at": time.strftime("%H:%M:%S"), "bytes": len(body),
                       "authorized": self.headers.get("Authorization", "").startswith("Bearer ")}
        LOG.append(entry)
        if path not in ("api/machine/records", "api/machine/calibrations"):
            return self._send(404, {"success": False, "error": {"code": "NOT_FOUND", "message": path}})
        try:
            fields, files = parse_multipart(self.headers.get("Content-Type", ""), body)
            entry["fields"] = sorted(fields)
            entry["files"] = sorted(files)
            if self.save_dir is not None:
                folder = self.save_dir / f"{len(LOG):03d}_{path.rsplit('/', 1)[-1]}"
                folder.mkdir(parents=True, exist_ok=True)
                for name, f in files.items():
                    (folder / f"{name}_{Path(f['filename']).name}").write_bytes(f["data"])
                (folder / "fields.json").write_text(json.dumps(fields, ensure_ascii=False, indent=1), "utf-8")
            handler = handle_record if path.endswith("records") else handle_calibration
            status, payload = handler(fields, files, entry)
        except Exception as e:  # noqa: BLE001 - 模擬 server 不能因為一筆壞資料就掛掉
            entry["error"] = f"{type(e).__name__}: {e}"
            status, payload = 500, {"success": False, "error": {"code": "SERVER_ERROR", "message": str(e)}}
        entry["http"] = status
        self._send(status, payload)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--save", metavar="DIR", help="把收到的檔案與欄位存到這個資料夾")
    args = ap.parse_args()
    Handler.save_dir = Path(args.save) if args.save else None
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    print(f"mock vision server: http://{args.host}:{args.port}/  (GET /_log 看結果)", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
