import 'dart:math' as math;

import '../../core/errors/app_exception.dart';
import '../../data/models/scale_calibration.dart';
import '../../l10n/l10n.dart';

/// 最小平方法的結果:`公克 = (counts − offset) × slope`。
class ScaleFit {
  const ScaleFit({
    required this.slopeGPerCount,
    required this.offsetCounts,
    required this.residualsG,
    required this.r2,
  });

  final double slopeGPerCount;
  final double offsetCounts;

  /// 每點的殘差 (擬合值 − 砝碼重量,公克),順序同輸入。
  final List<double> residualsG;
  final double r2;

  double toGrams(double counts) => (counts - offsetCounts) * slopeGPerCount;

  double get maxAbsResidualG => residualsG.map((r) => r.abs()).reduce(math.max);

  /// 最大殘差超過 [ScaleCalibrationMath.maxResidualWarningG] → 精靈顯示警告。
  bool get exceedsResidualLimit =>
      maxAbsResidualG > ScaleCalibrationMath.maxResidualWarningG;
}

/// 秤校正的純計算 (規格 §5.3),不碰硬體,方便測試。
abstract final class ScaleCalibrationMath {
  /// 最大殘差超過此值 (公克) 時警告。
  static const double maxResidualWarningG = 2.0;

  /// Zemic L6D 10 kg (2 mV/V) + HX711 增益 128 的約略斜率 (g/count)。
  /// 還沒校正時,只用來把「穩定」的容許範圍從公克換成 counts。
  static const double provisionalSlopeGPerCount = 1 / 430.0;

  static Never _fail(String message) => throw AppException(
    AppErrorType.localValidation,
    message,
    code: 'SCALE_CALIBRATION',
  );

  /// 對所有量測點 (含空秤 0 g) 以最小平方法擬合 `g = a + b × counts`,
  /// 換成 `slope = b`、`offset = −a / b`。
  ///
  /// 少於兩點、原始值或砝碼全部相同、或有非有限值時丟 [AppException]。
  static ScaleFit fit(List<ScaleCalibrationPoint> points) {
    if (points.length < 2) _fail(tr('校正點不足,至少需要兩個不同的砝碼重量'));
    for (final p in points) {
      if (!p.rawCounts.isFinite || !p.referenceG.isFinite) {
        _fail(tr('校正點含有無效數值'));
      }
    }
    final n = points.length;
    final meanX = points.map((p) => p.rawCounts).reduce((a, b) => a + b) / n;
    final meanY = points.map((p) => p.referenceG).reduce((a, b) => a + b) / n;
    // 先減平均再相乘:counts 可達百萬,直接平方會損失精度。
    var sxx = 0.0, sxy = 0.0, syy = 0.0;
    for (final p in points) {
      final dx = p.rawCounts - meanX;
      final dy = p.referenceG - meanY;
      sxx += dx * dx;
      sxy += dx * dy;
      syy += dy * dy;
    }
    if (sxx == 0) _fail(tr('所有原始讀數都相同,請確認秤有接好、砝碼有放上'));
    if (syy == 0) _fail(tr('至少需要兩個不同的砝碼重量'));
    final b = sxy / sxx;
    if (b == 0 || !b.isFinite) _fail(tr('讀數與砝碼重量無關,無法校正'));
    final a = meanY - b * meanX;
    final residuals = <double>[];
    var ssRes = 0.0;
    for (final p in points) {
      final r = a + b * p.rawCounts - p.referenceG;
      residuals.add(r);
      ssRes += r * r;
    }
    return ScaleFit(
      slopeGPerCount: b,
      offsetCounts: -a / b,
      residualsG: List.unmodifiable(residuals),
      r2: 1 - ssRes / syy,
    );
  }

  /// 樣本標準差 (n − 1),重複性用。
  static double sampleStd(List<double> values) {
    if (values.length < 2) _fail(tr('至少需要兩筆讀數才能計算標準差'));
    final mean = values.reduce((a, b) => a + b) / values.length;
    var ss = 0.0;
    for (final v in values) {
      ss += (v - mean) * (v - mean);
    }
    return math.sqrt(ss / (values.length - 1));
  }

  /// 漂移:整段期間的最大變化量 (最大 − 最小)。
  static double drift(List<double> values) {
    if (values.isEmpty) _fail(tr('沒有漂移讀數'));
    return values.reduce(math.max) - values.reduce(math.min);
  }

  /// 最近 [window] 筆的最大最小差 ≤ [tolerance] → 回傳平均 (穩定);否則 null。
  static double? stableMean(
    List<double> recent, {
    required int window,
    required double tolerance,
  }) {
    if (recent.length < window) return null;
    final tail = recent.sublist(recent.length - window);
    final spread = tail.reduce(math.max) - tail.reduce(math.min);
    if (spread > tolerance) return null;
    return tail.reduce((a, b) => a + b) / tail.length;
  }

  /// 把擬合結果組成要存的校正值。
  static ScaleCalibration build(
    ScaleFit fit,
    List<ScaleCalibrationPoint> points, {
    required DateTime at,
    double? repeatabilityStdG,
    double? driftG,
  }) => ScaleCalibration(
    slopeGPerCount: fit.slopeGPerCount,
    offsetCounts: fit.offsetCounts,
    calibratedAt: at,
    points: List.unmodifiable(points),
    residualsG: fit.residualsG,
    r2: fit.r2,
    repeatabilityStdG: repeatabilityStdG,
    driftG: driftG,
  );
}
