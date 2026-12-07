/// 重量來源 (隨紀錄上傳給 server 參考)。
enum WeightSource {
  /// 由秤自動讀取。
  scale,

  /// 操作者手動輸入。
  manual,

  /// 假值:真的秤到貨前用模擬秤頂著 (PDF U1 `edge_result.weight_source`),
  /// server 只算「只用相機」的結果,不做秤 + 相機融合。
  dummy,

  /// 沒有重量,server 以菜單標準份量估算。
  none;

  static WeightSource parse(String? v) =>
      WeightSource.values.firstWhere((s) => s.name == v, orElse: () => none);
}

/// 一筆秤的讀數 (已換算為公克)。
class WeightReading {
  const WeightReading({
    required this.grams,
    required this.stable,
    this.at,
    this.raw,
    this.samples,
    this.stdG,
  });

  final double grams;

  /// 由秤回報或由連續讀數判定為穩定。
  final bool stable;
  final DateTime? at;

  /// 原始資料 (除錯用)。
  final String? raw;

  /// 判定穩定 (或逾時) 的那段讀數的筆數與標準差 (g),隨 `capture_meta.scale` 上傳;
  /// 單筆即時讀數沒有這兩個值。
  final int? samples;
  final double? stdG;

  WeightReading copyWith({
    double? grams,
    bool? stable,
    DateTime? at,
    int? samples,
    double? stdG,
  }) => WeightReading(
    grams: grams ?? this.grams,
    stable: stable ?? this.stable,
    at: at ?? this.at,
    raw: raw,
    samples: samples ?? this.samples,
    stdG: stdG ?? this.stdG,
  );

  @override
  String toString() =>
      'WeightReading(${grams.toStringAsFixed(1)} g, stable: $stable)';
}
