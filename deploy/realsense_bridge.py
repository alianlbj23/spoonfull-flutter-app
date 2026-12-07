#!/usr/bin/env python3
"""Intel RealSense D435f → 原始 RGB-D 擷取,給 Spoonfull App 的「RealSense D435f」相機來源呼叫。

規格:docs/REALSENSE_CLIENT_SPEC.md §1 (bridge 版本 0.2.0,meta 格式 spoonfull-rgbd/2)。

為什麼需要這支程式:App (Dart) 不直接連結 librealsense,改由這支小程式 (pyrealsense2) 拍照後寫成
三個檔案,App 再讀檔上傳。機台**不做**深度對齊、換算、濾波、補洞:上傳的是相機的原始資料,
對齊與體積計算由 server 處理 (所以 meta 要帶深度 / 彩色兩組內參與兩者之間的外參)。

用法:
  realsense_bridge.py --probe                       偵測相機:stdout 印 JSON (序號 / 韌體 / USB),找不到回 2
  realsense_bridge.py --once COLOR.png DEPTH.png META.json [--frames N] [--serial <序號>] [--timeout 10]
                      [--width 1280 --height 720] [--depth-width 848 --depth-height 480] [--warmup 15]
  realsense_bridge.py --preview [--preview-fps 10] [--preview-width 640] [--serial <序號>]
                      即時預覽 (App 的拍照畫面):stdout 連續送出縮小的 JPEG 影格,stdin 收指令拍照
  realsense_bridge.py --mock (--probe | --once ... | --preview)
                      沒有相機時產生合成餐盒 (格式與真相機相同,meta 的 mock 為 true)
  realsense_bridge.py --write-default-settings      把預設相機設定寫成設定檔 (已存在就不覆蓋)

串流:彩色 1280x720 rgb8、深度 848x480 z16 (各自的原始解析度,不對齊),@30;USB 2 開不起來時往下試 15 / 6 fps。

輸出 (一次拍攝三個檔):
  COLOR : 1280x720 RGB 無損 PNG,不裁切、不縮放 (不管副檔名,內容一律是 PNG)
  DEPTH : 848x480 16-bit 單通道 PNG,相機原始值;公尺 = 值 × depth.depth_scale_m;0 = 量不到
  META  : JSON (format "spoonfull-rgbd/2"):camera (型號 / 序號 / 韌體 / 實際套用的相機設定 / health_check)、
          depth 與 color (解析度 / fps / 內參;color 另有 OpenCV 校正的 opencv_intrinsics)、
          depth_to_color 外參 (rotation 9 個數、translation_m 3 個數)、captured_at (本地時間帶時區)、
          stats (depth_valid_ratio、center_median_m)
  --frames N (預設 1):連拍 N 組,深度每個像素取有效值 (≠0) 的中位數,有效樣本少於 N/2 的像素填 0;
          彩色取最後一張。逾時時至少要收到一半才算成功,meta 的 frames_merged 是實際合併的張數。
  --timeout 預設 10 秒,--frames > 1 時每幀自動多給 0.2 秒。

相機設定 (每次啟動都載入同一份):~/.config/spoonfull/camera_settings.json
  (環境變數 SPOONFULL_CAMERA_SETTINGS 可改路徑;不存在時用預設值,見 DEFAULT_SETTINGS)。
  啟動串流後依序套用:advanced_preset_file (RealSense Viewer 匯出的 Advanced Mode JSON) → visual preset →
  depth_units → 投射器 → RGB 曝光 / 增益 / 白平衡 → disparity shift (Advanced Mode)。
  相機不支援的項目記 log 跳過;實際套用的值寫進 meta。不開任何後處理濾波 (含補洞)。

meta 另外讀兩個檔 (都在 ~/.config/spoonfull/,跟著 XDG_CONFIG_HOME):
  calibration_log.jsonl  同序號最近一筆 item == "health_check" → camera.health_check;沒有就 null
  rgb_intrinsics.json    realsense_tool 的 OpenCV RGB 校正;序號與解析度都相符才帶 color.opencv_intrinsics

--preview 的通訊格式:
  stdout (二進位):每則訊息是一行「<kind> <bytes>\\n」接著 bytes 個 byte 的內容
    ready     JSON   串流已啟動:serial / name / usb_type / width / height / fps / depth_width / depth_height
    frame     JPEG   預覽影格 (寬 --preview-width,每秒 --preview-fps 張)
    aruco     JSON   約每秒 2 次,預覽影格上偵測到的 ArUco (DICT_4X4_50):{"ids": [0, 1, 2, 3], "count": 4}
                     OpenCV 沒有 aruco 模組時不送
    captured  JSON   拍照完成:serial / width / height / fps / depth_width / depth_height /
                     frames_merged / depth_valid_ratio
    error     文字   拍照失敗 (串流繼續,可再按一次)
  stdin (每行一個 JSON):
    {"cmd": "capture", "color": "x.png", "depth": "x_depth.png", "meta": "x_meta.json", "frames": 1}
        用串流中接下來的 N 組影格拍一張 (舊鍵 "rgb" 視同 "color";frames 省略 = 1)
    {"cmd": "quit"}                                                                        結束
  stdin 被關掉 (App 結束) 時程式自己退出。

結束碼:0 成功;1 參數錯誤或 pyrealsense2 / numpy 沒裝;2 找不到相機;3 擷取失敗 / 逾時 / 預覽中串流中斷。

安裝相依 (Raspberry Pi 5 / Pi OS Bookworm):
  sudo apt install python3-numpy python3-opencv      (或 python3-pil;兩者擇一即可,沒有 OpenCV 就沒有 aruco 訊息)
  librealsense + pyrealsense2 要從原始碼建:見 deploy/build-librealsense.sh
Ubuntu x86_64 開發機:pip install pyrealsense2 numpy opencv-python-headless
"""
from __future__ import annotations

import argparse
import io
import json
import math
import os
import queue
import sys
import threading
import time
from datetime import datetime
from pathlib import Path

BRIDGE_VERSION = "0.2.0"
FORMAT = "spoonfull-rgbd/2"
EXIT_USAGE = 1
EXIT_NO_DEVICE = 2
EXIT_CAPTURE = 3

MOCK_SERIAL = "MOCK000000"
MOCK_NAME = "Intel RealSense D435f (mock)"

# D435 系列:彩色 rgb8 與深度 z16 各自支援的解析度 (不對齊,兩者不必相同)
COLOR_SUPPORTED = {(640, 480), (848, 480), (1280, 720), (1920, 1080)}
DEPTH_SUPPORTED = {(424, 240), (480, 270), (640, 360), (640, 480), (848, 480), (1280, 720)}
MAX_FRAMES = 300
FRAME_EXTRA_TIMEOUT_S = 0.2  # --frames > 1 時每幀多給的逾時
ARUCO_INTERVAL_S = 0.5  # 約每秒 2 次

DEFAULT_SETTINGS = {
    "preset": "high_accuracy",
    "depth_units": 0.0001,
    "emitter_enabled": True,
    "color_auto_exposure": False,
    "color_exposure": 166,
    "color_gain": 64,
    "color_auto_white_balance": False,
    "color_white_balance": 4600,
    "disparity_shift": 0,
    "advanced_preset_file": None,
}


def log(msg: str) -> None:
    print(f"[realsense] {msg}", file=sys.stderr, flush=True)


class NoDevice(Exception):
    """找不到相機 (結束碼 2)。"""


class CaptureError(Exception):
    """擷取失敗 / 逾時 (結束碼 3)。"""


# ---------------------------------------------------------------- 設定檔 / 校正紀錄
def config_dir() -> Path:
    """與 realsense_tool.CONFIG_DIR 相同 (跟著 XDG_CONFIG_HOME);每次呼叫重新讀環境變數。"""
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "spoonfull"


def settings_path() -> Path:
    env = os.environ.get("SPOONFULL_CAMERA_SETTINGS")
    return Path(env).expanduser() if env else config_dir() / "camera_settings.json"


def load_settings(path: Path | None = None) -> dict:
    """設定檔的值蓋過預設值;檔案不存在 / 壞掉時用預設值 (壞掉會記 log)。"""
    path = path or settings_path()
    settings = dict(DEFAULT_SETTINGS)
    if not path.exists():
        return settings
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, ValueError) as e:
        log(f"相機設定檔 {path} 無法讀取 ({e}),改用預設值")
        return settings
    if not isinstance(data, dict):
        log(f"相機設定檔 {path} 不是 JSON 物件,改用預設值")
        return settings
    for key, value in data.items():
        if key in settings:
            settings[key] = value
        else:
            log(f"相機設定檔有不認識的鍵 {key!r},忽略")
    return settings


def write_default_settings(path: Path | None = None) -> bool:
    """把預設值寫成設定檔;已存在就不覆蓋。回傳是否有寫。"""
    path = path or settings_path()
    if path.exists():
        log(f"相機設定檔已存在,不覆蓋:{path}")
        return False
    _write_atomic(path, (json.dumps(DEFAULT_SETTINGS, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    log(f"已寫入預設相機設定:{path}")
    return True


def _is_number(x) -> bool:
    return isinstance(x, (int, float)) and not isinstance(x, bool) and math.isfinite(x)


def _date_part(text) -> str | None:
    return text[:10] if isinstance(text, str) and len(text) >= 10 else None


def read_health_check(serial: str | None, path: Path | None = None) -> dict | None:
    """calibration_log.jsonl 裡同序號、最後一筆 item == "health_check" → {"value", "checked_at"}。"""
    if not serial:
        return None
    path = path or config_dir() / "calibration_log.jsonl"
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return None
    except (OSError, UnicodeDecodeError) as e:
        log(f"校正紀錄 {path} 無法讀取:{e}")
        return None
    for line in reversed(lines):  # 一行一筆、依時間附加,越後面越新
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if not isinstance(row, dict) or row.get("item") != "health_check" or row.get("camera_serial") != serial:
            continue
        result = row.get("result")
        value = result.get("value") if isinstance(result, dict) else None
        if _is_number(value):
            return {"value": value, "checked_at": _date_part(row.get("at"))}
    return None


def read_opencv_intrinsics(serial: str | None, width: int, height: int, path: Path | None = None) -> dict | None:
    """realsense_tool 存的 rgb_intrinsics.json;序號與解析度都相符才回傳 (camera_matrix 攤平成 9 個數)。"""
    path = path or config_dir() / "rgb_intrinsics.json"
    if not serial or not path.exists():
        return None
    try:
        rec = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, ValueError) as e:
        log(f"RGB 校正檔 {path} 無法讀取:{e}")
        return None
    if not isinstance(rec, dict) or rec.get("serial") != serial:
        return None
    res = rec.get("resolution") if isinstance(rec.get("resolution"), dict) else {}
    if (res.get("width"), res.get("height")) != (width, height):
        return None
    k = rec.get("camera_matrix")
    dist = rec.get("dist_coeffs")
    if not (isinstance(k, list) and len(k) == 3
            and all(isinstance(r, list) and len(r) == 3 and all(_is_number(x) for x in r) for r in k)
            and isinstance(dist, list) and len(dist) >= 4 and all(_is_number(x) for x in dist)):
        log(f"RGB 校正檔 {path} 格式不正確 (camera_matrix 要 3x3、dist_coeffs 至少 4 個數值),不帶 opencv_intrinsics")
        return None
    err = rec.get("reprojection_error_px")
    cv = err.get("opencv") if isinstance(err, dict) else None
    rms = cv.get("all") if isinstance(cv, dict) else None
    return {
        "camera_matrix": [float(x) for row in k for x in row],
        "dist_coeffs": [float(x) for x in dist],
        "rms_px": rms if _is_number(rms) else None,
        "calibrated_at": _date_part(rec.get("date")),
    }


def local_iso_now() -> str:
    """機台本地時間,帶時區 (例 2026-11-16T12:05:31.512+08:00)。"""
    return datetime.now().astimezone().isoformat(timespec="milliseconds")


def effective_timeout(timeout: float, frames: int) -> float:
    return timeout + FRAME_EXTRA_TIMEOUT_S * frames if frames > 1 else timeout


# ---------------------------------------------------------------- 深度合併 / 統計
def _import_np():
    try:
        import numpy as np
    except ImportError:
        log("需要 numpy:sudo apt install python3-numpy")
        sys.exit(EXIT_USAGE)
    return np


def merge_depth_frames(frames: list):
    """N 張 uint16 原始深度 → 每個像素取有效值 (≠0) 的中位數;有效樣本少於 N/2 的像素填 0。

    中位數在有效樣本為偶數時取中間兩個的平均 (四捨五入到整數,與 numpy.median 相同)。
    """
    np = _import_np()
    if not frames:
        raise ValueError("沒有深度影格可以合併")
    shape = frames[0].shape
    if any(f.shape != shape for f in frames):
        raise ValueError("深度影格尺寸不一致")
    if len(frames) == 1:
        return np.array(frames[0], dtype=np.uint16, copy=True)
    stack = np.stack(frames).astype(np.int32)
    count = np.count_nonzero(stack, axis=0)
    stack[stack == 0] = 1 << 20  # 無效值排到最後,前 count 個就是有效值 (已排序)
    stack.sort(axis=0)
    lo = np.maximum((count - 1) // 2, 0)[None]
    hi = np.maximum(count // 2, 0)[None]
    med = (np.take_along_axis(stack, lo, 0)[0] + np.take_along_axis(stack, hi, 0)[0]) / 2.0
    out = np.zeros(shape, dtype=np.uint16)
    keep = count * 2 >= len(frames)
    out[keep] = np.clip(np.rint(med[keep]), 0, 65535).astype(np.uint16)
    return out


def depth_stats(np, depth, depth_scale: float) -> dict:
    """有效深度比例,與畫面中央 10% x 10% 有效深度的中位數 (公尺)。"""
    h, w = depth.shape[:2]
    center = depth[h * 45 // 100:h * 55 // 100 + 1, w * 45 // 100:w * 55 // 100 + 1]
    valid = center[center > 0]
    return {
        "depth_valid_ratio": round(float(np.count_nonzero(depth)) / depth.size, 4),
        "center_median_m": round(float(np.median(valid)) * depth_scale, 4) if valid.size else None,
    }


# ---------------------------------------------------------------- 影像寫檔
def _write_atomic(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_bytes(data)
    tmp.replace(path)


def encode_png(np, img) -> bytes:
    """HxWx3 uint8 (RGB 順序) 或 HxW uint16 → 無損 PNG bytes。優先用 OpenCV,沒有就用 Pillow。"""
    img = np.ascontiguousarray(img)
    try:
        import cv2

        ok, buf = cv2.imencode(".png", img[:, :, ::-1] if img.ndim == 3 else img)
        if not ok:
            raise RuntimeError("cv2.imencode PNG 失敗")
        return buf.tobytes()
    except ImportError:
        pass
    try:
        from PIL import Image
    except ImportError:
        log("需要 python3-opencv 或 python3-pil 其中之一才能寫 PNG")
        sys.exit(EXIT_USAGE)
    out = io.BytesIO()
    Image.fromarray(img).save(out, "PNG")  # uint16 → I;16 模式,存成 16-bit 灰階 PNG
    return out.getvalue()


def write_outputs(np, rgb, depth, meta: dict, color_path: Path, depth_path: Path, meta_path: Path) -> None:
    """三個檔都先寫暫存檔再改名;meta 最後寫。"""
    _write_atomic(color_path, encode_png(np, rgb))
    _write_atomic(depth_path, encode_png(np, depth.astype(np.uint16, copy=False)))
    _write_atomic(meta_path, json.dumps(meta, ensure_ascii=False, indent=2).encode("utf-8"))


def encode_jpeg(np, rgb, quality: int = 70) -> bytes:
    """預覽影格:HxWx3 uint8 (RGB) → JPEG bytes。優先 OpenCV,沒有就用 Pillow。"""
    rgb = np.ascontiguousarray(rgb)
    try:
        import cv2

        ok, buf = cv2.imencode(".jpg", rgb[:, :, ::-1], [int(cv2.IMWRITE_JPEG_QUALITY), quality])
        if not ok:
            raise RuntimeError("cv2.imencode 失敗")
        return buf.tobytes()
    except ImportError:
        pass
    try:
        from PIL import Image
    except ImportError:
        log("需要 python3-opencv 或 python3-pil 其中之一才能編碼 JPEG")
        sys.exit(EXIT_USAGE)
    out = io.BytesIO()
    Image.fromarray(rgb).save(out, "JPEG", quality=quality)
    return out.getvalue()


def downscale(rgb, max_width: int):
    """預覽不需要全解析度:整數倍抽樣到寬度不超過 max_width。"""
    step = max(1, -(-rgb.shape[1] // max(1, max_width)))
    return rgb[::step, ::step]


# ---------------------------------------------------------------- ArUco (預覽提示用)
def _aruco_dictionary(aruco):
    if hasattr(aruco, "getPredefinedDictionary"):
        return aruco.getPredefinedDictionary(aruco.DICT_4X4_50)
    return aruco.Dictionary_get(aruco.DICT_4X4_50)  # 很舊的 OpenCV


def aruco_detector():
    """回傳 detect(rgb) → 排序過的 id 清單;OpenCV 沒有 aruco 模組時回傳 None。新舊 API 都支援。"""
    try:
        import cv2

        aruco = cv2.aruco
        dictionary = _aruco_dictionary(aruco)
        if hasattr(aruco, "ArucoDetector"):  # OpenCV >= 4.7
            detector = aruco.ArucoDetector(dictionary, aruco.DetectorParameters())
            find = lambda gray: detector.detectMarkers(gray)[1]  # noqa: E731
        else:
            params = aruco.DetectorParameters_create()
            find = lambda gray: aruco.detectMarkers(gray, dictionary, parameters=params)[1]  # noqa: E731
    except (ImportError, AttributeError):
        return None

    def detect(rgb) -> list[int]:
        ids = find(cv2.cvtColor(rgb, cv2.COLOR_RGB2GRAY))
        return [] if ids is None else sorted({int(i) for i in ids.ravel()})

    return detect


def _aruco_marker(size: int):
    """合成畫面用的 DICT_4X4_50 標記影像 (uint8 灰階);沒有 aruco 模組時回傳 None。"""
    try:
        import cv2

        aruco = cv2.aruco
        dictionary = _aruco_dictionary(aruco)
        if hasattr(aruco, "generateImageMarker"):  # OpenCV >= 4.7
            return lambda i: aruco.generateImageMarker(dictionary, i, size)
        return lambda i: aruco.drawMarker(dictionary, i, size)
    except (ImportError, AttributeError):
        return None


# ---------------------------------------------------------------- 相機設定套用
def _num(v):
    """選項值 (float32) → JSON 好看的數:整數就用 int,其他保留 float32 的有效位數。"""
    v = float(v)
    if v.is_integer():
        return int(v)
    return float(f"{v:.7g}")


def _get_option(sensor, opt):
    try:
        return _num(sensor.get_option(opt))
    except Exception:  # noqa: BLE001
        return None


def _set_option(sensor, opt, value, label: str):
    """設定一個選項並讀回;相機不支援就記 log 回傳 None,設定失敗則回傳相機目前的值。"""
    if sensor is None:
        log(f"沒有 {label} 所在的感測器,略過")
        return None
    try:
        supported = sensor.supports(opt)
    except Exception:  # noqa: BLE001
        supported = False
    if not supported:
        log(f"相機不支援 {label},略過")
        return None
    try:
        sensor.set_option(opt, float(value))
    except Exception as e:  # noqa: BLE001
        log(f"設定 {label}={value} 失敗 ({e}),略過")
    return _get_option(sensor, opt)


def _preset_name(rs, value) -> str | None:
    if value is None:
        return None
    try:
        return str(rs.rs400_visual_preset(int(value))).split(".")[-1]
    except Exception:  # noqa: BLE001
        return str(value)


def _apply_preset(rs, sensor, name):
    opt = rs.option.visual_preset
    if sensor is None or not sensor.supports(opt):
        log("相機不支援 visual preset,略過")
        return None
    try:
        value = int(getattr(rs.rs400_visual_preset, str(name)))
    except (AttributeError, TypeError, ValueError):
        log(f"不認識的 visual preset {name!r},略過")
        return _preset_name(rs, _get_option(sensor, opt))
    try:
        sensor.set_option(opt, float(value))
    except Exception as e:  # noqa: BLE001
        log(f"設定 visual preset {name} 失敗 ({e}),略過")
        return _preset_name(rs, _get_option(sensor, opt))
    # 之後設定 depth_units / disparity shift 時相機會把 preset 回報成 custom,所以記錄套用成功的名稱
    return str(name)


def _advanced_enabled(advanced) -> bool:
    try:
        return advanced is not None and bool(advanced.is_enabled())
    except Exception:  # noqa: BLE001
        return False


def apply_settings(rs, depth_sensor, color_sensor, advanced, settings: dict) -> dict:
    """依規格順序套用相機設定,回傳實際套用 (讀回) 的值。不支援的項目記 log 跳過。

    advanced:rs.rs400_advanced_mode(device),沒有時給 None。
    """
    opt = rs.option
    applied: dict = {"advanced_preset_file": None}

    preset_file = settings.get("advanced_preset_file")
    if preset_file:
        p = Path(str(preset_file)).expanduser()
        if not _advanced_enabled(advanced):
            log("相機沒有開啟 Advanced Mode,略過 advanced_preset_file (可用 realsense_tool 開啟)")
        else:
            try:
                advanced.load_json(p.read_text(encoding="utf-8"))
                applied["advanced_preset_file"] = str(p)
            except Exception as e:  # noqa: BLE001
                log(f"載入 Advanced Mode 設定 {p} 失敗 ({e}),略過")

    applied["preset"] = _apply_preset(rs, depth_sensor, settings.get("preset"))
    applied["depth_units"] = _set_option(depth_sensor, opt.depth_units, settings["depth_units"], "depth_units")
    emitter = _set_option(depth_sensor, opt.emitter_enabled, 1 if settings["emitter_enabled"] else 0,
                          "emitter_enabled")
    applied["emitter_enabled"] = None if emitter is None else bool(emitter)

    auto_exp = bool(settings["color_auto_exposure"])
    v = _set_option(color_sensor, opt.enable_auto_exposure, int(auto_exp), "color_auto_exposure")
    applied["color_auto_exposure"] = None if v is None else bool(v)
    if auto_exp:  # 自動曝光時不設定曝光值 / 增益 (設了相機會關掉自動曝光),只記錄目前的值
        applied["color_exposure"] = _get_option(color_sensor, opt.exposure) if color_sensor else None
        applied["color_gain"] = _get_option(color_sensor, opt.gain) if color_sensor else None
    else:
        applied["color_exposure"] = _set_option(color_sensor, opt.exposure, settings["color_exposure"],
                                                "color_exposure")
        applied["color_gain"] = _set_option(color_sensor, opt.gain, settings["color_gain"], "color_gain")

    auto_wb = bool(settings["color_auto_white_balance"])
    v = _set_option(color_sensor, opt.enable_auto_white_balance, int(auto_wb), "color_auto_white_balance")
    applied["color_auto_white_balance"] = None if v is None else bool(v)
    if auto_wb:
        applied["color_white_balance"] = (_get_option(color_sensor, opt.white_balance)
                                          if color_sensor and v is not None else None)
    else:
        applied["color_white_balance"] = _set_option(color_sensor, opt.white_balance,
                                                     settings["color_white_balance"], "color_white_balance")

    applied["disparity_shift"] = None
    if not _advanced_enabled(advanced):
        log("相機沒有開啟 Advanced Mode,無法設定 / 讀取 disparity shift,略過")
    else:
        try:
            table = advanced.get_depth_table()
            table.disparityShift = int(settings["disparity_shift"])
            advanced.set_depth_table(table)
        except Exception as e:  # noqa: BLE001
            log(f"設定 disparity shift 失敗 ({e}),略過")
        try:
            applied["disparity_shift"] = int(advanced.get_depth_table().disparityShift)
        except Exception:  # noqa: BLE001
            pass
    return applied


# ---------------------------------------------------------------- meta
def camera_model(name: str | None) -> str | None:
    """「Intel RealSense D435f (mock)」→「D435f」。"""
    if not name:
        return None
    words = name.split("(")[0].split()
    return words[-1] if words else None


def intr_dict(intr) -> dict:
    return {
        "fx": float(intr.fx), "fy": float(intr.fy), "ppx": float(intr.ppx), "ppy": float(intr.ppy),
        "model": str(intr.model).split(".")[-1],
        "coeffs": [float(c) for c in intr.coeffs],
    }


def build_meta(np, *, mock: bool, librealsense, info: dict, applied: dict, depth_info: dict, color_info: dict,
               depth_to_color: dict, depth, frames_requested: int, frames_merged: int, captured_at: str) -> dict:
    """真相機與 mock 共用,保證兩者 meta 格式相同 (規格 §1.2)。"""
    serial = info.get("serial")
    return {
        "format": FORMAT,
        "bridge_version": BRIDGE_VERSION,
        "librealsense": librealsense,
        "mock": mock,
        "camera": {
            "model": camera_model(info.get("name")),
            "name": info.get("name"),
            "serial": serial,
            "firmware": info.get("firmware"),
            "usb_type": info.get("usb_type"),
            "preset": applied.get("preset"),
            "disparity_shift": applied.get("disparity_shift"),
            "emitter_enabled": applied.get("emitter_enabled"),
            "color_auto_exposure": applied.get("color_auto_exposure"),
            "color_exposure": applied.get("color_exposure"),
            "color_gain": applied.get("color_gain"),
            "color_auto_white_balance": applied.get("color_auto_white_balance"),
            "color_white_balance": applied.get("color_white_balance"),
            "advanced_preset_file": applied.get("advanced_preset_file"),
            "health_check": read_health_check(serial),
        },
        "depth": {
            **{k: depth_info[k] for k in ("width", "height", "fps", "depth_scale_m")},
            "frames_requested": frames_requested,
            "frames_merged": frames_merged,
            "merge": "median_valid",
            "intrinsics": depth_info["intrinsics"],
        },
        "color": {
            **{k: color_info[k] for k in ("width", "height", "fps", "intrinsics")},
            "opencv_intrinsics": read_opencv_intrinsics(serial, color_info["width"], color_info["height"]),
        },
        "depth_to_color": depth_to_color,
        "captured_at": captured_at,
        "stats": depth_stats(np, depth, depth_info["depth_scale_m"]),
    }


def summary(meta: dict) -> dict:
    """--once 的 stdout 與預覽的 captured 訊息。"""
    return {
        "serial": meta["camera"]["serial"],
        "width": meta["color"]["width"], "height": meta["color"]["height"], "fps": meta["color"]["fps"],
        "depth_width": meta["depth"]["width"], "depth_height": meta["depth"]["height"],
        "frames_merged": meta["depth"]["frames_merged"],
        "depth_valid_ratio": meta["stats"]["depth_valid_ratio"],
    }


# ---------------------------------------------------------------- 真相機
def _import_rs():
    try:
        import pyrealsense2 as rs
    except ImportError:
        log("找不到 pyrealsense2。Raspberry Pi 請執行 deploy/build-librealsense.sh;x86_64 可 pip install pyrealsense2。")
        sys.exit(EXIT_USAGE)
    # pip 的 wheel 多一層 pyrealsense2.pyrealsense2 (__version__ 也只在裡面那層)
    if not hasattr(rs, "pipeline") and hasattr(rs, "pyrealsense2"):
        rs = rs.pyrealsense2
    return rs


def _rs_version(rs) -> str | None:
    for m in (rs, getattr(rs, "pyrealsense2", None)):
        v = getattr(m, "__version__", None)
        if v:
            return str(v)
    return None


def _info(dev, rs, key: str) -> str | None:
    try:
        info = getattr(rs.camera_info, key)
        return dev.get_info(info) if dev.supports(info) else None
    except Exception:  # noqa: BLE001
        return None


def describe_device(dev, rs) -> dict:
    return {
        "serial": _info(dev, rs, "serial_number"),
        "name": _info(dev, rs, "name"),
        "firmware": _info(dev, rs, "firmware_version"),
        "usb_type": _info(dev, rs, "usb_type_descriptor"),
        "product_line": _info(dev, rs, "product_line"),
        "product_id": _info(dev, rs, "product_id"),
    }


def apply_device_settings(rs, dev, settings: dict) -> dict:
    """對還沒開串流的相機套用設定 (apply_settings 的包裝:從裝置取出感測器與 Advanced Mode)。"""
    depth_sensor = dev.first_depth_sensor()
    try:
        color_sensor = dev.first_color_sensor()
    except Exception:  # noqa: BLE001
        color_sensor = None
    try:
        advanced = rs.rs400_advanced_mode(dev)
    except Exception:  # noqa: BLE001
        advanced = None
    return apply_settings(rs, depth_sensor, color_sensor, advanced, settings)


def find_devices(rs, serial: str | None = None) -> list:
    ctx = rs.context()
    devices = list(ctx.query_devices())
    if serial:
        devices = [d for d in devices if _info(d, rs, "serial_number") == serial]
    return devices


def probe(args) -> int:
    rs = _import_rs()
    devices = find_devices(rs, args.serial)
    if not devices:
        print(json.dumps({"found": False, "devices": [], "bridge_version": BRIDGE_VERSION}))
        log("找不到 RealSense 相機" + (f" (序號 {args.serial})" if args.serial else ""))
        return EXIT_NO_DEVICE
    described = [describe_device(d, rs) for d in devices]
    print(json.dumps({"found": True, "bridge_version": BRIDGE_VERSION, "librealsense": _rs_version(rs),
                      **described[0], "devices": described}, ensure_ascii=False))
    return 0


def start_pipeline(rs, serial: str | None, cw: int, ch: int, dw: int, dh: int):
    """啟動彩色 + 深度串流 (各自的解析度);USB 2 線材 / 埠時 30 fps 開不起來,往下試較低 fps。"""
    pipeline = rs.pipeline()
    last_error: Exception | None = None
    for fps in (30, 15, 6):
        cfg = rs.config()
        if serial:
            cfg.enable_device(serial)
        cfg.enable_stream(rs.stream.color, cw, ch, rs.format.rgb8, fps)
        cfg.enable_stream(rs.stream.depth, dw, dh, rs.format.z16, fps)
        try:
            if not cfg.can_resolve(rs.pipeline_wrapper(pipeline)):
                last_error = RuntimeError(f"彩色 {cw}x{ch} / 深度 {dw}x{dh} @{fps} 不支援")
                continue
            return pipeline, pipeline.start(cfg)
        except Exception as e:  # noqa: BLE001
            last_error = e
            continue
    raise RuntimeError(f"無法啟動串流:{last_error}")


class RealSession:
    """開著的真相機串流:grab() 取一組 (rgb, depth 原始值, 保留用的 frameset)。"""

    mock = False

    def __init__(self, args, settings: dict):
        self.np = _import_np()
        rs = self.rs = _import_rs()
        devices = find_devices(rs, args.serial)
        if not devices:
            raise NoDevice("找不到 RealSense 相機" + (f" (序號 {args.serial})" if args.serial else "")
                           + ",請確認 USB 3 線已接好")
        self.info = describe_device(devices[0], rs)
        # 相機設定要在開串流「之前」套用。實機 (D435、韌體 5.17.3.10、USB 2.1) 量到:串流中設 visual preset
        # 會失敗 (get_xu ... Resource temporarily unavailable),而且緊接著改 depth_units 之後,影格標示
        # 0.0001 m、實際內容卻還是 0.001 m 的值 → 深度整張差 10 倍。先設定再開串流兩者都正常。
        self.applied = apply_device_settings(rs, devices[0], settings)
        self.pipeline, profile = start_pipeline(rs, self.info["serial"], args.width, args.height,
                                                args.depth_width, args.depth_height)
        try:
            dev = profile.get_device()
            depth_sensor = dev.first_depth_sensor()
            self.depth_scale = float(depth_sensor.get_depth_scale())  # 套用 depth_units 之後才讀
            dp = profile.get_stream(rs.stream.depth).as_video_stream_profile()
            cp = profile.get_stream(rs.stream.color).as_video_stream_profile()
            ext = dp.get_extrinsics_to(cp)
            self.depth_info = {"width": int(dp.width()), "height": int(dp.height()), "fps": int(dp.fps()),
                               "depth_scale_m": _num(self.depth_scale), "intrinsics": intr_dict(dp.get_intrinsics())}
            self.color_info = {"width": int(cp.width()), "height": int(cp.height()), "fps": int(cp.fps()),
                               "intrinsics": intr_dict(cp.get_intrinsics())}
            self.extrinsics = {"rotation": [float(x) for x in ext.rotation],
                               "translation_m": [float(x) for x in ext.translation]}
        except BaseException:
            self.stop()
            raise
        self._warned_units = False

    def grab(self, timeout_s: float):
        fs = self.pipeline.wait_for_frames(max(1, int(timeout_s * 1000)))
        color, depth = fs.get_color_frame(), fs.get_depth_frame()
        if not color or not depth:
            raise RuntimeError("沒有拿到完整的彩色 + 深度影格")
        units = getattr(depth, "get_units", None)
        if units is not None and abs(float(units()) - self.depth_scale) > 1e-4 * self.depth_scale:
            # 剛改 depth_units 時,佇列裡可能還有舊單位的影格:丟掉,不混進輸出
            if not self._warned_units:
                log("丟掉深度單位與設定不同的影格 (剛套用 depth_units)")
                self._warned_units = True
            raise RuntimeError("深度單位尚未更新")
        return self.np.asanyarray(color.get_data()), self.np.asanyarray(depth.get_data()), fs

    def preview_rgb(self, frame, max_width: int):
        return downscale(frame[0], max_width)

    def ready(self) -> dict:
        return {**self.info, "mock": False, "librealsense": _rs_version(self.rs), "bridge_version": BRIDGE_VERSION,
                **self._dims()}

    def _dims(self) -> dict:
        return {"width": self.color_info["width"], "height": self.color_info["height"],
                "fps": self.color_info["fps"],
                "depth_width": self.depth_info["width"], "depth_height": self.depth_info["height"]}

    def meta(self, depth, frames_requested: int, frames_merged: int) -> dict:
        return build_meta(self.np, mock=False, librealsense=_rs_version(self.rs), info=self.info,
                          applied=self.applied, depth_info=self.depth_info, color_info=self.color_info,
                          depth_to_color=self.extrinsics, depth=depth, frames_requested=frames_requested,
                          frames_merged=frames_merged, captured_at=local_iso_now())

    def stop(self) -> None:
        try:
            self.pipeline.stop()
        except Exception:  # noqa: BLE001
            pass


# ---------------------------------------------------------------- 模擬
def _mock_layout(w: int, h: int):
    """餐盒在畫面中的位置 (彩色與深度用同一個比例構圖)。回傳外框與四格。"""
    x0, y0, x1, y1 = int(w * 0.22), int(h * 0.18), int(w * 0.78), int(h * 0.82)
    mx, my = (x0 + x1) // 2, (y0 + y1) // 2
    pad = max(1, int(w * 0.015))
    cells = [
        (x0 + pad, y0 + pad, mx - pad, my - pad),
        (mx + pad, y0 + pad, x1 - pad, my - pad),
        (x0 + pad, my + pad, mx - pad, y1 - pad),
        (mx + pad, my + pad, x1 - pad, y1 - pad),
    ]
    return (x0, y0, x1, y1, mx, my), cells


MOCK_FOOD_COLORS = [(230, 226, 210), (96, 150, 70), (180, 110, 70), (220, 170, 60)]
MOCK_FOOD_HEIGHTS_MM = [18.0, 25.0, 30.0, 12.0]
MOCK_PLANE_MM = 400.0  # 秤盤到相機的距離
MOCK_RIM_MM = 40.0  # 餐盒邊緣高度
MOCK_FLOOR_MM = 10.0  # 餐盒格子底部離秤盤的高度


def render_mock_color(np, w: int, h: int, seed: int = 42):
    """放在秤面上的四格餐盒 (與 App 的 MockCameraService 構圖相同),四個角落貼 ArUco 0–3。"""
    rnd = np.random.default_rng(seed)
    rgb = np.full((h, w, 3), (196, 198, 204), dtype=np.uint8)
    (x0, y0, x1, y1, mx, my), cells = _mock_layout(w, h)
    rgb[y0:y1, x0:x1] = (245, 245, 240)
    rim, t = (70, 70, 75), 3
    rgb[y0:y0 + t, x0:x1] = rim
    rgb[y1 - t:y1, x0:x1] = rim
    rgb[y0:y1, x0:x0 + t] = rim
    rgb[y0:y1, x1 - t:x1] = rim
    rgb[y0:y1, mx - 1:mx + 2] = rim
    rgb[my - 1:my + 2, x0:x1] = rim
    for (cx0, cy0, cx1, cy1), color in zip(cells, MOCK_FOOD_COLORS):
        rgb[cy0:cy1, cx0:cx1] = color
        n = (cx1 - cx0) * (cy1 - cy0) // 60  # 食物紋理
        ys = rnd.integers(cy0, cy1, n)
        xs = rnd.integers(cx0, cx1, n)
        rgb[ys, xs] = np.clip(np.array(color) + rnd.integers(-70, 70, (n, 1)), 0, 255)
    rgb = np.clip(rgb.astype(np.int16) + rnd.integers(-6, 7, rgb.shape), 0, 255).astype(np.uint8)

    size = max(24, int(min(w, h) * 0.18))
    marker = _aruco_marker(size)
    if marker is not None:
        margin, inset = size // 7, max(4, int(w * 0.02))
        corners = [(inset, inset), (w - inset - size - 2 * margin, inset),
                   (inset, h - inset - size - 2 * margin), (w - inset - size - 2 * margin, h - inset - size - 2 * margin)]
        for marker_id, (x, y) in enumerate(corners):
            rgb[y:y + size + 2 * margin, x:x + size + 2 * margin] = 255  # 白邊 (偵測需要安靜區)
            m = marker(marker_id)
            rgb[y + margin:y + margin + size, x + margin:x + margin + size] = m[:, :, None]
    return rgb


def render_mock_depth_mm(np, w: int, h: int):
    """同一個構圖的深度 (mm,float,沒有雜訊) 與「量不到」的遮罩 (餐盒外框邊緣)。"""
    depth = np.full((h, w), MOCK_PLANE_MM, dtype=np.float64)
    (x0, y0, x1, y1, _, _), cells = _mock_layout(w, h)
    depth[y0:y1, x0:x1] = MOCK_PLANE_MM - MOCK_RIM_MM
    for (cx0, cy0, cx1, cy1), food_h in zip(cells, MOCK_FOOD_HEIGHTS_MM):
        cy, cx = np.mgrid[cy0:cy1, cx0:cx1]
        dome = 1.0 - ((cx - (cx0 + cx1) / 2) / ((cx1 - cx0) / 2)) ** 2 * 0.5 \
            - ((cy - (cy0 + cy1) / 2) / ((cy1 - cy0) / 2)) ** 2 * 0.5
        depth[cy0:cy1, cx0:cx1] = MOCK_PLANE_MM - MOCK_FLOOR_MM - food_h * dome
    holes = np.zeros((h, w), dtype=bool)  # 真相機在物體邊緣會有洞 (0)
    holes[max(0, y0 - 2):y0 + 2, x0:x1] = True
    holes[y1 - 2:y1 + 2, x0:x1] = True
    holes[y0:y1, max(0, x0 - 2):x0 + 2] = True
    holes[y0:y1, x1 - 2:x1 + 2] = True
    return depth, holes


class MockSession:
    """沒有相機時的合成串流,介面與 RealSession 相同;每組深度有不同的雜訊與隨機缺值。"""

    mock = True

    def __init__(self, args, settings: dict, live: bool = False):
        np = self.np = _import_np()
        self.live = live  # 預覽:照 30 fps 的節奏出影格
        self.rnd = np.random.default_rng(7)
        scale = settings.get("depth_units")
        self.depth_scale = float(scale) if _is_number(scale) and scale > 0 else DEFAULT_SETTINGS["depth_units"]
        self.info = {"serial": MOCK_SERIAL, "name": MOCK_NAME, "firmware": None, "usb_type": None,
                     "product_line": "D400", "product_id": None}
        # 模擬相機「全部都支援」:設定檔的值就是套用的值
        self.applied = {
            "preset": settings.get("preset"), "depth_units": self.depth_scale,
            "emitter_enabled": bool(settings.get("emitter_enabled")),
            "color_auto_exposure": bool(settings.get("color_auto_exposure")),
            "color_exposure": settings.get("color_exposure"), "color_gain": settings.get("color_gain"),
            "color_auto_white_balance": bool(settings.get("color_auto_white_balance")),
            "color_white_balance": settings.get("color_white_balance"),
            "disparity_shift": settings.get("disparity_shift"),
            "advanced_preset_file": settings.get("advanced_preset_file"),
        }
        cw, ch, dw, dh = args.width, args.height, args.depth_width, args.depth_height
        self.rgb = render_mock_color(np, cw, ch)
        self.depth_mm, self.holes = render_mock_depth_mm(np, dw, dh)
        # 近似 D435:深度 87° / 彩色 69° 水平視角
        self.depth_info = {"width": dw, "height": dh, "fps": 30, "depth_scale_m": self.depth_scale,
                           "intrinsics": {"fx": round(dw * 0.5013, 2), "fy": round(dw * 0.5013, 2),
                                          "ppx": dw / 2, "ppy": dh / 2, "model": "brown_conrady",
                                          "coeffs": [0.0] * 5}}
        self.color_info = {"width": cw, "height": ch, "fps": 30,
                           "intrinsics": {"fx": round(cw * 0.7096, 2), "fy": round(cw * 0.7096, 2),
                                          "ppx": cw / 2, "ppy": ch / 2, "model": "inverse_brown_conrady",
                                          "coeffs": [0.0] * 5}}
        self.extrinsics = {"rotation": [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0],
                           "translation_m": [0.0148, 0.0, 0.0]}

    def grab(self, timeout_s: float):
        np = self.np
        if self.live:
            time.sleep(1.0 / 30)
        mm = self.depth_mm + self.rnd.normal(0.0, 1.5, self.depth_mm.shape)
        raw = np.clip(np.rint(mm / (self.depth_scale * 1000.0)), 0, 65535).astype(np.uint16)
        raw[self.holes] = 0
        raw[self.rnd.random(raw.shape) < 0.01] = 0  # 每張隨機 1% 量不到
        return self.rgb, raw, None

    def preview_rgb(self, frame, max_width: int):
        # 每張加一點雜訊,畫面看得出是活的 (在縮小後的影格上加,省 CPU)
        np = self.np
        small = downscale(frame[0], max_width)
        noise = self.rnd.integers(-8, 9, small.shape)
        return np.clip(small.astype(np.int16) + noise, 0, 255).astype(np.uint8)

    def ready(self) -> dict:
        return {**self.info, "mock": True, "librealsense": None, "bridge_version": BRIDGE_VERSION,
                "width": self.color_info["width"], "height": self.color_info["height"], "fps": 30,
                "depth_width": self.depth_info["width"], "depth_height": self.depth_info["height"]}

    def meta(self, depth, frames_requested: int, frames_merged: int) -> dict:
        return build_meta(self.np, mock=True, librealsense=None, info=self.info, applied=self.applied,
                          depth_info=self.depth_info, color_info=self.color_info,
                          depth_to_color=self.extrinsics, depth=depth, frames_requested=frames_requested,
                          frames_merged=frames_merged, captured_at=local_iso_now())

    def stop(self) -> None:
        pass


def open_session(args, live: bool = False):
    settings = load_settings()
    return MockSession(args, settings, live=live) if args.mock else RealSession(args, settings)


# ---------------------------------------------------------------- 拍攝 (--once / 預覽共用)
def collect_frames(session, n: int, deadline: float, first=None):
    """從串流收 n 組新的影格 → (最後一張彩色, 深度清單)。

    first:預覽時剛拿到的那組 (算第一組)。逾時時至少要有一半 (向上取整) 才算成功。
    """
    np = session.np
    depths: list = []
    last = None
    if first is not None:
        last = first
        depths.append(np.array(first[1], dtype=np.uint16, copy=True))
    error: Exception | None = None
    while len(depths) < n:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        try:
            frame = session.grab(min(remaining, 5.0))
        except Exception as e:  # noqa: BLE001
            error = e
            continue
        last = frame
        depths.append(np.array(frame[1], dtype=np.uint16, copy=True))
    need = max(1, -(-n // 2))
    if len(depths) < need:
        raise CaptureError(f"等待影格逾時:只收到 {len(depths)}/{n} 組" + (f" ({error})" if error else ""))
    if len(depths) < n:
        log(f"逾時:只收到 {len(depths)}/{n} 組,用收到的合併")
    return np.array(last[0], copy=True), depths


def marker_depths(np, rgb, depth, meta: dict) -> list | None:
    """拍到的 ArUco 標記 (ID 0～3) 各自的影像位置與深度 → [{"id", "center_px", "depth_m", "points"}]。

    標記貼在秤盤平面上、不會被便當蓋住,所以每次拍攝都看得到「平面現在在哪」。App 拿來和上次空秤校正
    時的值比 (相機或秤盤被動過、換了秤盤 → 差很多 → 要重新校正)。只給機台自己用,不上傳;
    世界座標仍由 server 算。OpenCV 沒有 aruco 模組時回傳 None,沒看到的標記不在清單裡。
    深度圖沒有對齊彩色,所以先把深度點投到彩色影像,再取落在標記範圍內的點的中位數。
    """
    try:
        import cv2

        aruco = cv2.aruco
        dictionary = _aruco_dictionary(aruco)
        gray = cv2.cvtColor(rgb, cv2.COLOR_RGB2GRAY)
        if hasattr(aruco, "ArucoDetector"):
            corners, ids, _ = aruco.ArucoDetector(dictionary, aruco.DetectorParameters()).detectMarkers(gray)
        else:
            corners, ids, _ = aruco.detectMarkers(gray, dictionary, parameters=aruco.DetectorParameters_create())
    except (ImportError, AttributeError):
        return None
    if ids is None:
        return []
    di, ci, d2c = meta["depth"]["intrinsics"], meta["color"]["intrinsics"], meta["depth_to_color"]
    v, u = np.nonzero(depth)
    z = depth[v, u].astype(np.float64) * meta["depth"]["depth_scale_m"]
    pd = np.stack([(u - di["ppx"]) / di["fx"] * z, (v - di["ppy"]) / di["fy"] * z, z], axis=1)
    rot = np.array(d2c["rotation"], dtype=np.float64).reshape(3, 3).T  # librealsense 是 column-major
    pc = pd @ rot.T + np.array(d2c["translation_m"], dtype=np.float64)
    ok = pc[:, 2] > 0
    pc = pc[ok]
    uc = ci["fx"] * pc[:, 0] / pc[:, 2] + ci["ppx"]
    vc = ci["fy"] * pc[:, 1] / pc[:, 2] + ci["ppy"]
    out = []
    for quad, marker_id in sorted(zip(corners, ids.ravel()), key=lambda t: int(t[1])):
        if not 0 <= int(marker_id) <= 3:
            continue
        q = quad.reshape(4, 2).astype(np.float64)
        cx, cy = q.mean(axis=0)
        radius = 0.4 * float(np.mean(np.linalg.norm(q - np.roll(q, 1, axis=0), axis=1)))  # 邊長的 0.4 倍
        near = (uc - cx) ** 2 + (vc - cy) ** 2 <= radius ** 2
        count = int(np.count_nonzero(near))
        out.append({
            "id": int(marker_id),
            "center_px": [round(float(cx), 1), round(float(cy), 1)],
            "depth_m": round(float(np.median(pc[near, 2])), 5) if count >= 20 else None,
            "points": count,
        })
    return out


def take_capture(session, n: int, deadline: float, first=None):
    rgb, depths = collect_frames(session, n, deadline, first)
    depth = merge_depth_frames(depths)
    meta = session.meta(depth, n, len(depths))
    try:
        meta["markers"] = marker_depths(session.np, rgb, depth, meta)
    except Exception as e:  # noqa: BLE001 - 這只是機台自己的檢查用資料,算不出來不能讓拍攝失敗
        log(f"計算 ArUco 標記深度失敗 ({e}),略過")
        meta["markers"] = None
    return rgb, depth, meta


def capture_once(args, color_path: Path, depth_path: Path, meta_path: Path) -> int:
    try:
        session = open_session(args)
    except NoDevice as e:
        log(str(e))
        return EXIT_NO_DEVICE
    except Exception as e:  # noqa: BLE001
        log(f"無法開啟相機:{e}")
        return EXIT_CAPTURE
    try:
        deadline = time.monotonic() + effective_timeout(args.timeout, args.frames)
        # 暖機:自動曝光 / 剛套用的設定需要幾張才穩定 (模擬相機不需要)
        for _ in range(0 if session.mock else args.warmup):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise CaptureError("等待影格逾時 (暖機中)")
            try:
                session.grab(min(remaining, 5.0))
            except RuntimeError as e:
                if deadline - time.monotonic() <= 0:
                    raise CaptureError(f"等待影格逾時 (暖機中):{e}") from e
        rgb, depth, meta = take_capture(session, args.frames, deadline)
    except Exception as e:  # noqa: BLE001
        log(f"擷取失敗:{e}")
        return EXIT_CAPTURE
    finally:
        session.stop()
    try:
        write_outputs(session.np, rgb, depth, meta, color_path, depth_path, meta_path)
    except (OSError, RuntimeError) as e:
        log(f"寫檔失敗:{e}")
        return EXIT_CAPTURE
    print(json.dumps(summary(meta)))
    return 0


# ---------------------------------------------------------------- 預覽 (真相機 / 模擬共用)
class _Sender:
    """stdout 的二進位訊息:「<kind> <bytes>\n」+ 內容。"""

    def __init__(self):
        self._out = sys.stdout.buffer
        self._lock = threading.Lock()

    def __call__(self, kind: str, payload: bytes) -> None:
        with self._lock:
            self._out.write(f"{kind} {len(payload)}\n".encode("ascii"))
            self._out.write(payload)
            self._out.flush()


def _read_commands(q: "queue.Queue") -> None:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            q.put(json.loads(line))
        except ValueError:
            log(f"指令不是 JSON:{line!r}")
    q.put(None)  # stdin 關了 (App 結束) → 離開


def _parse_capture(cmd: dict) -> tuple[Path, Path, Path, int]:
    color = cmd.get("color") or cmd.get("rgb")  # 舊鍵 rgb 視同 color
    depth, meta = cmd.get("depth"), cmd.get("meta")
    if not (color and depth and meta):
        raise ValueError("拍照指令缺少 color / depth / meta")
    frames = cmd.get("frames", 1)
    if isinstance(frames, bool) or not isinstance(frames, int) or not 1 <= frames <= MAX_FRAMES:
        raise ValueError(f"frames 要是 1–{MAX_FRAMES} 的整數:{frames!r}")
    return Path(color), Path(depth), Path(meta), frames


def preview_loop(args, session) -> int:
    """串流一直開著:stdout 送預覽影格與 ArUco,stdin 收到 capture 時用接下來的 N 組影格拍一張。"""
    np = session.np
    send = _Sender()
    commands: "queue.Queue" = queue.Queue()
    threading.Thread(target=_read_commands, args=(commands,), daemon=True).start()
    detect = aruco_detector()
    if detect is None:
        log("OpenCV 沒有 aruco 模組,不送 aruco 訊息")
    interval = 1.0 / max(1, args.preview_fps)
    next_frame = next_aruco = 0.0
    failures = 0
    try:
        send("ready", json.dumps(session.ready(), ensure_ascii=False).encode("utf-8"))
        while True:
            try:
                frame = session.grab(2.0)
                failures = 0
            except Exception as e:  # noqa: BLE001
                failures += 1
                if failures >= 3:
                    log(f"串流中斷:{e}")
                    send("error", "相機沒有回應".encode("utf-8"))
                    return EXIT_CAPTURE
                continue

            while True:
                try:
                    cmd = commands.get_nowait()
                except queue.Empty:
                    break
                if cmd is None or (isinstance(cmd, dict) and cmd.get("cmd") == "quit"):
                    return 0
                if not isinstance(cmd, dict) or cmd.get("cmd") != "capture":
                    log(f"不認識的指令:{cmd}")
                    continue
                try:
                    color_path, depth_path, meta_path, n = _parse_capture(cmd)
                    deadline = time.monotonic() + effective_timeout(args.timeout, n)
                    rgb, depth, meta = take_capture(session, n, deadline, first=frame)
                    write_outputs(np, rgb, depth, meta, color_path, depth_path, meta_path)
                    send("captured", json.dumps(summary(meta)).encode("utf-8"))
                except Exception as e:  # noqa: BLE001
                    log(f"擷取失敗:{e}")
                    send("error", f"擷取失敗:{e}".encode("utf-8"))
                frame = None  # 拍照用掉了;下一輪重新取影格
                break

            if frame is None:
                continue
            now = time.monotonic()
            if now >= next_frame:
                next_frame = now + interval
                small = session.preview_rgb(frame, args.preview_width)
                send("frame", encode_jpeg(np, small))
                if detect is not None and now >= next_aruco:
                    next_aruco = now + ARUCO_INTERVAL_S
                    try:
                        ids = detect(small)
                        send("aruco", json.dumps({"ids": ids, "count": len(ids)}).encode("utf-8"))
                    except BrokenPipeError:
                        raise
                    except Exception as e:  # noqa: BLE001
                        log(f"ArUco 偵測失敗:{e}")
    except BrokenPipeError:
        return 0  # App 已關掉 stdout


def run_preview(args) -> int:
    try:
        session = open_session(args, live=True)
    except NoDevice as e:
        log(str(e))
        return EXIT_NO_DEVICE
    except Exception as e:  # noqa: BLE001
        log(f"無法開啟相機:{e}")
        return EXIT_CAPTURE
    try:
        return preview_loop(args, session)
    finally:
        session.stop()


# ---------------------------------------------------------------- main
class _ArgParser(argparse.ArgumentParser):
    def error(self, message):  # argparse 預設結束碼 2 會跟「找不到相機」撞在一起
        self.print_usage(sys.stderr)
        log(f"參數錯誤:{message}")
        sys.exit(EXIT_USAGE)


def main(argv: list[str] | None = None) -> int:
    ap = _ArgParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--probe", action="store_true", help="偵測相機並印出 JSON")
    mode.add_argument("--once", nargs=3, metavar=("COLOR", "DEPTH", "META"), help="拍一張 RGB-D 寫到三個檔案")
    mode.add_argument("--preview", action="store_true", help="即時預覽:stdout 送影格,stdin 收拍照指令")
    mode.add_argument("--write-default-settings", action="store_true", help="寫出預設相機設定檔 (已存在不覆蓋)")
    ap.add_argument("--width", type=int, default=1280, help="彩色寬度")
    ap.add_argument("--height", type=int, default=720, help="彩色高度")
    ap.add_argument("--depth-width", type=int, default=848, help="深度寬度")
    ap.add_argument("--depth-height", type=int, default=480, help="深度高度")
    ap.add_argument("--frames", type=int, default=1, help="連拍張數,深度取每個像素有效值的中位數")
    ap.add_argument("--warmup", type=int, default=15, help="丟掉的暖機影格數 (自動曝光收斂)")
    ap.add_argument("--serial", help="指定相機序號 (接多台時)")
    ap.add_argument("--timeout", type=float, default=10.0, help="等待影格的總秒數 (--frames > 1 時自動延長)")
    ap.add_argument("--mock", action="store_true", help="不用相機,輸出合成 RGB-D")
    ap.add_argument("--preview-fps", type=int, default=10, help="預覽影格每秒張數")
    ap.add_argument("--preview-width", type=int, default=640, help="預覽影格寬度 (整數倍縮小)")
    args = ap.parse_args(argv)

    if args.write_default_settings:
        write_default_settings()
        return 0
    if (args.width, args.height) not in COLOR_SUPPORTED:
        log(f"彩色解析度 {args.width}x{args.height} 不在支援清單 {sorted(COLOR_SUPPORTED)}")
        return EXIT_USAGE
    if (args.depth_width, args.depth_height) not in DEPTH_SUPPORTED:
        log(f"深度解析度 {args.depth_width}x{args.depth_height} 不在支援清單 {sorted(DEPTH_SUPPORTED)}")
        return EXIT_USAGE
    if not 1 <= args.frames <= MAX_FRAMES:
        log(f"--frames 要在 1–{MAX_FRAMES} 之間")
        return EXIT_USAGE
    if not args.timeout > 0:
        log("--timeout 要大於 0")
        return EXIT_USAGE
    args.warmup = max(0, args.warmup)

    if args.probe:
        if args.mock:
            print(json.dumps({"found": True, "bridge_version": BRIDGE_VERSION, "librealsense": None,
                              "serial": MOCK_SERIAL, "name": MOCK_NAME, "firmware": None, "usb_type": None,
                              "product_line": "D400", "mock": True, "devices": []}))
            return 0
        return probe(args)

    if args.preview:
        return run_preview(args)

    color_path, depth_path, meta_path = (Path(p) for p in args.once)
    return capture_once(args, color_path, depth_path, meta_path)


if __name__ == "__main__":
    sys.exit(main())
