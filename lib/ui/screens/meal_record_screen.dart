import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/bed_data.dart';
import '../../data/models/local_meal_record.dart';
import '../../data/models/meal_data.dart';
import '../../data/models/missing_after_mark.dart';
import '../../data/models/room_data.dart';
import '../../l10n/l10n.dart';
import '../../services/hardware/hardware_service.dart';
import '../../state/record_state.dart';
import '../widgets/app_assets.dart';
import '../widgets/buttons.dart';
import '../widgets/fit_translated_text.dart';
import 'capture_flow.dart';
import 'photo_confirm_screen.dart';

/// 新增食物攝取紀錄:選擇餐前 / 餐後 → 確認放入餐點 → 拍照或選擇檔案。
///
/// 重拍 (實驗流程 6-4.6、U5.2) 就是同一個按鈕再拍一次:會是一筆新的紀錄
/// (新的 client_record_id),server 以最新的一筆為準。目前時段今天已經拍過的,
/// 按鈕改顯示「重拍餐前 / 重拍餐後」。已經有餐後還重拍餐前,那張餐後會作廢。
///
/// 缺餐後 (實驗流程 照服員每餐步驟 8):今天有餐前、還沒有餐後的一餐,畫面下方
/// 可以「標記缺餐後」;標記後顯示「缺餐後」並可取消,取消前不能拍那一餐的餐後。
class MealRecordScreen extends StatefulWidget {
  const MealRecordScreen({super.key, required this.room, required this.bed});

  final RoomData room;
  final BedData bed;

  @override
  State<MealRecordScreen> createState() => _MealRecordScreenState();
}

class _MealRecordScreenState extends State<MealRecordScreen> {
  RoomData get room => widget.room;
  BedData get bed => widget.bed;

  /// 這個床位今天的紀錄。
  List<LocalMealRecord> _today = const [];

  /// 這個床位今天的「缺餐後」標記。
  List<MissingAfterMark> _marks = const [];
  int _lastVersion = -1;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!mounted) return;
    try {
      final state = context.read<RecordState>();
      final now = DateTime.now();
      final records = await state.recordsFor(bed.bedId, now);
      final marks = await state.missingAfterMarksFor(bed.bedId, now);
      if (!mounted) return;
      setState(() {
        _today = records;
        _marks = marks;
      });
    } on Object {
      // 讀不到只影響「重拍」「缺餐後」的標示,不擋拍攝 (確認畫面上傳前會再檢查)。
    }
  }

  /// 這位住民今天 [slotId] 時段的缺餐後標記 (沒有為 null)。
  MissingAfterMark? _markFor(String? slotId) {
    for (final m in _marks) {
      if (m.patientId == bed.patientId && m.mealTimeSlot == slotId) return m;
    }
    return null;
  }

  String _slotLabel(RecordState state, String slotId) {
    for (final s in state.timeSlots) {
      if (s.timeSlotId == slotId) return s.inferredMealType.label;
    }
    return slotId;
  }

  Future<void> _markMissingAfter(LocalMealRecord before, String label) async {
    final state = context.read<RecordState>();
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => MissingAfterConfirmDialog(mealLabel: label),
    );
    if (ok != true) return;
    try {
      await state.markMissingAfter(before);
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(state.errorMessage(e))));
    }
    await _load();
  }

  Future<void> _unmarkMissingAfter(MissingAfterMark mark) async {
    final state = context.read<RecordState>();
    final messenger = ScaffoldMessenger.of(context);
    try {
      await state.unmarkMissingAfter(mark);
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(state.errorMessage(e))));
    }
    await _load();
  }

  /// 畫面下方的缺餐後列:已標記的顯示「缺餐後」與取消,可標記的顯示「標記缺餐後」。
  List<Widget> _missingAfterItems(RecordState state) {
    final patientId = bed.patientId;
    if (patientId == null) return const [];
    final chinese = L10n.current == AppLanguage.zhTW;
    final marks = _marks.where((m) => m.patientId == patientId).toList();
    final open = RecordState.missingAfterCandidates(
      _today,
      patientId: patientId,
      day: DateTime.now(),
    ).where((r) => marks.every((m) => m.mealTimeSlot != r.mealTimeSlot));
    return [
      for (final m in marks) ...[
        _MissingAfterBadge(
          key: Key('missing-after-badge-${m.mealTimeSlot}'),
          label: tr('{meal} 缺餐後', {'meal': _slotLabel(state, m.mealTimeSlot)}),
        ),
        const SizedBox(width: 8),
        PrimaryButton(
          key: Key('unmark-missing-after-${m.mealTimeSlot}'),
          label: tr('取消缺餐後'),
          width: chinese ? 170 : 380,
          height: 48,
          fontSize: 22,
          background: AppColors.periwinkle,
          onPressed: () => _unmarkMissingAfter(m),
        ),
        const SizedBox(width: 16),
      ],
      for (final r in open) ...[
        PrimaryButton(
          key: Key('mark-missing-after-${r.mealTimeSlot}'),
          label: tr('{meal} 標記缺餐後', {
            'meal': _slotLabel(state, r.mealTimeSlot),
          }),
          width: chinese ? 250 : 415,
          height: 48,
          fontSize: 22,
          background: AppColors.orangeText,
          onPressed: () =>
              _markMissingAfter(r, _slotLabel(state, r.mealTimeSlot)),
        ),
        const SizedBox(width: 16),
      ],
    ];
  }

  /// 目前時段今天是不是已經有這位住民 [phase] 的紀錄。
  bool _shot(TimeSlot? slot, MealPhase phase) =>
      slot != null &&
      _today.any(
        (r) =>
            r.beforeAfter == phase &&
            r.mealTimeSlot == slot.timeSlotId &&
            r.patientId == bed.patientId,
      );

  Future<void> _start(BuildContext context, MealPhase phase) async {
    final state = context.read<RecordState>();
    // 已經有餐後還重拍餐前會讓餐後作廢:以目前時段先提醒一次,免得拍完才知道。
    // 真正的確認在確認畫面按「上傳」時 (那時才確定時段)。
    if (phase == MealPhase.before) {
      final slot = state.currentTimeSlot();
      final meal = state.defaultMealFor(slot, patientId: bed.patientId);
      final patientId = bed.patientId;
      if (slot != null &&
          patientId != null &&
          RecordState.beforeBlockedByAfter(
            _today,
            patientId: patientId,
            mealId: meal?.mealId ?? '',
            timeSlotId: slot.timeSlotId,
            day: DateTime.now(),
          )) {
        final proceed = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) =>
              BeforeBlockedDialog(mealLabel: slot.inferredMealType.label),
        );
        if (proceed != true) return;
      }
      if (!context.mounted) return;
    }
    // 標記了缺餐後的一餐不能拍餐後:先說明,要拍就先取消標記。同樣以目前時段先檢查,
    // 真正的把關在確認畫面按「上傳」時。
    if (phase == MealPhase.after) {
      final slot = state.currentTimeSlot();
      if (slot != null && _markFor(slot.timeSlotId) != null) {
        final proceed = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) =>
              AfterBlockedDialog(mealLabel: slot.inferredMealType.label),
        );
        if (proceed != true) return;
      }
      if (!context.mounted) return;
    }
    final method = await showDialog<CaptureMethod>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.5),
      builder: (_) => PlaceMealDialog(cameraAvailable: state.cameraAvailable),
    );
    if (method == null || !context.mounted) return;

    final navigator = Navigator.of(context);
    while (true) {
      if (!context.mounted) return;
      final CaptureResult? capture;
      try {
        // 拍照 + 秤重 + 品質檢查 (ARCHITECTURE.md §5.1)
        capture = await runCaptureFlow(context, method: method);
      } on Object catch (e) {
        if (!context.mounted) return;
        // 拍照失敗要讓人看清楚並能直接重試,不是一閃而過的提示。
        final retry = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => CaptureErrorDialog(message: state.errorMessage(e)),
        );
        if (retry != true || !context.mounted) return;
        continue;
      }
      if (capture == null) return;
      final result = capture;
      await navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => PhotoConfirmScreen(
            room: room,
            bed: bed,
            phase: phase,
            capture: result,
            captureMethod: method,
          ),
        ),
      );
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<RecordState>();
    // 紀錄有變動時重新讀取,「重拍」的標示才會跟上。
    final version = state.recordsVersion;
    if (_lastVersion != -1 && version != _lastVersion) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    }
    _lastVersion = version;
    final slot = state.currentTimeSlot();
    final beforeShot = _shot(slot, MealPhase.before);
    final afterShot = _shot(slot, MealPhase.after);
    final mealLabel = slot?.inferredMealType.label ?? '';
    final missingAfter = _markFor(slot?.timeSlotId) != null;
    final missingAfterItems = _missingAfterItems(state);
    return Scaffold(
      backgroundColor: Colors.white,
      body: Stack(
        children: [
          Positioned(
            left: 25,
            top: 23,
            child: BackTile(
              width: 130,
              height: 125,
              color: AppColors.periwinkleLight,
              onTap: () => Navigator.of(context).pop(),
            ),
          ),
          Positioned(
            left: 153,
            top: 23,
            right: 51,
            height: 125,
            child: _HeaderBanner(room: room, bed: bed),
          ),
          const Positioned(
            left: 448,
            top: 213,
            bottom: 72,
            child: SizedBox(width: 3, child: ColoredBox(color: Colors.black)),
          ),
          Positioned(
            left: 60,
            top: 200,
            width: 380,
            height: 340,
            child: _PhaseOption(
              key: const Key('phase-before'),
              label: beforeShot ? tr('重拍餐前') : MealPhase.before.label,
              hint: afterShot
                  ? tr('今天{meal}已拍過餐後,重拍餐前要連餐後一起重拍', {'meal': mealLabel})
                  : beforeShot
                  ? tr('今天{meal}已拍過,再拍會取代舊的', {'meal': mealLabel})
                  : null,
              image: AppAssets.mealBefore,
              imageWidth: 350,
              onTap: () => _start(context, MealPhase.before),
            ),
          ),
          Positioned(
            left: 460,
            top: 200,
            width: 380,
            height: 340,
            child: _PhaseOption(
              key: const Key('phase-after'),
              label: afterShot ? tr('重拍餐後') : MealPhase.after.label,
              hint: missingAfter
                  ? tr('今天{meal}已標記缺餐後,要拍請先取消', {'meal': mealLabel})
                  : afterShot
                  ? tr('今天{meal}已拍過,再拍會取代舊的', {'meal': mealLabel})
                  : null,
              image: AppAssets.mealAfter,
              imageWidth: 220,
              onTap: () => _start(context, MealPhase.after),
            ),
          ),
          if (missingAfterItems.isNotEmpty)
            Positioned(
              left: 60,
              right: 35,
              top: 546,
              height: 48,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                reverse: true,
                child: Row(children: missingAfterItems),
              ),
            ),
        ],
      ),
    );
  }
}

class _HeaderBanner extends StatelessWidget {
  const _HeaderBanner({required this.room, required this.bed});

  final RoomData room;
  final BedData bed;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        borderRadius: const BorderRadius.horizontal(right: Radius.circular(12)),
        gradient: const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [AppColors.blueButtonTop, AppColors.blueButtonBottom],
        ),
        border: Border(
          top: BorderSide(
            color: Colors.white.withValues(alpha: 0.35),
            width: 3,
          ),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 60),
      child: Row(
        children: [
          Container(
            width: 72,
            height: 62,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(10),
            ),
            padding: const EdgeInsets.all(6),
            child: Image.asset(AppAssets.cameraCapture),
          ),
          const SizedBox(width: 30),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    tr('新增食物攝取紀錄'),
                    style: AppText.size(50, color: Colors.white).copyWith(
                      letterSpacing: L10n.current == AppLanguage.zhTW ? 6 : 0,
                    ),
                  ),
                ),
                Text(
                  '${room.roomName} ${bed.bedName}  ${bed.patientName ?? ''}',
                  style: AppText.size(
                    20,
                    color: Colors.white.withValues(alpha: 0.9),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _PhaseOption extends StatelessWidget {
  const _PhaseOption({
    super.key,
    required this.label,
    this.hint,
    required this.image,
    required this.imageWidth,
    required this.onTap,
  });

  final String label;

  /// 標題下面的小字 (已拍過、重拍的說明)。
  final String? hint;
  final String image;
  final double imageWidth;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onTap,
        child: Column(
          children: [
            const SizedBox(height: 22),
            fitTranslatedText(
              Text(
                label,
                style: AppText.size(52, color: Colors.black).copyWith(
                  letterSpacing: L10n.current == AppLanguage.zhTW ? 4 : 0,
                ),
              ),
              alignment: Alignment.center,
            ),
            if (hint != null)
              Text(
                hint!,
                textAlign: TextAlign.center,
                style: AppText.size(20, color: AppColors.orangeText),
              ),
            Expanded(
              child: Center(child: Image.asset(image, width: imageWidth)),
            ),
          ],
        ),
      ),
    );
  }
}

/// 「確認放入餐點後進行下一步」對話框。
/// 確認放入餐點,選擇用相機拍照或選擇圖片檔案;回傳 [CaptureMethod],返回時為 null。
///
/// [cameraAvailable] 為 false (例如桌面平台沒有相機) 時只顯示「選擇檔案」。
class PlaceMealDialog extends StatelessWidget {
  const PlaceMealDialog({super.key, this.cameraAvailable = true});

  final bool cameraAvailable;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Colors.white,
      insetPadding: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: const BorderSide(color: Colors.black, width: 1),
      ),
      child: SizedBox(
        width: 904,
        height: 526,
        child: Stack(
          children: [
            Positioned(
              left: 31,
              top: 31,
              child: BackTile(
                width: 110,
                height: 108,
                onTap: () => Navigator.of(context).pop(),
              ),
            ),
            Positioned(
              left: 150,
              right: 20,
              top: 40,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  tr('確認放入餐點後進行下一步'),
                  style: AppText.size(50, color: Colors.black).copyWith(
                    letterSpacing: L10n.current == AppLanguage.zhTW ? 4 : 0,
                  ),
                ),
              ),
            ),
            Positioned(
              left: 115,
              top: 205,
              child: Image.asset(AppAssets.handBowl, width: 200),
            ),
            Positioned(
              left: 428,
              top: 146,
              child: Image.asset(AppAssets.robot, width: 252),
            ),
            Positioned(
              left: 0,
              right: 0,
              top: 408,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (cameraAvailable) ...[
                    GradientTile(
                      key: const Key('next-step'),
                      label: tr('拍  照'),
                      width: 392,
                      height: 88,
                      fontSize: 40,
                      onTap: () =>
                          Navigator.of(context).pop(CaptureMethod.camera),
                    ),
                    const SizedBox(width: 24),
                  ],
                  GradientTile(
                    key: const Key('choose-file'),
                    label: tr('選擇檔案'),
                    color: TileColor.orange,
                    width: cameraAvailable ? 300 : 392,
                    height: 88,
                    fontSize: 40,
                    onTap: () => Navigator.of(context).pop(CaptureMethod.file),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 這一餐已經拍過餐後:先提醒重拍餐前會讓那張餐後作廢 (拍之前)。
/// 要拍的其實是別的時段或別份膳食時可以「繼續」,到確認畫面再選;回傳 true。
class BeforeBlockedDialog extends StatelessWidget {
  const BeforeBlockedDialog({super.key, required this.mealLabel});

  /// 目前時段的餐別 (早餐 / 午餐 / 晚餐)。
  final String mealLabel;

  @override
  Widget build(BuildContext context) => Dialog(
    backgroundColor: Colors.white,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    child: SizedBox(
      width: 680,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              tr('重拍餐前,餐後會作廢'),
              key: const Key('before-blocked'),
              style: AppText.size(38, color: AppColors.orangeText),
            ),
            const SizedBox(height: 12),
            Text(
              tr('今天的{meal}已經拍過餐後。重拍餐前的話,那張餐後會作廢,要重新拍餐後。\n要拍的是別的時段也請按「繼續」,在下一個畫面選擇。', {
                'meal': mealLabel,
              }),
              style: AppText.size(26, color: Colors.black87),
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                PrimaryButton(
                  key: const Key('before-blocked-continue'),
                  label: tr('繼續'),
                  width: 150,
                  height: 64,
                  fontSize: 26,
                  background: AppColors.periwinkle,
                  onPressed: () => Navigator.of(context).pop(true),
                ),
                const SizedBox(width: 12),
                PrimaryButton(
                  key: const Key('before-blocked-back'),
                  label: tr('返回'),
                  width: 170,
                  height: 64,
                  fontSize: 28,
                  onPressed: () => Navigator.of(context).pop(false),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

/// 這一餐標記了「缺餐後」,不能拍餐後 (實驗流程 照服員每餐步驟 8)。
/// 要拍的其實是別的時段或別份膳食時可以「繼續」,到確認畫面再選;回傳 true。
class AfterBlockedDialog extends StatelessWidget {
  const AfterBlockedDialog({super.key, required this.mealLabel});

  /// 目前時段的餐別 (早餐 / 午餐 / 晚餐)。
  final String mealLabel;

  @override
  Widget build(BuildContext context) => _NoticeDialog(
    title: tr('不能拍餐後'),
    titleKey: const Key('after-blocked'),
    message: tr(
      '今天的{meal}已標記「缺餐後」,不能再拍餐後。\n如果其實拍得到,請按「返回」,先按下方的「取消缺餐後」再拍。\n如果要拍的是別的時段或別份膳食,請按「繼續」,在下一個畫面選擇。',
      {'meal': mealLabel},
    ),
    cancelKey: const Key('after-blocked-continue'),
    cancelLabel: tr('繼續'),
    cancelValue: true,
    okKey: const Key('after-blocked-back'),
    okLabel: tr('返回'),
    okValue: false,
  );
}

/// 「標記缺餐後」前的確認;確定標記回傳 true。
class MissingAfterConfirmDialog extends StatelessWidget {
  const MissingAfterConfirmDialog({super.key, required this.mealLabel});

  /// 要標記的那一餐的餐別 (早餐 / 午餐 / 晚餐)。
  final String mealLabel;

  @override
  Widget build(BuildContext context) => _NoticeDialog(
    title: tr('標記缺餐後?'),
    titleKey: const Key('missing-after-dialog'),
    message: tr(
      '只有來不及拍餐後照片時才標記。\n標記後,今天的{meal}不會再拍餐後,這一餐也不會納入分析。\n標記錯了可以再按「取消缺餐後」。',
      {'meal': mealLabel},
    ),
    cancelKey: const Key('missing-after-cancel'),
    cancelLabel: tr('返回'),
    cancelValue: false,
    okKey: const Key('missing-after-confirm'),
    okLabel: tr('標記缺餐後'),
    okWidth: L10n.current == AppLanguage.zhTW ? 230 : 380,
    okValue: true,
  );
}

/// 標題 + 說明 + 兩個按鈕的對話框 (缺餐後的確認與說明共用)。
class _NoticeDialog extends StatelessWidget {
  const _NoticeDialog({
    required this.title,
    required this.titleKey,
    required this.message,
    required this.cancelKey,
    required this.cancelLabel,
    required this.cancelValue,
    required this.okKey,
    required this.okLabel,
    required this.okValue,
    this.okWidth = 170,
  });

  final String title;
  final Key titleKey;
  final String message;
  final Key cancelKey;
  final String cancelLabel;
  final bool cancelValue;
  final Key okKey;
  final String okLabel;
  final bool okValue;
  final double okWidth;

  @override
  Widget build(BuildContext context) => Dialog(
    backgroundColor: Colors.white,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    child: SizedBox(
      width: 680,
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              key: titleKey,
              style: AppText.size(38, color: AppColors.orangeText),
            ),
            const SizedBox(height: 12),
            Text(message, style: AppText.size(26, color: Colors.black87)),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                PrimaryButton(
                  key: cancelKey,
                  label: cancelLabel,
                  width: 150,
                  height: 64,
                  fontSize: 26,
                  background: AppColors.periwinkle,
                  onPressed: () => Navigator.of(context).pop(cancelValue),
                ),
                const SizedBox(width: 12),
                PrimaryButton(
                  key: okKey,
                  label: okLabel,
                  width: okWidth,
                  height: 64,
                  fontSize: 28,
                  onPressed: () => Navigator.of(context).pop(okValue),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

/// 「缺餐後」標籤:這一餐不會有餐後照片,不納入分析。
class _MissingAfterBadge extends StatelessWidget {
  const _MissingAfterBadge({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => Container(
    height: 48,
    padding: const EdgeInsets.symmetric(horizontal: 14),
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: AppColors.orangeText.withValues(alpha: 0.12),
      border: Border.all(color: AppColors.orangeText, width: 2),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Text(label, style: AppText.size(24, color: AppColors.orangeText)),
  );
}

/// 拍照失敗:顯示原因,可直接重試。
class CaptureErrorDialog extends StatelessWidget {
  const CaptureErrorDialog({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => Dialog(
    backgroundColor: Colors.white,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    child: SizedBox(
      width: 640,
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Image.asset(AppAssets.mascotPixelDizzy, width: 110),
                const SizedBox(width: 20),
                Expanded(
                  child: Text(
                    tr('拍照失敗'),
                    style: AppText.size(38, color: AppColors.error),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              message,
              key: const Key('capture-error'),
              style: AppText.size(26, color: Colors.black87),
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                PrimaryButton(
                  key: const Key('capture-error-cancel'),
                  label: tr('取消'),
                  width: 150,
                  height: 64,
                  fontSize: 28,
                  background: AppColors.periwinkle,
                  onPressed: () => Navigator.of(context).pop(false),
                ),
                const SizedBox(width: 12),
                PrimaryButton(
                  key: const Key('capture-error-retry'),
                  label: tr('重試'),
                  width: 170,
                  height: 64,
                  fontSize: 28,
                  onPressed: () => Navigator.of(context).pop(true),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
