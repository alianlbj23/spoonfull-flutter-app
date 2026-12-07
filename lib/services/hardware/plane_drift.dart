import 'dart:math' as math;

import '../../config/app_constants.dart';
import '../../l10n/l10n.dart';

/// bridge meta 的 `markers` 裡的一個 ArUco 標記 (ID 0–3,貼在秤盤面上)。
class PlaneMarker {
  const PlaneMarker({
    required this.id,
    required this.x,
    required this.y,
    this.depthM,
  });

  final int id;

  /// 標記中心在彩色影像上的位置 (像素)。
  final double x;
  final double y;

  /// 標記的深度 (公尺);深度點太少時為 null。
  final double? depthM;

  Map<String, Object?> toJson() => {
    'id': id,
    'center_px': [x, y],
    'depth_m': depthM,
  };

  /// 解析 bridge meta 的 `markers` (或存檔的參考)。不是清單 (null、舊版 bridge 沒有這個 key)
  /// 回 null;看不懂的項目略過。
  static List<PlaneMarker>? parseList(Object? json) {
    if (json is! List) return null;
    final out = <PlaneMarker>[];
    for (final e in json) {
      if (e is! Map) continue;
      final id = e['id'], c = e['center_px'], d = e['depth_m'];
      if (id is! int || id < 0 || id > 3) continue;
      if (c is! List || c.length != 2) continue;
      final x = c[0], y = c[1];
      if (x is! num || y is! num || !x.isFinite || !y.isFinite) continue;
      if (out.any((m) => m.id == id)) continue;
      out.add(
        PlaneMarker(
          id: id,
          x: x.toDouble(),
          y: y.toDouble(),
          depthM: d is num && d.isFinite && d > 0 ? d.toDouble() : null,
        ),
      );
    }
    return out;
  }
}

enum PlaneVerdict {
  /// 和上次空秤校正時一樣 (在雜訊範圍內)。
  same,

  /// 相機或秤盤被移動過:世界座標不能用了,要重做空秤校正。
  moved,

  /// 沒有資料可比 (沒有參考、bridge 沒給 markers、沒有共同的標記):不提醒。
  unknown,
}

/// 一次拍攝的秤盤平面和「上次合格的空秤校正」比起來動了多少。
///
/// 只比兩邊都有、而且都有深度的標記。純計算,沒有副作用。
class PlaneDrift {
  const PlaneDrift({
    required this.verdict,
    this.compared = 0,
    this.maxDepthDiffMm = 0,
    this.maxShiftPx = 0,
  });

  static const unknown = PlaneDrift(verdict: PlaneVerdict.unknown);

  final PlaneVerdict verdict;

  /// 比了幾個標記。
  final int compared;

  /// 標記深度差最大的那一個 (mm)。
  final double maxDepthDiffMm;

  /// 標記中心位移最大的那一個 (px)。
  final double maxShiftPx;

  bool get moved => verdict == PlaneVerdict.moved;

  /// 超過門檻的那幾項,例如 `深度差 12.3 mm`;沒超過時兩項都列。
  String get summary {
    final mm = maxDepthDiffMm.toStringAsFixed(1);
    final px = maxShiftPx.toStringAsFixed(0);
    final deep = _exceeds(maxDepthDiffMm, AppConstants.planeDriftMaxDepthMm);
    final far = _exceeds(maxShiftPx, AppConstants.planeDriftMaxShiftPx);
    if (deep && !far) return tr('深度差 {mm} mm', {'mm': mm});
    if (far && !deep) return tr('位移 {px} px', {'px': px});
    return tr('深度差 {mm} mm、位移 {px} px', {'mm': mm, 'px': px});
  }

  @override
  String toString() =>
      'PlaneDrift(${verdict.name}, n=$compared, '
      'depth=${maxDepthDiffMm.toStringAsFixed(2)}mm, '
      'shift=${maxShiftPx.toStringAsFixed(1)}px)';

  static PlaneDrift compare(
    List<PlaneMarker>? reference,
    List<PlaneMarker>? current, {
    double maxDepthMm = AppConstants.planeDriftMaxDepthMm,
    double maxShiftPx = AppConstants.planeDriftMaxShiftPx,
  }) {
    if (reference == null || current == null) return unknown;
    var n = 0;
    var depth = 0.0, shift = 0.0;
    for (final ref in reference) {
      final refDepth = ref.depthM;
      if (refDepth == null) continue;
      for (final cur in current) {
        final curDepth = cur.depthM;
        if (cur.id != ref.id || curDepth == null) continue;
        n++;
        depth = math.max(depth, (curDepth - refDepth).abs() * 1000);
        final dx = cur.x - ref.x, dy = cur.y - ref.y;
        shift = math.max(shift, math.sqrt(dx * dx + dy * dy));
        break;
      }
    }
    if (n == 0) return unknown;
    return PlaneDrift(
      verdict: _exceeds(depth, maxDepthMm) || _exceeds(shift, maxShiftPx)
          ? PlaneVerdict.moved
          : PlaneVerdict.same,
      compared: n,
      maxDepthDiffMm: depth,
      maxShiftPx: shift,
    );
  }

  // 消除浮點運算誤差，例如 0.405 m 和 0.400 m 相減後略大於 5 mm。
  static bool _exceeds(double value, double threshold) =>
      value - threshold > 1e-9;
}
