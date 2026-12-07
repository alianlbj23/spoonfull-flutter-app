import '../../core/utils/time_utils.dart';
import 'local_meal_record.dart';

/// 「缺餐後」標記 (實驗流程 照服員每餐步驟 8):來不及拍餐後時由照服員標記,
/// 這一餐不納入分析,也不會事後用估計值補。
///
/// 一餐 = 同一位住民、同一份膳食、同一個時段、同一天 (機台時間),
/// 跟 `RecordState.beforeBlockedByAfter` 認定的一餐相同。
/// 目前只存在本機 (`missing_after_marks`),server 還沒有對應的欄位。
class MissingAfterMark {
  const MissingAfterMark({
    required this.bedId,
    required this.patientId,
    required this.mealId,
    required this.mealTimeSlot,
    required this.localDate,
    required this.createdAt,
  });

  final String bedId;
  final String patientId;
  final String mealId;
  final String mealTimeSlot;

  /// 這一餐的日期 (機台時間),`yyyy-MM-dd`。
  final String localDate;

  /// 標記的時間 (unix 秒)。
  final int createdAt;

  /// [day] 的日期字串 (機台時間),`yyyy-MM-dd`。
  static String dateOf(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-'
      '${day.month.toString().padLeft(2, '0')}-'
      '${day.day.toString().padLeft(2, '0')}';

  /// 是不是這位住民、這份膳食、這個時段、[day] 當天的那一餐。
  bool matches({
    required String patientId,
    required String mealId,
    required String timeSlotId,
    required DateTime day,
  }) =>
      this.patientId == patientId &&
      LocalMealRecord.mealIdsMatch(this.mealId, mealId) &&
      mealTimeSlot == timeSlotId &&
      localDate == dateOf(day);

  factory MissingAfterMark.fromDb(Map<String, Object?> row) => MissingAfterMark(
    bedId: row['bed_id'] as String,
    patientId: row['patient_id'] as String,
    mealId: row['meal_id'] as String,
    mealTimeSlot: row['meal_time_slot'] as String,
    localDate: row['local_date'] as String,
    createdAt: row['created_at'] as int,
  );

  Map<String, Object?> toDb() => {
    'bed_id': bedId,
    'patient_id': patientId,
    'meal_id': mealId,
    'meal_time_slot': mealTimeSlot,
    'local_date': localDate,
    'created_at': createdAt,
  };

  /// 標記時間 (機台時間)。
  DateTime get createdTime => fromUnix(createdAt);
}
