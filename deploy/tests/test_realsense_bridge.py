"""deploy/realsense_bridge.py 的單元測試 (不需要接相機,用 --mock 與假的感測器物件)。

執行 (需要 numpy 與含 aruco 的 OpenCV;機台上是 python3-numpy / python3-opencv):
  python3 -m unittest discover -s deploy/tests -v
"""
from __future__ import annotations

import io
import json
import os
import queue
import re
import subprocess
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stdout
from datetime import datetime
from pathlib import Path
from unittest import mock

DEPLOY = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(DEPLOY))

import cv2  # noqa: E402
import numpy as np  # noqa: E402

import realsense_bridge as rb  # noqa: E402
import realsense_tool as rt  # noqa: E402

BRIDGE = DEPLOY / "realsense_bridge.py"
TZ_RE = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}[+-]\d\d:\d\d$")
HAS_ARUCO = hasattr(cv2, "aruco")


def clean_env(config_home: str) -> dict:
    """子程序 / main() 用的環境:設定都放在暫存資料夾,不碰真的 ~/.config/spoonfull。"""
    env = {k: v for k, v in os.environ.items() if k != "SPOONFULL_CAMERA_SETTINGS"}
    env["XDG_CONFIG_HOME"] = config_home
    return env


def run_main(argv: list[str]) -> tuple[int, str]:
    out = io.StringIO()
    with redirect_stdout(out), mock.patch("sys.stderr", new=io.StringIO()):
        code = rb.main(argv)
    return code, out.getvalue()


class TempConfigTest(unittest.TestCase):
    """每個測試一個空的 XDG_CONFIG_HOME。"""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.config = self.root / "config"
        self.spoonfull = self.config / "spoonfull"
        patcher = mock.patch.dict(os.environ, clean_env(str(self.config)), clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self._tmp.cleanup)


# ---------------------------------------------------------------- 中位數合併
class MergeDepthFramesTest(unittest.TestCase):
    def test_single_frame_is_returned_unchanged(self):
        f = np.array([[0, 1234], [65535, 7]], dtype=np.uint16)
        out = rb.merge_depth_frames([f])
        self.assertEqual(out.dtype, np.uint16)
        np.testing.assert_array_equal(out, f)

    def test_median_uses_only_valid_samples(self):
        frames = [np.array([[0, 5, 1000]], np.uint16),
                  np.array([[10, 7, 1002]], np.uint16),
                  np.array([[20, 100, 0]], np.uint16)]
        out = rb.merge_depth_frames(frames)
        # 像素 0:有效 (10, 20) → 15;像素 1:(5, 7, 100) → 7;像素 2:(1000, 1002) → 1001
        np.testing.assert_array_equal(out, np.array([[15, 7, 1001]], np.uint16))

    def test_pixels_with_fewer_than_half_valid_samples_become_zero(self):
        frames = [np.array([[0, 0, 0]], np.uint16),
                  np.array([[0, 0, 40]], np.uint16),
                  np.array([[0, 30, 50]], np.uint16)]
        out = rb.merge_depth_frames(frames)
        # N=3:要至少 1.5 個有效 → 只有 1 個有效的像素填 0;全部 0 也是 0
        np.testing.assert_array_equal(out, np.array([[0, 0, 45]], np.uint16))

    def test_exactly_half_valid_is_kept(self):
        frames = [np.array([[0]], np.uint16), np.array([[0]], np.uint16),
                  np.array([[10]], np.uint16), np.array([[20]], np.uint16)]
        np.testing.assert_array_equal(rb.merge_depth_frames(frames), np.array([[15]], np.uint16))

    def test_rejects_empty_and_mismatched_frames(self):
        with self.assertRaises(ValueError):
            rb.merge_depth_frames([])
        with self.assertRaises(ValueError):
            rb.merge_depth_frames([np.zeros((2, 2), np.uint16), np.zeros((2, 3), np.uint16)])


# ---------------------------------------------------------------- 相機設定檔
class SettingsTest(TempConfigTest):
    def test_default_path_follows_xdg_config_home(self):
        self.assertEqual(rb.settings_path(), self.spoonfull / "camera_settings.json")

    def test_env_overrides_path(self):
        other = self.root / "elsewhere.json"
        with mock.patch.dict(os.environ, {"SPOONFULL_CAMERA_SETTINGS": str(other)}):
            self.assertEqual(rb.settings_path(), other)

    def test_missing_file_gives_spec_defaults(self):
        self.assertEqual(rb.load_settings(self.root / "nope.json"), {
            "preset": "high_accuracy", "depth_units": 0.0001, "emitter_enabled": True,
            "color_auto_exposure": False, "color_exposure": 166, "color_gain": 64,
            "color_auto_white_balance": False, "color_white_balance": 4600,
            "disparity_shift": 0, "advanced_preset_file": None,
        })

    def test_file_values_override_defaults(self):
        p = self.root / "s.json"
        p.write_text(json.dumps({"color_exposure": 200, "disparity_shift": 10}))
        s = rb.load_settings(p)
        self.assertEqual(s["color_exposure"], 200)
        self.assertEqual(s["disparity_shift"], 10)
        self.assertEqual(s["preset"], "high_accuracy")

    def test_broken_file_falls_back_to_defaults(self):
        p = self.root / "s.json"
        p.write_text("{not json")
        with mock.patch("sys.stderr", new=io.StringIO()):
            self.assertEqual(rb.load_settings(p), rb.DEFAULT_SETTINGS)

    def test_write_default_settings_creates_file(self):
        code, _ = run_main(["--write-default-settings"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads((self.spoonfull / "camera_settings.json").read_text()), rb.DEFAULT_SETTINGS)

    def test_write_default_settings_never_overwrites(self):
        p = self.spoonfull / "camera_settings.json"
        p.parent.mkdir(parents=True)
        p.write_text('{"color_exposure": 300}')
        code, _ = run_main(["--write-default-settings"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(p.read_text()), {"color_exposure": 300})


class FakeSensor:
    """有 supports / get_option / set_option 的假感測器;calls 記錄套用順序。"""

    def __init__(self, calls: list, values: dict, unsupported=()):
        self.calls = calls
        self.values = dict(values)
        self.unsupported = set(unsupported)

    def supports(self, opt):
        return opt in self.values and opt not in self.unsupported

    def get_option(self, opt):
        return float(self.values[opt])

    def set_option(self, opt, value):
        if not self.supports(opt):
            raise RuntimeError(f"{opt} not supported")
        self.calls.append(f"set {opt}={value:g}")
        self.values[opt] = value


class FakePreset:
    high_accuracy = 3
    default = 1

    def __init__(self, v):
        self.v = int(v)

    def __str__(self):
        return {3: "rs400_visual_preset.high_accuracy", 1: "rs400_visual_preset.default"}.get(self.v, "custom")


class FakeAdvanced:
    def __init__(self, calls, enabled=True):
        self.calls = calls
        self.enabled = enabled
        self.table = mock.Mock(disparityShift=0)

    def is_enabled(self):
        return self.enabled

    def load_json(self, text):
        self.calls.append("load_json")

    def get_depth_table(self):
        return self.table

    def set_depth_table(self, t):
        self.calls.append(f"set_depth_table shift={t.disparityShift}")
        self.table = t


FAKE_RS = mock.Mock()
FAKE_RS.rs400_visual_preset = FakePreset
for _name in ("visual_preset", "depth_units", "emitter_enabled", "enable_auto_exposure", "exposure", "gain",
              "enable_auto_white_balance", "white_balance"):
    setattr(FAKE_RS.option, _name, _name)


def depth_values():
    return {"visual_preset": 1, "depth_units": 0.001, "emitter_enabled": 0}


def color_values():
    return {"enable_auto_exposure": 1, "exposure": 156, "gain": 64,
            "enable_auto_white_balance": 1, "white_balance": 4000}


class ApplySettingsTest(TempConfigTest):
    def test_applies_in_spec_order_and_records_values(self):
        calls: list[str] = []
        preset = self.root / "viewer.json"
        preset.write_text("{}")
        settings = {**rb.DEFAULT_SETTINGS, "advanced_preset_file": str(preset), "disparity_shift": 25}
        with mock.patch("sys.stderr", new=io.StringIO()):
            applied = rb.apply_settings(FAKE_RS, FakeSensor(calls, depth_values()),
                                        FakeSensor(calls, color_values()), FakeAdvanced(calls), settings)
        self.assertEqual(calls, [
            "load_json",
            "set visual_preset=3",
            "set depth_units=0.0001",
            "set emitter_enabled=1",
            "set enable_auto_exposure=0",
            "set exposure=166",
            "set gain=64",
            "set enable_auto_white_balance=0",
            "set white_balance=4600",
            "set_depth_table shift=25",
        ])
        self.assertEqual(applied["preset"], "high_accuracy")
        self.assertEqual(applied["depth_units"], 0.0001)
        self.assertIs(applied["emitter_enabled"], True)
        self.assertIs(applied["color_auto_exposure"], False)
        self.assertEqual(applied["color_exposure"], 166)
        self.assertEqual(applied["color_white_balance"], 4600)
        self.assertEqual(applied["disparity_shift"], 25)
        self.assertEqual(applied["advanced_preset_file"], str(preset))

    def test_unsupported_options_are_skipped_logged_and_report_camera_value(self):
        calls: list[str] = []
        err = io.StringIO()
        with mock.patch("sys.stderr", new=err):
            applied = rb.apply_settings(
                FAKE_RS, FakeSensor(calls, depth_values()),
                FakeSensor(calls, color_values(), unsupported={"white_balance", "enable_auto_white_balance"}),
                FakeAdvanced(calls, enabled=False), rb.DEFAULT_SETTINGS)
        self.assertNotIn("set white_balance=4600", calls)
        self.assertIn("white_balance", err.getvalue())
        self.assertIsNone(applied["color_white_balance"])
        self.assertIsNone(applied["disparity_shift"])  # advanced mode 沒開:讀不到也設不了
        self.assertIn("advanced", err.getvalue().lower())
        self.assertEqual(applied["color_exposure"], 166)  # 其他項目照常套用

    def test_no_color_sensor(self):
        with mock.patch("sys.stderr", new=io.StringIO()):
            applied = rb.apply_settings(FAKE_RS, FakeSensor([], depth_values()), None, None, rb.DEFAULT_SETTINGS)
        self.assertIsNone(applied["color_exposure"])
        self.assertEqual(applied["preset"], "high_accuracy")


# ---------------------------------------------------------------- 校正紀錄 / OpenCV 內參
def write_lines(path: Path, rows: list) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join((r if isinstance(r, str) else json.dumps(r)) + "\n" for r in rows))


class HealthLookupTest(TempConfigTest):
    def test_latest_health_check_for_same_serial(self):
        write_lines(self.spoonfull / "calibration_log.jsonl", [
            {"at": "2026-11-09T09:00:00+08:00", "item": "health_check", "camera_serial": "A",
             "result": {"value": 0.30}, "operator": ""},
            {"at": "2026-11-10T09:00:00+08:00", "item": "health_check", "camera_serial": "A",
             "result": {"value": 0.12}, "operator": ""},
            {"at": "2026-11-11T09:00:00+08:00", "item": "health_check", "camera_serial": "B",
             "result": {"value": 0.50}, "operator": ""},
            {"at": "2026-11-12T09:00:00+08:00", "item": "on_chip", "camera_serial": "A",
             "result": {"health_after": 0.05, "written": True}, "operator": ""},
            "not json at all",
        ])
        self.assertEqual(rb.read_health_check("A"), {"value": 0.12, "checked_at": "2026-11-10"})
        self.assertEqual(rb.read_health_check("B"), {"value": 0.50, "checked_at": "2026-11-11"})
        self.assertIsNone(rb.read_health_check("C"))

    def test_missing_log_gives_none(self):
        self.assertIsNone(rb.read_health_check("A"))

    def test_reads_what_realsense_tool_writes(self):
        rt.append_calibration_log("health_check", "A", {"value": -0.08},
                                  path=self.spoonfull / "calibration_log.jsonl")
        hc = rb.read_health_check("A")
        self.assertEqual(hc["value"], -0.08)
        self.assertRegex(hc["checked_at"], r"^\d{4}-\d\d-\d\d$")


def tool_rgb_record(serial="A", size=(1280, 720)) -> dict:
    """用 realsense_tool 自己的 build_rgb_record 產生,確保兩邊格式一致。"""
    k = np.array([[906.8, 0, 639.7], [0, 906.2, 361.1], [0, 0, 1]])
    err_sdk = {"all": 0.9, "center": 0.5, "edge": 1.1, "n_center": 10, "n_edge": 20}
    err_cv = {"all": 0.21, "center": 0.18, "edge": 0.25, "n_center": 10, "n_edge": 20}
    return rt.build_rgb_record(serial, size, k, [0.11, -0.23, 0.0004, -0.0002, 0.09], err_sdk, err_cv,
                               20, 30.0, 22.0, when=datetime(2026, 11, 10, 15, 30, 0))


class OpencvIntrinsicsLookupTest(TempConfigTest):
    def _write(self, rec):
        p = self.spoonfull / "rgb_intrinsics.json"
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(rec))

    def test_matching_serial_and_resolution(self):
        self._write(tool_rgb_record())
        self.assertEqual(rb.read_opencv_intrinsics("A", 1280, 720), {
            "camera_matrix": [906.8, 0.0, 639.7, 0.0, 906.2, 361.1, 0.0, 0.0, 1.0],
            "dist_coeffs": [0.11, -0.23, 0.0004, -0.0002, 0.09],
            "rms_px": 0.21,
            "calibrated_at": "2026-11-10",
        })

    def test_other_serial_gives_none(self):
        self._write(tool_rgb_record(serial="B"))
        self.assertIsNone(rb.read_opencv_intrinsics("A", 1280, 720))

    def test_other_resolution_gives_none(self):
        self._write(tool_rgb_record(size=(640, 480)))
        self.assertIsNone(rb.read_opencv_intrinsics("A", 1280, 720))

    def test_missing_or_broken_file_gives_none(self):
        self.assertIsNone(rb.read_opencv_intrinsics("A", 1280, 720))
        self._write({"serial": "A", "resolution": {"width": 1280, "height": 720}, "camera_matrix": [1, 2]})
        with mock.patch("sys.stderr", new=io.StringIO()):
            self.assertIsNone(rb.read_opencv_intrinsics("A", 1280, 720))


# ---------------------------------------------------------------- --mock --once 輸出格式
SPEC_TOP_KEYS = {"format", "bridge_version", "librealsense", "mock", "camera", "depth", "color",
                 "depth_to_color", "captured_at", "stats", "markers"}
SPEC_CAMERA_KEYS = {"model", "name", "serial", "firmware", "usb_type", "preset", "disparity_shift",
                    "emitter_enabled", "color_auto_exposure", "color_exposure", "color_white_balance",
                    "advanced_preset_file", "health_check"}
SPEC_DEPTH_KEYS = {"width", "height", "fps", "depth_scale_m", "frames_requested", "frames_merged", "merge",
                   "intrinsics"}
SPEC_COLOR_KEYS = {"width", "height", "fps", "intrinsics", "opencv_intrinsics"}
INTR_KEYS = {"fx", "fy", "ppx", "ppy", "model", "coeffs"}


class MockOnceTest(TempConfigTest):
    def _capture(self, *extra):
        c, d, m = self.root / "out" / "c.png", self.root / "out" / "d.png", self.root / "out" / "m.json"
        code, out = run_main(["--mock", "--once", str(c), str(d), str(m), *extra])
        self.assertEqual(code, 0)
        return c, d, json.loads(m.read_text()), json.loads(out)

    def test_color_png_is_lossless_1280x720_rgb(self):
        c, _, _, _ = self._capture()
        self.assertEqual(c.read_bytes()[:8], b"\x89PNG\r\n\x1a\n")
        img = cv2.imread(str(c), cv2.IMREAD_UNCHANGED)
        self.assertEqual(img.shape, (720, 1280, 3))
        self.assertEqual(img.dtype, np.uint8)

    def test_depth_png_is_raw_848x480_uint16_with_plane_at_400mm(self):
        _, d, meta, _ = self._capture()
        depth = cv2.imread(str(d), cv2.IMREAD_UNCHANGED)
        self.assertEqual(depth.shape, (480, 848))
        self.assertEqual(depth.dtype, np.uint16)
        corner = depth[5:60, 5:80]
        self.assertAlmostEqual(float(np.median(corner[corner > 0])) * meta["depth"]["depth_scale_m"], 0.400,
                               delta=0.003)
        self.assertGreater(int(np.count_nonzero(depth == 0)), 0)  # 餐盒邊緣有洞
        self.assertLess(int(depth[depth > 0].min()), 3900)  # 食物 / 餐盒比秤盤高

    def test_meta_has_spec_layout(self):
        _, _, meta, summary = self._capture()
        self.assertEqual(set(meta), SPEC_TOP_KEYS)
        self.assertEqual(meta["format"], "spoonfull-rgbd/2")
        self.assertEqual(meta["bridge_version"], "0.2.0")
        self.assertIs(meta["mock"], True)
        self.assertTrue(SPEC_CAMERA_KEYS <= set(meta["camera"]), SPEC_CAMERA_KEYS - set(meta["camera"]))
        self.assertTrue(SPEC_DEPTH_KEYS <= set(meta["depth"]))
        self.assertTrue(SPEC_COLOR_KEYS <= set(meta["color"]))
        self.assertEqual(set(meta["depth"]["intrinsics"]), INTR_KEYS)
        self.assertEqual(set(meta["color"]["intrinsics"]), INTR_KEYS)
        self.assertEqual((meta["depth"]["width"], meta["depth"]["height"]), (848, 480))
        self.assertEqual((meta["color"]["width"], meta["color"]["height"]), (1280, 720))
        self.assertEqual(meta["depth"]["depth_scale_m"], 0.0001)
        self.assertEqual(meta["depth"]["merge"], "median_valid")
        self.assertEqual(len(meta["depth_to_color"]["rotation"]), 9)
        self.assertEqual(len(meta["depth_to_color"]["translation_m"]), 3)
        self.assertRegex(meta["captured_at"], TZ_RE)
        self.assertEqual(set(meta["stats"]), {"depth_valid_ratio", "center_median_m"})
        self.assertGreater(meta["stats"]["depth_valid_ratio"], 0.9)
        self.assertEqual(meta["camera"]["preset"], "high_accuracy")
        self.assertEqual(meta["camera"]["color_exposure"], 166)
        self.assertIsNone(meta["camera"]["health_check"])
        self.assertIsNone(meta["color"]["opencv_intrinsics"])
        self.assertEqual(summary["frames_merged"], 1)
        self.assertEqual(summary["depth_valid_ratio"], meta["stats"]["depth_valid_ratio"])

    def test_frames_option_merges(self):
        _, _, meta, summary = self._capture("--frames", "5")
        self.assertEqual(meta["depth"]["frames_requested"], 5)
        self.assertEqual(meta["depth"]["frames_merged"], 5)
        self.assertEqual(summary["frames_merged"], 5)

    def test_settings_file_values_are_recorded(self):
        p = self.spoonfull / "camera_settings.json"
        p.parent.mkdir(parents=True)
        p.write_text(json.dumps({"color_exposure": 200, "disparity_shift": 12}))
        _, _, meta, _ = self._capture()
        self.assertEqual(meta["camera"]["color_exposure"], 200)
        self.assertEqual(meta["camera"]["disparity_shift"], 12)

    def test_health_and_opencv_intrinsics_are_included_for_mock_serial(self):
        write_lines(self.spoonfull / "calibration_log.jsonl", [
            {"at": "2026-11-10T09:00:00+08:00", "item": "health_check", "camera_serial": rb.MOCK_SERIAL,
             "result": {"value": 0.12}, "operator": ""}])
        (self.spoonfull / "rgb_intrinsics.json").write_text(json.dumps(tool_rgb_record(serial=rb.MOCK_SERIAL)))
        _, _, meta, _ = self._capture()
        self.assertEqual(meta["camera"]["health_check"], {"value": 0.12, "checked_at": "2026-11-10"})
        self.assertEqual(meta["color"]["opencv_intrinsics"]["rms_px"], 0.21)

    def test_mock_probe(self):
        code, out = run_main(["--mock", "--probe"])
        self.assertEqual(code, 0)
        self.assertTrue(json.loads(out)["found"])


class FakeIntr:
    def __init__(self, fx, w, h, model):
        self.fx = self.fy = fx
        self.ppx, self.ppy = w / 2, h / 2
        self.width, self.height = w, h
        self.model = model
        self.coeffs = [0.0] * 5


class FakeStreamProfile:
    def __init__(self, kind, w, h, fps):
        self.kind, self.w, self.h, self.f = kind, w, h, fps

    def as_video_stream_profile(self):
        return self

    def width(self):
        return self.w

    def height(self):
        return self.h

    def fps(self):
        return self.f

    def get_intrinsics(self):
        if self.kind == "depth":
            return FakeIntr(425.1, self.w, self.h, "distortion.brown_conrady")
        return FakeIntr(908.3, self.w, self.h, "distortion.inverse_brown_conrady")

    def get_extrinsics_to(self, other):
        return mock.Mock(rotation=[1, 0, 0, 0, 1, 0, 0, 0, 1], translation=[0.0148, 0.0001, 0.0003])


class FakeFrame:
    def __init__(self, data, units=None):
        self.data, self.units = data, units

    def __bool__(self):
        return True

    def get_data(self):
        return self.data

    def get_units(self):
        return self.units


def make_fake_rs(depth_values_seq, fail_after=None):
    """最小的假 pyrealsense2:一台 D435f,wait_for_frames 依序回傳 depth_values_seq 的深度。"""
    rs = mock.Mock()
    rs.option = FAKE_RS.option
    rs.rs400_visual_preset = FakePreset
    rs.stream.depth, rs.stream.color = "depth", "color"
    calls: list[str] = []
    depth_sensor = FakeSensor(calls, depth_values())
    depth_sensor.get_depth_scale = lambda: float(depth_sensor.values["depth_units"])
    color_sensor = FakeSensor(calls, color_values())
    infos = {"serial_number": "123456789012", "name": "Intel RealSense D435F", "firmware_version": "5.16.0.1",
             "usb_type_descriptor": "3.2", "product_line": "D400", "product_id": "0B5C"}
    for k in infos:
        setattr(rs.camera_info, k, k)
    dev = mock.Mock()
    dev.supports = lambda k: k in infos
    dev.get_info = lambda k: infos[k]
    dev.first_depth_sensor.return_value = depth_sensor
    dev.first_color_sensor.return_value = color_sensor
    rs.context.return_value.query_devices.return_value = [dev]
    rs.rs400_advanced_mode.return_value = FakeAdvanced(calls)
    profiles = {"depth": FakeStreamProfile("depth", 848, 480, 30), "color": FakeStreamProfile("color", 1280, 720, 30)}
    profile = mock.Mock()
    profile.get_device.return_value = dev
    profile.get_stream.side_effect = lambda s: profiles[s]
    pipeline = rs.pipeline.return_value
    pipeline.start.return_value = profile
    seq = iter(depth_values_seq)
    count = {"n": 0}

    def wait_for_frames(_ms):
        count["n"] += 1
        if fail_after is not None and count["n"] > fail_after:
            raise RuntimeError("Frame didn't arrive within 5000")
        v = next(seq, depth_values_seq[-1])
        fs = mock.Mock()
        fs.get_color_frame.return_value = FakeFrame(np.full((720, 1280, 3), count["n"] % 256, np.uint8))
        fs.get_depth_frame.return_value = FakeFrame(np.full((480, 848), v, np.uint16),
                                                    units=depth_sensor.get_depth_scale())
        return fs

    pipeline.wait_for_frames.side_effect = wait_for_frames
    rs.calls = calls
    return rs


class RealSessionTest(TempConfigTest):
    """用假的 pyrealsense2 跑真相機的程式路徑 (串流設定、套用設定、內外參、多張合併)。"""

    def _capture(self, rs, *extra):
        c, d, m = self.root / "c.png", self.root / "d.png", self.root / "m.json"
        with mock.patch.object(rb, "_import_rs", return_value=rs), mock.patch.object(rb, "_rs_version",
                                                                                     return_value="2.56.3"):
            code, out = run_main(["--once", str(c), str(d), str(m), "--warmup", "2", *extra])
        return code, out, c, d, m

    def test_once_with_fake_camera(self):
        rs = make_fake_rs([0, 0, 4000, 4002, 0, 4004])  # 2 張暖機丟掉,接著 4000 / 4002 / 0 / 4004
        code, out, c, d, m = self._capture(rs, "--frames", "4")
        self.assertEqual(code, 0)
        meta = json.loads(m.read_text())
        self.assertEqual(set(meta), SPEC_TOP_KEYS)
        self.assertEqual(meta["librealsense"], "2.56.3")
        self.assertIs(meta["mock"], False)
        self.assertEqual(meta["camera"]["model"], "D435F")
        self.assertEqual(meta["camera"]["serial"], "123456789012")
        self.assertEqual(meta["camera"]["usb_type"], "3.2")
        self.assertEqual(meta["camera"]["preset"], "high_accuracy")
        self.assertEqual(meta["depth"]["depth_scale_m"], 0.0001)  # 套用 depth_units 之後才讀
        self.assertEqual(meta["depth"]["intrinsics"]["model"], "brown_conrady")
        self.assertEqual(meta["depth"]["intrinsics"]["fx"], 425.1)
        self.assertEqual(meta["color"]["intrinsics"]["model"], "inverse_brown_conrady")
        self.assertEqual(meta["depth_to_color"], {"rotation": [1, 0, 0, 0, 1, 0, 0, 0, 1],
                                                  "translation_m": [0.0148, 0.0001, 0.0003]})
        self.assertEqual(meta["depth"]["frames_merged"], 4)
        depth = cv2.imread(str(d), cv2.IMREAD_UNCHANGED)
        self.assertEqual(int(depth[0, 0]), 4002)  # 有效 (4000, 4002, 4004) 的中位數
        self.assertEqual(meta["stats"]["center_median_m"], 0.4002)
        self.assertEqual(int(cv2.imread(str(c), cv2.IMREAD_UNCHANGED)[0, 0, 0]), 6)  # 彩色取最後一張
        self.assertEqual(json.loads(out)["frames_merged"], 4)
        self.assertIn("set visual_preset=3", rs.calls)

    def test_timeout_with_partial_frames_uses_what_arrived(self):
        rs = make_fake_rs([4000], fail_after=4)  # 暖機 2 張 + 2 張就斷了
        code, out, _, _, m = self._capture(rs, "--frames", "4", "--timeout", "0.3")
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(m.read_text())["depth"]["frames_merged"], 2)

    def test_timeout_with_too_few_frames_fails(self):
        rs = make_fake_rs([4000], fail_after=3)
        code, _, _, _, m = self._capture(rs, "--frames", "4", "--timeout", "0.3")
        self.assertEqual(code, 3)
        self.assertFalse(m.exists())

    def test_no_device_exits_2(self):
        rs = make_fake_rs([4000])
        rs.context.return_value.query_devices.return_value = []
        self.assertEqual(self._capture(rs)[0], 2)


class CliTest(unittest.TestCase):
    def test_bad_arguments_exit_1(self):
        with mock.patch("sys.stderr", new=io.StringIO()):
            self.assertEqual(run_main(["--mock", "--once", "a.png", "b.png", "c.json", "--width", "123"])[0], 1)
            self.assertEqual(run_main(["--mock", "--once", "a.png", "b.png", "c.json", "--frames", "0"])[0], 1)
            with self.assertRaises(SystemExit) as cm:
                rb.main(["--no-such-flag"])
        self.assertEqual(cm.exception.code, 1)

    def test_timeout_extends_with_frames(self):
        self.assertEqual(rb.effective_timeout(10.0, 1), 10.0)
        self.assertAlmostEqual(rb.effective_timeout(10.0, 30), 16.0)

    def test_local_time_has_offset(self):
        self.assertRegex(rb.local_iso_now(), TZ_RE)


# ---------------------------------------------------------------- --mock --preview (子程序)
class PreviewReader:
    """背景讀 stdout 的「<kind> <bytes>\\n」+ 內容,放進 queue。"""

    def __init__(self, stream):
        self.q: "queue.Queue" = queue.Queue()
        threading.Thread(target=self._run, args=(stream,), daemon=True).start()

    def _run(self, stream):
        while True:
            header = stream.readline()
            if not header:
                self.q.put(None)
                return
            kind, n = header.decode("ascii").split()
            self.q.put((kind, stream.read(int(n))))

    def wait_for(self, kind, timeout=20.0, pred=lambda _: True):
        import time
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            try:
                msg = self.q.get(timeout=max(0.01, end - time.monotonic()))
            except queue.Empty:
                break
            if msg is None:
                raise AssertionError(f"bridge 結束了,沒等到 {kind}")
            if msg[0] == "error":
                raise AssertionError(f"bridge 回報錯誤:{msg[1].decode('utf-8')}")
            if msg[0] == kind and pred(msg[1]):
                return msg[1]
        raise AssertionError(f"{timeout} 秒內沒等到 {kind}")


class MockPreviewTest(unittest.TestCase):
    def test_preview_protocol(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            proc = subprocess.Popen([sys.executable, str(BRIDGE), "--mock", "--preview", "--preview-fps", "10"],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                    env=clean_env(str(tmp / "config")))
            try:
                reader = PreviewReader(proc.stdout)
                ready = json.loads(reader.wait_for("ready"))
                self.assertIs(ready["mock"], True)
                self.assertEqual((ready["width"], ready["height"]), (1280, 720))
                self.assertEqual((ready["depth_width"], ready["depth_height"]), (848, 480))

                frame = reader.wait_for("frame")
                self.assertEqual(frame[:2], b"\xff\xd8")  # JPEG

                if HAS_ARUCO:
                    aruco = json.loads(reader.wait_for("aruco", pred=lambda b: json.loads(b)["count"] == 4))
                    self.assertEqual(sorted(aruco["ids"]), [0, 1, 2, 3])

                c, d, m = tmp / "x.png", tmp / "x_depth.png", tmp / "x_meta.json"
                proc.stdin.write((json.dumps({"cmd": "capture", "color": str(c), "depth": str(d), "meta": str(m),
                                              "frames": 3}) + "\n").encode())
                proc.stdin.flush()
                captured = json.loads(reader.wait_for("captured"))
                self.assertEqual(captured["frames_merged"], 3)
                self.assertGreater(captured["depth_valid_ratio"], 0.9)
                self.assertEqual(cv2.imread(str(c), cv2.IMREAD_UNCHANGED).shape, (720, 1280, 3))
                depth = cv2.imread(str(d), cv2.IMREAD_UNCHANGED)
                self.assertEqual((depth.shape, depth.dtype), ((480, 848), np.uint16))
                meta = json.loads(m.read_text())
                self.assertEqual(meta["format"], "spoonfull-rgbd/2")
                self.assertEqual(meta["depth"]["frames_merged"], 3)

                # 舊鍵 rgb 視同 color;沒給 frames 就是 1
                c2 = tmp / "legacy.png"
                proc.stdin.write((json.dumps({"cmd": "capture", "rgb": str(c2), "depth": str(tmp / "l_d.png"),
                                              "meta": str(tmp / "l.json")}) + "\n").encode())
                proc.stdin.flush()
                self.assertEqual(json.loads(reader.wait_for("captured"))["frames_merged"], 1)
                self.assertTrue(c2.exists())

                proc.stdin.write(b'{"cmd": "quit"}\n')
                proc.stdin.flush()
                self.assertEqual(proc.wait(timeout=10), 0)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
                proc.stdout.close()
                proc.stdin.close()


class SettingsBeforeStreamingTest(unittest.TestCase):
    def test_settings_are_applied_before_the_stream_starts(self):
        # 實機回歸:串流中才套用設定時,preset 會失敗、depth_units 剛改完的影格內容差 10 倍
        order = []
        profile = mock.MagicMock()
        profile.get_device().first_depth_sensor().get_depth_scale.return_value = 0.0001
        args = mock.Mock(serial=None, width=1280, height=720, depth_width=848, depth_height=480)
        with mock.patch.object(rb, "_import_np"), mock.patch.object(rb, "_import_rs"), \
                mock.patch.object(rb, "find_devices", return_value=[mock.Mock()]), \
                mock.patch.object(rb, "describe_device", return_value={"serial": "S1"}), \
                mock.patch.object(rb, "intr_dict", return_value={}), \
                mock.patch.object(rb, "apply_device_settings",
                                  side_effect=lambda *a: order.append("settings") or {}), \
                mock.patch.object(rb, "start_pipeline",
                                  side_effect=lambda *a: order.append("start") or (mock.Mock(), profile)):
            session = rb.RealSession(args, dict(rb.DEFAULT_SETTINGS))
        self.assertEqual(order, ["settings", "start"])
        self.assertEqual(session.depth_scale, 0.0001)


class MarkerDepthTest(unittest.TestCase):
    def test_mock_capture_reports_each_marker_with_its_depth(self):
        with tempfile.TemporaryDirectory() as d:
            paths = [str(Path(d) / n) for n in ("c.png", "d.png", "m.json")]
            self.assertEqual(rb.main(["--mock", "--once", *paths]), 0)
            meta = json.loads(Path(paths[2]).read_text(encoding="utf-8"))
        markers = {m["id"]: m for m in meta["markers"]}
        self.assertEqual(sorted(markers), [0, 1, 2, 3])
        for m in markers.values():
            self.assertEqual(len(m["center_px"]), 2)
            self.assertGreater(m["points"], 100)
            self.assertAlmostEqual(m["depth_m"], 0.4, delta=0.03)  # mock 的秤盤在 400 mm

    def test_markers_with_no_depth_under_them_have_null_depth(self):
        with tempfile.TemporaryDirectory() as d:
            paths = [str(Path(d) / n) for n in ("c.png", "d.png", "m.json")]
            self.assertEqual(rb.main(["--mock", "--once", *paths]), 0)
            meta = json.loads(Path(paths[2]).read_text(encoding="utf-8"))
            import cv2
            rgb = cv2.cvtColor(cv2.imread(paths[0]), cv2.COLOR_BGR2RGB)
        markers = rb.marker_depths(np, rgb, np.zeros((480, 848), dtype=np.uint16), meta)
        self.assertEqual([m["id"] for m in markers], [0, 1, 2, 3])
        self.assertTrue(all(m["depth_m"] is None and m["points"] == 0 for m in markers))


if __name__ == "__main__":
    unittest.main()
