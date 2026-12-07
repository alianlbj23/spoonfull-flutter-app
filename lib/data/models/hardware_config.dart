import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../config/app_constants.dart';
import '../../l10n/l10n.dart';
import 'scale_calibration.dart';

/// 相機來源 (ARCHITECTURE.md §5.1)。機台固定用 Intel RealSense D435f 拍 RGB-D;
/// 桌面開發與測試用「選擇圖片」。
enum CameraSource {
  /// Intel RealSense D435f:經 deploy/realsense_bridge.py 擷取 RGB + 對齊深度圖。
  realsense,

  /// image_picker (Android / iOS 相機;桌面為選擇檔案),開發用。
  picker;

  /// 設定畫面顯示的名稱 (目前的介面語言)。
  String get label => switch (this) {
    CameraSource.realsense => 'RealSense D435f (RGB-D)',
    CameraSource.picker => tr('選擇圖片'),
  };

  /// 舊版設定值 (`auto` / `v4l2` / `nvargus` / `libcamera` / `folder` / `mock`)
  /// 一律轉成 RealSense;沒有存過設定 (null) 時依平台:Linux 機台 → RealSense,
  /// 其他平台 → 選擇圖片。
  static CameraSource parse(String? v) {
    if (v == null) return platformDefault;
    return CameraSource.values.firstWhere(
      (s) => s.name == v,
      orElse: () => CameraSource.realsense,
    );
  }

  static CameraSource get platformDefault => !kIsWeb && Platform.isLinux
      ? CameraSource.realsense
      : CameraSource.picker;
}

class CameraSettings {
  const CameraSettings({
    this.source = CameraSource.realsense,
    this.device = '',
    this.width = AppConstants.captureWidth,
    this.height = AppConstants.captureHeight,
    this.warmupFrames = AppConstants.captureWarmupFrames,
  });

  /// 沒有存過設定時的預設值 (相機來源依平台)。
  factory CameraSettings.platformDefault() =>
      CameraSettings(source: CameraSource.platformDefault);

  final CameraSource source;

  /// RealSense 序號;空字串 = 用找到的第一台 (只接一台時不用填)。
  final String device;
  final int width;
  final int height;

  /// 擷取前丟掉的暖機張數 (自動曝光需要時間)。
  final int warmupFrames;

  CameraSettings copyWith({
    CameraSource? source,
    String? device,
    int? width,
    int? height,
    int? warmupFrames,
  }) => CameraSettings(
    source: source ?? this.source,
    device: device ?? this.device,
    width: width ?? this.width,
    height: height ?? this.height,
    warmupFrames: warmupFrames ?? this.warmupFrames,
  );

  Map<String, Object?> toJson() => {
    'source': source.name,
    'device': device,
    'width': width,
    'height': height,
    'warmup_frames': warmupFrames,
  };

  factory CameraSettings.fromJson(Map<String, Object?> json) {
    final source = CameraSource.parse(json['source'] as String?);
    var device = json['device'] as String? ?? '';
    // 舊版的 V4L2 路徑 / sensor-id / 圖片資料夾對 RealSense 沒有意義 (序號欄位)。
    if (source == CameraSource.realsense &&
        (device.startsWith('/dev/') || !_looksLikeSerial(device))) {
      device = '';
    }
    return CameraSettings(
      source: source,
      device: device,
      width: (json['width'] as num?)?.toInt() ?? AppConstants.captureWidth,
      height: (json['height'] as num?)?.toInt() ?? AppConstants.captureHeight,
      warmupFrames:
          (json['warmup_frames'] as num?)?.toInt() ??
          AppConstants.captureWarmupFrames,
    );
  }

  /// RealSense 序號是 12 位數字 (mock 為 MOCK 開頭)。
  static bool _looksLikeSerial(String v) =>
      RegExp(r'^[0-9A-Za-z]{6,}$').hasMatch(v);
}

/// 秤的連接方式。
enum ScaleKind {
  /// 沒有秤:不送 weight_g,server 以菜單標準份量估算。
  none,

  /// USB HID 秤 (USB HID POS Scale 協定,如 Dymo / Stamps.com),讀 /dev/hidrawN。
  hid,

  /// 序列埠秤或 HX711 + 微控制器,每行一個數值 (如 "ST,GS,  123.4 g")。
  serial,

  /// 本機 TCP 文字串流 (HX711 直接接 GPIO 時由 deploy/spoonfull.py 的 hx711-bridge 服務提供)。
  tcp,

  /// 模擬秤,開發與測試用。
  mock;

  /// 設定畫面顯示的名稱 (目前的介面語言)。
  String get label => switch (this) {
    ScaleKind.none => tr('不使用秤'),
    ScaleKind.hid => tr('USB HID 秤'),
    ScaleKind.serial => tr('序列埠 / HX711 (USB)'),
    ScaleKind.tcp => 'HX711 (GPIO bridge)',
    ScaleKind.mock => tr('模擬秤'),
  };

  static ScaleKind parse(String? v) => ScaleKind.values.firstWhere(
    (s) => s.name == v,
    orElse: () => ScaleKind.none,
  );
}

class ScaleSettings {
  const ScaleSettings({
    this.kind = ScaleKind.none,
    this.device = '/dev/hidraw0',
    this.baudRate = defaultBaudRate,
    this.host = '127.0.0.1',
    this.port = 9100,
    this.mockWeightG = 420,
    this.calibration,
  });

  /// 新設定的鮑率:ESP32 + HX711 韌體 (§5.1) 用 115200。
  /// 存過的設定照舊 (舊版沒存鮑率時為 9600)。
  static const defaultBaudRate = 115200;

  final ScaleKind kind;

  /// hid: /dev/hidrawN;serial: /dev/ttyUSB0 或 /dev/ttyACM0。
  final String device;
  final int baudRate;
  final String host;
  final int port;

  /// 模擬秤回傳的重量。
  final double mockWeightG;

  /// 秤校正精靈的結果 (§5.2);有值時序列埠 / TCP 的數值是原始 counts。
  final ScaleCalibration? calibration;

  bool get enabled => kind != ScaleKind.none;

  /// 序列埠 / TCP 才能做原始值校正 (HID / 模擬秤自己就回公克)。
  bool get supportsCalibration =>
      kind == ScaleKind.serial || kind == ScaleKind.tcp;

  /// 目前的連接方式會用 [calibration] 換算。
  bool get calibrated => supportsCalibration && calibration != null;

  ScaleSettings copyWith({
    ScaleKind? kind,
    String? device,
    int? baudRate,
    String? host,
    int? port,
    double? mockWeightG,
    ScaleCalibration? calibration,
    bool clearCalibration = false,
  }) => ScaleSettings(
    kind: kind ?? this.kind,
    device: device ?? this.device,
    baudRate: baudRate ?? this.baudRate,
    host: host ?? this.host,
    port: port ?? this.port,
    mockWeightG: mockWeightG ?? this.mockWeightG,
    calibration: clearCalibration ? null : (calibration ?? this.calibration),
  );

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'device': device,
    'baud_rate': baudRate,
    'host': host,
    'port': port,
    'mock_weight_g': mockWeightG,
    if (calibration != null) 'calibration': calibration!.toJson(),
  };

  factory ScaleSettings.fromJson(Map<String, Object?> json) => ScaleSettings(
    kind: ScaleKind.parse(json['kind'] as String?),
    device: json['device'] as String? ?? '/dev/hidraw0',
    baudRate: (json['baud_rate'] as num?)?.toInt() ?? 9600,
    host: json['host'] as String? ?? '127.0.0.1',
    port: (json['port'] as num?)?.toInt() ?? 9100,
    mockWeightG: (json['mock_weight_g'] as num?)?.toDouble() ?? 420,
    calibration: ScaleCalibration.tryParse(json['calibration']),
  );
}

/// 機台硬體設定 (相機、秤、空秤參考照),保存於 SharedPreferences。
class HardwareConfig {
  const HardwareConfig({
    this.camera = const CameraSettings(),
    this.scale = const ScaleSettings(),
    this.referenceImagePath,
    this.qualityCheckEnabled = true,
  });

  final CameraSettings camera;
  final ScaleSettings scale;

  /// 「空秤參考照」路徑:餐盒不在畫面的判斷基準,在硬體設定頁拍攝。
  final String? referenceImagePath;

  /// 關閉後仍會計算品質指標,但不會提示重拍。
  final bool qualityCheckEnabled;

  HardwareConfig copyWith({
    CameraSettings? camera,
    ScaleSettings? scale,
    String? referenceImagePath,
    bool clearReference = false,
    bool? qualityCheckEnabled,
  }) => HardwareConfig(
    camera: camera ?? this.camera,
    scale: scale ?? this.scale,
    referenceImagePath: clearReference
        ? null
        : (referenceImagePath ?? this.referenceImagePath),
    qualityCheckEnabled: qualityCheckEnabled ?? this.qualityCheckEnabled,
  );

  Map<String, Object?> toJson() => {
    'camera': camera.toJson(),
    'scale': scale.toJson(),
    'reference_image_path': referenceImagePath,
    'quality_check_enabled': qualityCheckEnabled,
  };

  factory HardwareConfig.fromJson(Map<String, Object?> json) {
    final cam = json['camera'];
    final sc = json['scale'];
    return HardwareConfig(
      camera: cam is Map
          ? CameraSettings.fromJson(cam.cast<String, Object?>())
          : const CameraSettings(),
      scale: sc is Map
          ? ScaleSettings.fromJson(sc.cast<String, Object?>())
          : const ScaleSettings(),
      referenceImagePath: json['reference_image_path'] as String?,
      qualityCheckEnabled: json['quality_check_enabled'] as bool? ?? true,
    );
  }
}
