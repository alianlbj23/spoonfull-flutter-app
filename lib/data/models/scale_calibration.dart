/// 秤校正的一個量測點:放上 [referenceG] 公克的砝碼 (空秤為 0) 時的穩定原始值。
class ScaleCalibrationPoint {
  const ScaleCalibrationPoint({
    required this.referenceG,
    required this.rawCounts,
  });

  final double referenceG;

  /// HX711 原始 counts (穩定讀數的平均,可能有小數)。
  final double rawCounts;

  Map<String, Object?> toJson() => {
    'reference_g': referenceG,
    'raw_counts': rawCounts,
  };

  static ScaleCalibrationPoint? tryParse(Object? json) {
    if (json is! Map) return null;
    final ref = json['reference_g'];
    final raw = json['raw_counts'];
    if (ref is! num || raw is! num) return null;
    return ScaleCalibrationPoint(
      referenceG: ref.toDouble(),
      rawCounts: raw.toDouble(),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ScaleCalibrationPoint &&
      other.referenceG == referenceG &&
      other.rawCounts == rawCounts;

  @override
  int get hashCode => Object.hash(referenceG, rawCounts);

  @override
  String toString() => 'Point($referenceG g ← $rawCounts)';
}

/// 秤的線性校正 (規格 §5.2):`公克 = (counts − offset) × slope`。
///
/// 由秤校正精靈建立;每天開機歸零 (tare) 只改 [offsetCounts]。
class ScaleCalibration {
  const ScaleCalibration({
    required this.slopeGPerCount,
    required this.offsetCounts,
    required this.calibratedAt,
    this.points = const [],
    this.residualsG = const [],
    this.r2,
    this.repeatabilityStdG,
    this.driftG,
    this.taredAt,
  });

  /// 每個 count 代表幾公克 (接線方向相反時為負值)。
  final double slopeGPerCount;

  /// 空秤時的 counts。
  final double offsetCounts;
  final DateTime calibratedAt;

  /// 校正時的量測點 (含空秤 0 g)。
  final List<ScaleCalibrationPoint> points;

  /// 每個量測點的殘差 (擬合值 − 砝碼重量,公克),順序同 [points]。
  final List<double> residualsG;
  final double? r2;

  /// 重複性:同一砝碼放上拿下 10 次的樣本標準差 (公克)。
  final double? repeatabilityStdG;

  /// 漂移:砝碼放著一段時間內的最大變化量 (公克)。
  final double? driftG;

  /// 最近一次歸零的時間 (沒歸零過為 null)。
  final DateTime? taredAt;

  double toGrams(double counts) => (counts - offsetCounts) * slopeGPerCount;

  double toCounts(double grams) => grams / slopeGPerCount + offsetCounts;

  /// 最大 |殘差| (公克);沒有殘差時為 null。
  double? get maxAbsResidualG => residualsG.isEmpty
      ? null
      : residualsG.map((r) => r.abs()).reduce((a, b) => a > b ? a : b);

  ScaleCalibration copyWith({
    double? offsetCounts,
    double? repeatabilityStdG,
    double? driftG,
    DateTime? taredAt,
  }) => ScaleCalibration(
    slopeGPerCount: slopeGPerCount,
    offsetCounts: offsetCounts ?? this.offsetCounts,
    calibratedAt: calibratedAt,
    points: points,
    residualsG: residualsG,
    r2: r2,
    repeatabilityStdG: repeatabilityStdG ?? this.repeatabilityStdG,
    driftG: driftG ?? this.driftG,
    taredAt: taredAt ?? this.taredAt,
  );

  Map<String, Object?> toJson() => {
    'slope_g_per_count': slopeGPerCount,
    'offset_counts': offsetCounts,
    'calibrated_at': calibratedAt.toUtc().toIso8601String(),
    'points': [for (final p in points) p.toJson()],
    'residuals': residualsG,
    'r2': r2,
    'repeatability_std_g': repeatabilityStdG,
    'drift_g': driftG,
    if (taredAt != null) 'tared_at': taredAt!.toUtc().toIso8601String(),
  };

  /// 解析存檔;缺少斜率 / 偏移或斜率為 0 時回 null (當作沒校正,不讓整份設定壞掉)。
  static ScaleCalibration? tryParse(Object? json) {
    if (json is! Map) return null;
    final slope = json['slope_g_per_count'];
    final offset = json['offset_counts'];
    if (slope is! num || offset is! num || slope == 0) return null;
    final points = json['points'];
    final residuals = json['residuals'];
    return ScaleCalibration(
      slopeGPerCount: slope.toDouble(),
      offsetCounts: offset.toDouble(),
      calibratedAt:
          DateTime.tryParse(json['calibrated_at'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      points: points is List
          ? [
              for (final p in points)
                if (ScaleCalibrationPoint.tryParse(p) case final point?) point,
            ]
          : const [],
      residualsG: residuals is List
          ? [for (final r in residuals) if (r is num) r.toDouble()]
          : const [],
      r2: (json['r2'] as num?)?.toDouble(),
      repeatabilityStdG: (json['repeatability_std_g'] as num?)?.toDouble(),
      driftG: (json['drift_g'] as num?)?.toDouble(),
      taredAt: DateTime.tryParse(json['tared_at'] as String? ?? ''),
    );
  }
}
