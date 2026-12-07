#!/usr/bin/env python3
"""不經 App,直接用 test_images/ 的照片加假資料打 server 的機台 API (ARCHITECTURE.md §6)。

用途:確認 配對 (取碼 → 網頁核准 → 輪詢) → 同步 → 上傳 → 去重 整條路都通。
送出的欄位與 App 完全相同 (client_record_id、weight_g、edge_result、capture_time…)。

  python tools/send_test_records.py

不帶參數時全部用互動選單,不用記參數。配對流程與 App 相同 (Device Authorization Flow):
  1. POST api/machine/pair/start/  → 畫面印出配對碼
  2. 請 Super Admin 到管理後台「機台管理」輸入配對碼核准
  3. 每 interval 秒 POST api/machine/pair/poll/,直到 approved 拿到 token
device_code 與 token 不會完整印出 (最多前 8 碼)。只用標準函式庫,不需要 pip install。

RealSense 格式 (docs/REALSENSE_CLIENT_SPEC.md §2;PDF「資料上傳規格」U1、U2、U4):
  先用 bridge 產生一組檔案 (沒有相機加 --mock):
    python3 deploy/realsense_bridge.py --mock --once color.png depth.png meta.json --frames 15
  用餐紀錄多帶 depth (檔案) 與 capture_meta (JSON 文字):
    python tools/send_test_records.py --image color.png --depth depth.png --meta meta.json
  空秤校正 / 每日檢查 (POST api/machine/calibrations/,校正用 --frames 30 拍):
    python tools/send_test_records.py --calibration calibration --image color.png --depth depth.png --meta meta.json
    python tools/send_test_records.py --calibration daily_check --image color.png --depth depth.png --meta meta.json
  --meta 可以是 bridge 寫的 meta (spoonfull-rgbd/2,會照 App 的 CaptureMeta.fromBridge 轉成 capture_meta
  schema 1.0),也可以是已經轉好的 capture_meta。
  --dry-run 不連線:只印出會送的 multipart 欄位名稱、大小與 capture_meta,檢查格式用。
  其餘參數見 --help;有給的參數就不再問,--no-input 讓沒給的一律用預設值。
"""
from __future__ import annotations

import argparse
import json
import mimetypes
import os
import struct
import sys
import time
import uuid
from pathlib import Path
from urllib import error, request

PAIR_START, PAIR_POLL, ME, ROOMS, BEDS, MEALS, RECORDS, CALIBRATIONS = (
    "api/machine/pair/start/", "api/machine/pair/poll/", "api/machine/me/",
    "api/machine/rooms/", "api/machine/beds/", "api/machine/meals/", "api/machine/records/",
    "api/machine/calibrations/",
)
DEFAULT_SERVER = "https://foodintakesystem.com"
SLOW_DOWN_STEP = 5
WEIGHT_SOURCES = ("scale", "manual", "dummy", "none")
CALIBRATION_KINDS = ("calibration", "daily_check")
CAPTURE_META_SCHEMA = "1.0"
APP_VERSION = "send_test_records.py"

# --no-input:沒給的參數一律用預設值,不停下來問。
NO_INPUT = False


def short(secret: str) -> str:
    """只給前 8 碼,避免 device_code / token 進 log 或截圖。"""
    return secret[:8] + "…" if len(secret) > 8 else "…"


def file_parts(image: Path, depth: Path | None = None) -> list[tuple[str, Path, str]]:
    """multipart 的檔案欄位:(欄位名, 檔案, Content-Type)。depth 一律 image/png (與 App 相同)。"""
    parts = [("image", image, mimetypes.guess_type(image.name)[0] or "image/jpeg")]
    if depth is not None:
        parts.append(("depth", depth, "image/png"))
    return parts


def build_multipart(fields: dict, files: list[tuple[str, Path, str]]) -> tuple[bytes, str]:
    """回 (body, Content-Type)。文字欄位在前、檔案在後,與 App 相同。"""
    boundary = "----spoonfull" + uuid.uuid4().hex
    parts = []
    for k, v in fields.items():
        parts.append(f"--{boundary}\r\nContent-Disposition: form-data; name=\"{k}\"\r\n\r\n{v}\r\n".encode())
    for name, path, mime in files:
        parts.append(
            f"--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"; filename=\"{path.name}\"\r\n"
            f"Content-Type: {mime}\r\n\r\n".encode() + path.read_bytes() + b"\r\n")
    parts.append(f"--{boundary}--\r\n".encode())
    return b"".join(parts), f"multipart/form-data; boundary={boundary}"


def describe_multipart(path: str, fields: dict, files: list[tuple[str, Path, str]]) -> None:
    """--dry-run:印出會送的欄位名稱與大小,不連線。"""
    body, _ = build_multipart(fields, files)
    print(f"   [dry-run] POST {path}  multipart/form-data,共 {len(body)} bytes")
    for k, v in fields.items():
        text = str(v)
        shown = text if len(text) <= 60 else text[:57] + "…"
        print(f"     文字  {k:<17} {len(text.encode()):>8} bytes  {shown}")
    for name, fpath, mime in files:
        extra = ""
        info = png_info(fpath)
        if info:
            extra = f"  {info[0]}x{info[1]} {info[2]}-bit {'灰階' if info[3] == 0 else 'color_type=' + str(info[3])}"
        print(f"     檔案  {name:<17} {fpath.stat().st_size:>8} bytes  {mime}  {fpath.name}{extra}")


def call(base: str, path: str, *, token: str | None = None, json_body=None,
         query: dict | None = None,
         multipart: tuple[dict, list[tuple[str, Path, str]]] | None = None, quiet=False):
    """回 (ok, status, data_or_error, headers)。失敗時 data_or_error 是 error 信封 (dict)。"""
    url = base + path
    if query:
        url += "?" + "&".join(f"{k}={v}" for k, v in query.items() if v not in (None, ""))
    headers = {}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = None
    if json_body is not None:
        data = json.dumps(json_body).encode()
        headers["Content-Type"] = "application/json"
    elif multipart is not None:
        data, headers["Content-Type"] = build_multipart(*multipart)
    req = request.Request(url, data=data, headers=headers, method="POST" if data else "GET")
    resp_headers: dict = {}
    try:
        with request.urlopen(req, timeout=60) as resp:
            status, body, resp_headers = resp.status, resp.read(), dict(resp.headers)
    except error.HTTPError as e:
        status, body, resp_headers = e.code, e.read(), dict(e.headers)
    except (error.URLError, OSError) as e:
        print(f"  ✗ 連不上 {url}:{e}")
        return False, 0, {"code": "NETWORK", "message": str(e)}, {}
    try:
        parsed = json.loads(body.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        parsed = {"raw": body[:300].decode("utf-8", "replace")}
    ok = 200 <= status < 300 and parsed.get("success") is True
    if ok:
        return True, status, parsed.get("data", {}), resp_headers
    err = parsed.get("error") if isinstance(parsed.get("error"), dict) else {"code": "?", "message": json.dumps(parsed, ensure_ascii=False)[:300]}
    if not quiet:
        print(f"  ✗ {status} {path} → {err.get('code')}:{err.get('message')}")
    return False, status, err, resp_headers


def png_info(path: Path) -> tuple[int, int, int, int] | None:
    """PNG 的 (寬, 高, bit depth, color type);不是 PNG 回 None。"""
    try:
        with path.open("rb") as f:
            head = f.read(26)
    except OSError:
        return None
    if len(head) < 26 or head[:8] != b"\x89PNG\r\n\x1a\n" or head[12:16] != b"IHDR":
        return None
    return struct.unpack(">IIBB", head[16:26])


def _map(v) -> dict:
    return v if isinstance(v, dict) else {}


def to_capture_meta(bridge: dict, *, app_version: str = APP_VERSION, scale: dict | None = None) -> dict:
    """bridge meta (spoonfull-rgbd/2) → 上傳用的 capture_meta (PDF U4,schema 1.0)。

    鍵的挑選與 App 的 CaptureMeta.fromBridge (lib/services/hardware/capture_meta.dart) 相同:
    相機參數只搬不算;已經是 capture_meta (有 schema_version) 時只換掉 scale。
    """
    if "schema_version" in bridge:
        return {**bridge, "scale": scale}
    camera, depth = _map(bridge.get("camera")), _map(bridge.get("depth"))
    color, d2c = _map(bridge.get("color")), _map(bridge.get("depth_to_color"))
    return {
        "schema_version": CAPTURE_META_SCHEMA,
        "software": {
            "app": app_version,
            "realsense_bridge": bridge.get("bridge_version"),
            "librealsense": bridge.get("librealsense"),
        },
        "camera": {k: camera.get(k) for k in
                   ("model", "serial", "firmware", "preset", "disparity_shift", "health_check")},
        "depth": {k: depth.get(k) for k in
                  ("width", "height", "depth_scale_m", "frames_merged", "intrinsics")},
        "color": {k: color.get(k) for k in ("width", "height", "intrinsics", "opencv_intrinsics")},
        "depth_to_color": {k: d2c.get(k) for k in ("rotation", "translation_m")},
        "scale": scale,
    }


def _num(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def capture_meta_problem(meta: dict) -> str | None:
    """server 判定「有深度」需要的欄位都在才回 None,否則回缺的那一項 (同 CaptureMeta.problem)。"""
    depth, color = _map(meta.get("depth")), _map(meta.get("color"))
    d2c, serial = _map(meta.get("depth_to_color")), _map(meta.get("camera")).get("serial")

    def intrinsics(v) -> bool:
        return all(_num(_map(v).get(k)) for k in ("fx", "fy", "ppx", "ppy"))

    def numbers(v, n) -> bool:
        return isinstance(v, list) and len(v) == n and all(_num(e) for e in v)

    if not intrinsics(depth.get("intrinsics")):
        return "depth.intrinsics"
    if not _num(depth.get("depth_scale_m")) or depth["depth_scale_m"] <= 0:
        return "depth.depth_scale_m"
    if not intrinsics(color.get("intrinsics")):
        return "color.intrinsics"
    if not numbers(d2c.get("rotation"), 9):
        return "depth_to_color.rotation"
    if not numbers(d2c.get("translation_m"), 3):
        return "depth_to_color.translation_m"
    if not isinstance(serial, str) or not serial:
        return "camera.serial"
    for name, block in (("depth", depth), ("color", color)):
        for k in ("width", "height"):
            v = block.get(k)
            if not isinstance(v, int) or isinstance(v, bool) or v <= 0:
                return f"{name}.{k}"
    return None


def load_capture(image: Path, depth: Path, meta_path: Path, *, app_version: str,
                 scale: dict | None) -> tuple[dict | None, str | None]:
    """讀一組 RGB-D,回 (capture_meta, None);不能用時回 (None, 原因)。

    檢查與 App 相同:meta 欄位齊全、depth 是 16-bit 灰階 PNG 且尺寸 = meta.depth、
    image 是 PNG 且尺寸 = meta.color (尺寸一變內參就對不上)。
    """
    for path in (image, depth, meta_path):
        if not path.is_file():
            return None, f"找不到 {path}"
    try:
        raw = json.loads(meta_path.read_text(encoding="utf-8"))
    except (ValueError, UnicodeDecodeError) as e:
        return None, f"{meta_path} 不是 JSON:{e}"
    if not isinstance(raw, dict):
        return None, f"{meta_path} 不是 JSON 物件"
    meta = to_capture_meta(raw, app_version=app_version, scale=scale)
    problem = capture_meta_problem(meta)
    if problem:
        return None, f"capture_meta 缺 {problem}"
    d = png_info(depth)
    if d is None or d[2] != 16 or d[3] != 0:
        return None, f"{depth} 不是 16-bit 單通道 PNG"
    if (d[0], d[1]) != (meta["depth"]["width"], meta["depth"]["height"]):
        return None, f"depth {d[0]}x{d[1]} 與 meta 的 {meta['depth']['width']}x{meta['depth']['height']} 不符"
    c = png_info(image)
    if c is None:
        return None, f"{image} 不是 PNG (RealSense 的彩色影像要原檔 PNG)"
    if (c[0], c[1]) != (meta["color"]["width"], meta["color"]["height"]):
        return None, f"image {c[0]}x{c[1]} 與 meta 的 {meta['color']['width']}x{meta['color']['height']} 不符"
    return meta, None


def ask(prompt: str, default: str | None = None) -> str:
    hint = f" [{default}]" if default else ""
    if NO_INPUT:
        if default is None:
            raise SystemExit(f"--no-input:缺少「{prompt}」,請用參數指定")
        return default
    while True:
        value = input(f"{prompt}{hint}:").strip()
        if value:
            return value
        if default is not None:
            return default


def menu(title: str, options: list[str]) -> int:
    """印出編號選單,回傳 0-based 索引。"""
    if NO_INPUT:
        return 0
    print(f"\n{title}")
    for i, opt in enumerate(options, 1):
        print(f"  {i}. {opt}")
    while True:
        raw = input("請選擇:").strip()
        if raw.isdigit() and 1 <= int(raw) <= len(options):
            return int(raw) - 1
        print(f"  請輸入 1–{len(options)}")


def pair(base: str) -> str | None:
    """走完 Device Authorization Flow,回傳 device_token;失敗或被拒回 None。"""
    hardware_id = f"test-sender-{uuid.uuid4()}"
    print(f"\n1. 取得配對碼 (hardware_id={hardware_id})")
    while True:
        ok, status, data, headers = call(base, PAIR_START, json_body={"hardware_id": hardware_id, "app_version": "send_test_records.py"})
        if ok:
            break
        if data.get("code") == "THROTTLED":
            wait = int(headers.get("Retry-After") or 5)
            print(f"   被限流,{wait} 秒後再試")
            time.sleep(wait)
            continue
        return None
    device_code, pairing_code = data["device_code"], data["pairing_code"]
    interval, expires_in = int(data.get("interval") or 5), int(data.get("expires_in") or 600)
    print(f"   device_code={short(device_code)} 有效 {expires_in} 秒")
    print("\n" + "=" * 46)
    print(f"   請 Super Admin 到管理後台「機台管理」輸入:  {pairing_code}")
    print("=" * 46)
    print(f"\n2. 每 {interval} 秒輪詢,等管理員核准 (Ctrl+C 取消)")
    deadline = time.time() + expires_in
    while True:
        time.sleep(interval)
        ok, status, data, headers = call(base, PAIR_POLL, json_body={"device_code": device_code}, quiet=True)
        if ok:
            if data.get("status") == "approved":
                token = data["device_token"]
                print(f"   ✓ 已核准:device_id={data.get('device_id')} device_name={data.get('device_name')} token={short(token)}")
                return token
            left = max(0, int(deadline - time.time()))
            print(f"   … pending (配對碼剩 {left // 60:02d}:{left % 60:02d})")
            continue
        code = data.get("code")
        if code == "EXPIRED":
            print("   配對碼過期,重新取得")
            return pair(base)
        if code == "DENIED":
            print("   ✗ 管理員拒絕了這次配對")
            return None
        if code == "SLOW_DOWN":
            interval += SLOW_DOWN_STEP
            print(f"   server 要求放慢,改為每 {interval} 秒")
            continue
        if status == 0 or status >= 500:
            print(f"   暫時失敗 ({code}),{interval} 秒後再試")
            continue
        print(f"   ✗ {status} {code}:{data.get('message')}")
        return None


def edge_result(weight_source: str, depth_attached: bool, note_tags: list[str], note: str | None) -> str:
    """與 App 相同:weight_source 一定帶;備註 (PDF 6-4.7) 有填才帶。"""
    edge: dict = {
        "quality_check": {"issues": [], "tray_detected": True, "source": "send_test_records.py"},
        "weight_source": weight_source,
        "depth_attached": depth_attached,
    }
    if note_tags:
        edge["note_tags"] = note_tags
    if note:
        edge["note"] = note
    return json.dumps(edge, ensure_ascii=False)


def scale_block(weight_source: str) -> dict | None:
    """capture_meta.scale:秤的真實讀數才有 (這裡填固定的測試值);manual / dummy / none 為 null。"""
    return {"stable": True, "samples": 5, "std_g": 0.0} if weight_source == "scale" else None


def sync_and_upload(base: str, token: str | None, place: str, images: list[Path], weight: float,
                    bed_filter: str | None, *, weight_source: str = "scale",
                    depth: Path | None = None, meta_path: Path | None = None,
                    device_id: str | None = None, app_version: str = APP_VERSION,
                    note_tags: list[str] | None = None, note: str | None = None,
                    phase: str | None = None, repeat_last: bool | None = None,
                    dry_run: bool = False) -> int:
    device_id = device_id or str(uuid.uuid4())
    if dry_run:
        print("\n3. [dry-run] 不連線,床位 / 菜 / 時段用假值")
        bed = {"bed_id": bed_filter or "DRYRUN-1", "patient_id": "0", "patient_name": "dry-run"}
        meal, slot = {"meal_id": "DRYRUN-MEAL", "meal_name": "dry-run"}, {"time_slot_id": "T1"}
    else:
        print("\n3. 同步 rooms / beds / meals")
        ok1, _, rooms, _ = call(base, ROOMS, token=token, query={"place_id": place})
        ok2, _, beds, _ = call(base, BEDS, token=token, query={"place_id": place})
        ok3, _, meals, _ = call(base, MEALS, token=token, query={"place_id": place})
        if not (ok1 and ok2 and ok3):
            return 1
        occupied = [b for b in beds.get("beds", []) if b.get("patient_id")]
        if bed_filter:
            occupied = [b for b in occupied if b["bed_id"] == bed_filter]
        if not occupied or not meals.get("meals") or not meals.get("time_slots"):
            print(f"   找不到可用的床位/菜單:rooms={len(rooms.get('rooms', []))} beds={len(occupied)} "
                  f"meals={len(meals.get('meals', []))} slots={len(meals.get('time_slots', []))}")
            return 1
        bed, meal, slot = occupied[0], meals["meals"][0], meals["time_slots"][0]
        print(f"   床位 {bed['bed_id']} 住民 {bed.get('patient_name')} / 菜 {meal['meal_name']} / 時段 {slot['time_slot_id']}")

    # RealSense:depth + capture_meta 只配第一張 (就是 --image);不能用時與 App 一樣只送 RGB。
    capture_meta = None
    if depth is not None and meta_path is not None:
        capture_meta, why = load_capture(images[0], depth, meta_path, app_version=app_version,
                                         scale=scale_block(weight_source))
        if capture_meta is None:
            print(f"   ! 深度不能用 ({why}),只送 RGB")

    print(f"\n4. 上傳 {len(images)} 張 ({'餐前/餐後交替' if phase is None else phase})")
    last = None
    failed = 0
    for i, image in enumerate(images):
        ph = phase or ("before" if i % 2 == 0 else "after")
        w = weight if ph == "before" else round(weight * 0.65, 1)
        with_depth = capture_meta is not None and i == 0
        fields = {
            "bed_id": bed["bed_id"], "patient_id": bed["patient_id"],
            "meal_id": meal["meal_id"], "meal_time_slot": slot["time_slot_id"],
            "before_after": ph, "capture_time": str(int(time.time())),
            "device_id": device_id, "client_record_id": str(uuid.uuid4()),
        }
        if weight_source != "none":  # 沒有重量時不帶 weight_g (與 App 相同)
            fields["weight_g"] = f"{w:.1f}"
        fields["edge_result"] = edge_result(weight_source, with_depth, note_tags or [], note)
        if with_depth:
            fields["capture_meta"] = json.dumps(capture_meta, ensure_ascii=False)
        files = file_parts(image, depth if with_depth else None)
        if dry_run:
            describe_multipart(RECORDS, fields, files)
            if with_depth:
                print("     capture_meta =")
                print("       " + json.dumps(capture_meta, ensure_ascii=False, indent=2).replace("\n", "\n       "))
            continue
        ok, status, data, _ = call(base, RECORDS, token=token, multipart=(fields, files))
        if ok:
            print(f"   ✓ {image.name} {ph} {w} g ({weight_source}{'、含 depth' if with_depth else ''}) "
                  f"→ record_id={data.get('record_id')} ai_status={data.get('ai_status')}")
            last = (fields, files)
        else:
            failed += 1
        time.sleep(0.2)

    if dry_run:
        return 0
    if repeat_last is None:
        repeat_last = (not NO_INPUT
                       and last is not None
                       and menu("要重送最後一筆 (同 client_record_id) 驗證去重嗎?", ["要", "不要"]) == 0)
    if last and repeat_last:
        ok, _, data, _ = call(base, RECORDS, token=token, multipart=last)
        if ok:
            print(f"   ✓ record_id={data.get('record_id')} duplicate={data.get('duplicate')} (應與上一筆相同)")
        else:
            failed += 1
    return 1 if failed else 0


def send_calibration(base: str, token: str | None, kind: str, image: Path, depth: Path, meta_path: Path, *,
                     device_id: str | None = None, app_version: str = APP_VERSION,
                     repeat_last: bool = False, dry_run: bool = False) -> int:
    """空秤校正 / 每日檢查 (PDF U2):沒有住民、沒有菜,server 當場回 ok / failed。"""
    # 校正拍攝不讀秤,capture_meta.scale 為 null (與 App 的 captureForCalibration 相同)。
    capture_meta, why = load_capture(image, depth, meta_path, app_version=app_version, scale=None)
    if capture_meta is None:
        print(f"   ✗ 這組檔案不能用:{why} (校正一定要有深度)")
        return 1
    frames = capture_meta["depth"].get("frames_merged")
    expected = 30 if kind == "calibration" else 15
    if frames != expected:
        print(f"   ! frames_merged={frames},App 的 {kind} 是 {expected} 幀 (bridge --frames {expected})")
    fields = {
        "kind": kind,
        "device_id": device_id or str(uuid.uuid4()),
        "capture_time": str(int(time.time())),
        "client_record_id": str(uuid.uuid4()),
        "capture_meta": json.dumps(capture_meta, ensure_ascii=False),
    }
    files = file_parts(image, depth)
    print(f"\n3. 上傳 {kind}")
    if dry_run:
        describe_multipart(CALIBRATIONS, fields, files)
        print("     capture_meta =")
        print("       " + json.dumps(capture_meta, ensure_ascii=False, indent=2).replace("\n", "\n       "))
        return 0
    for attempt in range(2 if repeat_last else 1):
        ok, status, data, _ = call(base, CALIBRATIONS, token=token, multipart=(fields, files))
        if not ok:
            return 1
        mark = "✓" if data.get("status") == "ok" else "✗"
        print(f"   {mark} calibration_id={data.get('calibration_id')} status={data.get('status')} "
              f"reason={data.get('reason')}{' (重送,應與上一筆相同)' if attempt else ''}")
        if data.get("stats"):
            print("     stats = " + json.dumps(data["stats"], ensure_ascii=False))
    return 0


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(
        description="不經 App 打 server 的機台 API (配對 → 同步 → 上傳 → 去重)。不帶參數 = 全部互動詢問。",
        epilog="RealSense 格式的例子見檔案開頭的說明。")
    ap.add_argument("--server", help=f"伺服器網址 (預設會問;--no-input 時 {DEFAULT_SERVER})")
    ap.add_argument("--place", help="場域 place_id (預設 demo)")
    ap.add_argument("--images", metavar="DIR", help="照片資料夾 (預設 test_images),餐前 / 餐後交替送")
    ap.add_argument("--image", metavar="FILE", help="只送這一張 (搭配 --depth / --meta;校正模式必填)")
    ap.add_argument("--depth", metavar="FILE", help="原始深度 16-bit PNG (bridge 的 DEPTH 輸出),配 --image")
    ap.add_argument("--meta", metavar="FILE",
                    help="bridge 的 META (spoonfull-rgbd/2) 或已轉好的 capture_meta;會轉成 capture_meta schema 1.0")
    ap.add_argument("--calibration", choices=CALIBRATION_KINDS, metavar="KIND",
                    help="改送 api/machine/calibrations/:calibration (空秤校正) 或 daily_check (每日檢查)")
    ap.add_argument("--token", help="已有的 device_token (也可用環境變數 SPOONFULL_DEVICE_TOKEN);沒給就走配對")
    ap.add_argument("--weight", type=float, help="餐前重量 g (預設 420;餐後自動 ×0.65)")
    ap.add_argument("--weight-source", choices=WEIGHT_SOURCES, default="scale",
                    help="edge_result.weight_source:scale 真的秤 / manual 人工輸入 / dummy 秤到貨前的假值 / "
                         "none 沒有重量 (不帶 weight_g)。預設 scale")
    ap.add_argument("--phase", choices=("before", "after"), help="全部當餐前或餐後送 (預設交替)")
    ap.add_argument("--bed", metavar="BED_ID", help="指定床位 (預設第一個有住民的床)")
    ap.add_argument("--device-id", help="device_id 欄位 (預設隨機 UUID)")
    ap.add_argument("--app-version", default=APP_VERSION, help="capture_meta.software.app")
    ap.add_argument("--note-tag", action="append", default=[], metavar="TAG",
                    help="edge_result.note_tags 的一項 (照服員備註,可重複),例:--note-tag hard_to_chew")
    ap.add_argument("--note", help="edge_result.note (自由文字備註)")
    ap.add_argument("--repeat-last", action="store_true", help="最後一筆用同一個 client_record_id 再送一次 (驗證去重)")
    ap.add_argument("--dry-run", action="store_true", help="不連線:只印出會送的 multipart 欄位名稱、大小與 capture_meta")
    ap.add_argument("--no-input", action="store_true", help="不詢問,沒給的參數用預設值")
    args = ap.parse_args(argv)
    if bool(args.depth) != bool(args.meta):
        ap.error("--depth 與 --meta 要一起給")
    if args.depth and not args.image:
        ap.error("--depth / --meta 要搭配 --image (那一張彩色 PNG)")
    if args.calibration and not (args.image and args.depth):
        ap.error("--calibration 需要 --image、--depth、--meta")
    if args.image and args.images:
        ap.error("--image 與 --images 擇一")
    return args


def get_token(base: str, given: str | None) -> str | None:
    """參數 / 環境變數有 token 就驗證後使用;否則問要配對還是輸入。"""
    token = given or os.environ.get("SPOONFULL_DEVICE_TOKEN")
    if not token:
        choice = menu("要怎麼取得 token?", ["配對 (取配對碼 → 請管理員在網頁核准)", "我已經有 device_token", "離開"])
        if choice == 2:
            raise SystemExit(0)
        if choice == 0:
            return pair(base)
        token = ask("device_token")
    ok, _, me, _ = call(base, ME, token=token)
    if not ok:
        return None
    print(f"   ✓ token 有效:device_id={me.get('device_id')} device_name={me.get('device_name')} location={me.get('location')}")
    return token


def main(argv: list[str] | None = None) -> int:
    global NO_INPUT
    # Windows 主控台常是 cp932 / cp950,避免中文輸出炸掉
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass

    args = parse_args(argv)
    NO_INPUT = args.no_input or args.dry_run
    dry = args.dry_run

    base = "" if dry else (args.server or ask("伺服器網址", DEFAULT_SERVER)).rstrip("/") + "/"
    depth = Path(args.depth) if args.depth else None
    meta_path = Path(args.meta) if args.meta else None

    if args.calibration:
        token = None if dry else get_token(base, args.token)
        if not dry and not token:
            return 1
        return send_calibration(base, token, args.calibration, Path(args.image), depth, meta_path,
                                device_id=args.device_id, app_version=args.app_version,
                                repeat_last=args.repeat_last, dry_run=dry)

    place = args.place or ("demo" if dry else ask("場域 place_id", "demo"))
    if args.image:
        images = [Path(args.image)]
        if not images[0].is_file():
            print(f"找不到 {images[0]}")
            return 1
    else:
        images_dir = Path(args.images or ask("照片資料夾", "test_images"))
        images = sorted(p for p in images_dir.iterdir()
                        if p.suffix.lower() in {".jpg", ".jpeg", ".png"}) if images_dir.is_dir() else []
        if not images:
            print(f"{images_dir} 裡沒有 JPG / PNG")
            return 1

    token = None if dry else get_token(base, args.token)
    if not dry and not token:
        return 1

    weight = args.weight if args.weight is not None else float(ask("餐前重量 (g)", "420"))
    bed_filter = args.bed
    if bed_filter is None and menu("床位", ["自動取第一個有住民的床", "指定 bed_id"]) == 1:
        bed_filter = ask("bed_id")
    return sync_and_upload(base, token, place, images, weight, bed_filter,
                           weight_source=args.weight_source, depth=depth, meta_path=meta_path,
                           device_id=args.device_id, app_version=args.app_version,
                           note_tags=args.note_tag, note=args.note, phase=args.phase,
                           repeat_last=True if args.repeat_last else None, dry_run=dry)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\n已取消")
        sys.exit(130)
