import 'dart:convert';

import '../../data/models/weight_reading.dart';

/// 上傳用的 `capture_meta` (《RealSense 便當攝食量測實驗流程》U4,schema 1.0)。
///
/// 由 `realsense_bridge.py` 寫的 meta (`spoonfull-rgbd/2`) 加上 App 版本與秤的穩定資訊組成。
/// 相機參數 (內參、外參、depth scale) 一律是 bridge 從當下串流讀出來的值,這裡只搬不算。
/// 身分與時間 (住民、菜、餐前餐後、拍攝時間、機台) 走既有的表單欄位,不放進這份 JSON。
class CaptureMeta {
  CaptureMeta._();

  static const schemaVersion = '1.0';

  /// bridge meta 的格式代號。
  static const bridgeFormat = 'spoonfull-rgbd/2';

  /// [bridge] 是 bridge 寫的 meta;已有 `schema_version` 時沿用上傳格式,更新秤的資訊。
  /// [scale] 見 [scaleInfo];沒有秤時為 null。
  static Map<String, Object?> fromBridge(
    Map<String, Object?> bridge, {
    required String appVersion,
    Map<String, Object?>? scale,
  }) {
    if (bridge.containsKey('schema_version')) {
      return withScale(bridge, scale);
    }
    final camera = _map(bridge['camera']);
    final depth = _map(bridge['depth']);
    final color = _map(bridge['color']);
    final d2c = _map(bridge['depth_to_color']);
    return {
      'schema_version': schemaVersion,
      'software': {
        'app': appVersion,
        'realsense_bridge': bridge['bridge_version'],
        'librealsense': bridge['librealsense'],
      },
      'camera': {
        'model': camera['model'],
        'serial': camera['serial'],
        'firmware': camera['firmware'],
        'preset': camera['preset'],
        'disparity_shift': camera['disparity_shift'],
        'health_check': camera['health_check'],
      },
      'depth': {
        'width': depth['width'],
        'height': depth['height'],
        'depth_scale_m': depth['depth_scale_m'],
        'frames_merged': depth['frames_merged'],
        'intrinsics': depth['intrinsics'],
      },
      'color': {
        'width': color['width'],
        'height': color['height'],
        'intrinsics': color['intrinsics'],
        // OpenCV (ChArUco) 校正有採用時才有,否則 null。
        'opencv_intrinsics': color['opencv_intrinsics'],
      },
      'depth_to_color': {
        'rotation': d2c['rotation'],
        'translation_m': d2c['translation_m'],
      },
      'scale': scale,
    };
  }

  /// 換掉 `scale` (確認頁重新秤重或改成手動輸入時),移除本機專用的標記。
  static Map<String, Object?> withScale(
    Map<String, Object?> meta,
    Map<String, Object?>? scale,
  ) => {...meta, 'scale': scale}..remove('markers');

  /// `scale` 區塊:秤的真實讀數才有;手動輸入、假值、沒有秤都是 null。
  static Map<String, Object?>? scaleInfo(
    WeightReading? reading,
    WeightSource source,
  ) {
    if (reading == null || source != WeightSource.scale) return null;
    final std = reading.stdG;
    return {
      'stable': reading.stable,
      'samples': reading.samples,
      'std_g': std == null ? null : double.parse(std.toStringAsFixed(2)),
    };
  }

  /// server 判定「有深度」需要的欄位 (PDF S1 第 3 步) 都在才回 null,否則回缺的那一項。
  /// 機台先擋一次,免得拍了一張 server 用不上的深度。
  static String? problem(Map<String, Object?> meta) {
    final depth = _map(meta['depth']);
    final color = _map(meta['color']);
    final d2c = _map(meta['depth_to_color']);
    final serial = _map(meta['camera'])['serial'];
    if (!_isIntrinsics(depth['intrinsics'])) return 'depth.intrinsics';
    final unit = depth['depth_scale_m'];
    if (unit is! num || unit <= 0) return 'depth.depth_scale_m';
    if (!_isIntrinsics(color['intrinsics'])) return 'color.intrinsics';
    if (!_numbers(d2c['rotation'], 9)) return 'depth_to_color.rotation';
    if (!_numbers(d2c['translation_m'], 3)) {
      return 'depth_to_color.translation_m';
    }
    if (serial is! String || serial.isEmpty) return 'camera.serial';
    for (final (name, block) in [('depth', depth), ('color', color)]) {
      for (final k in ['width', 'height']) {
        final v = block[k];
        if (v is! int || v <= 0) return '$name.$k';
      }
    }
    return null;
  }

  /// [text] 是可以上傳的 `capture_meta` (JSON 物件、有字串的 `schema_version`)。
  /// 舊版 App 留下的「對齊到彩色、單位 mm」meta 沒有 `schema_version`。
  static bool isUploadable(String text) {
    try {
      final json = jsonDecode(text);
      return json is Map && json['schema_version'] is String;
    } on FormatException {
      return false;
    }
  }

  static bool _isIntrinsics(Object? v) {
    final m = _map(v);
    return ['fx', 'fy', 'ppx', 'ppy'].every((k) => m[k] is num);
  }

  static bool _numbers(Object? v, int n) =>
      v is List && v.length == n && v.every((e) => e is num);

  static Map<String, Object?> _map(Object? v) =>
      v is Map ? v.cast<String, Object?>() : const {};
}
