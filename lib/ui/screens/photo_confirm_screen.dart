import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/bed_data.dart';
import '../../data/models/image_quality.dart';
import '../../data/models/local_meal_record.dart';
import '../../data/models/meal_data.dart';
import '../../data/models/missing_after_mark.dart';
import '../../data/models/room_data.dart';
import '../../data/models/weight_reading.dart';
import '../../l10n/l10n.dart';
import '../../services/hardware/hardware_service.dart';
import '../../services/record_service.dart';
import '../../state/record_state.dart';
import '../widgets/app_assets.dart';
import '../widgets/buttons.dart';
import '../widgets/fit_translated_text.dart';
import '../widgets/numeric_keypad.dart';
import '../widgets/work_progress.dart';
import 'capture_flow.dart';
import 'record_detail_dialog.dart';

/// 預覽照片、確認重量、時段與膳食後上傳 (規格 9.3 步驟 4-6;ARCHITECTURE.md §5.1)。
class PhotoConfirmScreen extends StatefulWidget {
  const PhotoConfirmScreen({
    super.key,
    required this.room,
    required this.bed,
    required this.phase,
    required this.capture,
    this.captureMethod = CaptureMethod.camera,
  });

  final RoomData room;
  final BedData bed;
  final MealPhase phase;
  final CaptureResult capture;

  /// 這張照片的來源,重拍時沿用。
  final CaptureMethod captureMethod;

  @override
  State<PhotoConfirmScreen> createState() => _PhotoConfirmScreenState();
}

class _PhotoConfirmScreenState extends State<PhotoConfirmScreen> {
  TimeSlot? _slot;
  String? _error;
  late String _imagePath;
  String? _depthPath;
  String? _depthMetaPath;
  DateTime? _capturedAt;
  late ImageQualityReport _quality;

  /// 秤盤平面和上次空秤校正比起來動過時的提醒 (不擋上傳);沒動或沒資料為 null。
  String? _planeWarning;

  /// [_planeWarning] 的文字。[summary] 例如 `深度差 12.3 mm`。
  static String planeMovedMessage(String summary) => tr(
    '相機或秤盤的位置和上次空秤校正時不同 ({summary})。這張照樣可以上傳,請在這位之後清空秤盤重新校正。',
    {'summary': summary},
  );
  double? _weightG;
  WeightSource _weightSource = WeightSource.none;

  /// 採用中的秤讀數 (穩定資訊隨 capture_meta 上傳);手動輸入或沒有重量時為 null。
  WeightReading? _weightReading;
  String? _weightNote;
  bool _weighing = false;

  /// 秤的讀數不可信 (未穩定或幾乎沒有重量) 的原因;上傳前要使用者確認。
  String? _weightDoubt;

  /// 照服員備註 (實驗流程 6-4.7):勾選的項目 ([MealNoteTag.code]) 與自由文字。
  List<String> _noteTags = const [];
  String _noteText = '';

  /// 這個床位拍攝當天的紀錄,用來檢查「餐前只能在餐後拍攝之前重拍」。
  List<LocalMealRecord> _dayRecords = const [];
  late final RecordState _records;

  /// 已經拍過餐後還重拍餐前:那張餐後會作廢 (上傳前再問一次)。
  static String get beforeVoidsAfterMessage =>
      tr('這一餐已經拍過餐後:上傳這張餐前後,那張餐後會作廢,要重新拍餐後');

  /// 這個床位拍攝當天的「缺餐後」標記:標記了的那一餐不能拍餐後。
  List<MissingAfterMark> _dayMarks = const [];

  /// 這一餐標記了缺餐後時,不能拍餐後的說明 (實驗流程 照服員每餐步驟 8)。
  static String get afterBlockedMessage =>
      tr('這一餐已標記「缺餐後」,不能拍餐後;要拍請先回上一頁取消缺餐後');

  @override
  void initState() {
    super.initState();
    _records = context.read<RecordState>()..confirmingCapture = true;
    _slot = _records.currentTimeSlot();
    _applyCapture(widget.capture);
    if (widget.phase == MealPhase.before) _loadDayRecords();
    if (widget.phase == MealPhase.after) _loadDayMarks();
  }

  Future<void> _loadDayMarks() async {
    try {
      final marks = await _records.missingAfterMarksFor(
        widget.bed.bedId,
        _captureDay,
      );
      if (mounted) setState(() => _dayMarks = marks);
    } on Object {
      // 讀不到就留給上傳前的檢查處理。
    }
  }

  /// 目前選的時段與膳食標記了缺餐後 → 這張餐後不能上傳。
  bool get _afterBlocked {
    final slot = _slot, patientId = widget.bed.patientId;
    if (widget.phase != MealPhase.after || slot == null || patientId == null) {
      return false;
    }
    return RecordState.afterBlockedByMissingMark(
      _dayMarks,
      patientId: patientId,
      mealId: _noMealId,
      timeSlotId: slot.timeSlotId,
      day: _captureDay,
    );
  }

  DateTime get _captureDay => _capturedAt ?? DateTime.now();

  Future<void> _loadDayRecords() async {
    try {
      final records = await _records.recordsFor(widget.bed.bedId, _captureDay);
      if (mounted) setState(() => _dayRecords = records);
    } on Object {
      // 讀不到就留給上傳前的檢查處理。
    }
  }

  /// 目前選的時段已經有餐後紀錄 → 上傳這張餐前會讓那張餐後作廢 (畫面先提醒)。
  bool get _beforeBlocked {
    final slot = _slot, patientId = widget.bed.patientId;
    if (widget.phase != MealPhase.before || slot == null || patientId == null) {
      return false;
    }
    return RecordState.beforeBlockedByAfter(
      _dayRecords,
      patientId: patientId,
      mealId: _noMealId,
      timeSlotId: slot.timeSlotId,
      day: _captureDay,
    );
  }

  /// 這個畫面不選膳食 (豬肉 / 牛肉…):server 依當天菜單自己判定,上傳不帶 `meal_id`。
  /// 本機比對同一餐的餐前 / 餐後、缺餐後標記時,膳食一律用空字串。
  static const _noMealId = '';

  Future<void> _editNote() async {
    final result = await showDialog<MealNote>(
      context: context,
      builder: (_) => MealNoteDialog(tags: _noteTags, text: _noteText),
    );
    if (result == null || !mounted) return;
    setState(() {
      _noteTags = result.tags;
      _noteText = result.text;
    });
  }

  @override
  void dispose() {
    _records.confirmingCapture = false;
    super.dispose();
  }

  void _applyCapture(CaptureResult c) {
    _imagePath = c.imagePath;
    _depthPath = c.depthPath;
    _depthMetaPath = c.depthMetaPath;
    _capturedAt = c.capturedAt;
    _quality = c.quality;
    _planeWarning = c.planeDrift.moved
        ? planeMovedMessage(c.planeDrift.summary)
        : null;
    final w = c.weight;
    _weightReading = w;
    if (w != null) {
      _weightG = w.grams;
      _weightSource = c.weightSource;
      _weightNote = w.stable ? null : tr('秤未穩定,請重新秤重或手動輸入');
      if (c.scaleLooksEmpty) _weightNote = tr('秤上幾乎沒有重量');
      _weightDoubt = c.scaleLooksEmpty
          ? tr('秤上幾乎沒有重量,餐盒可能沒有放在秤面上。')
          : (w.stable ? null : tr('秤的讀數還沒穩定,這個重量可能不準。'));
    } else {
      _weightG = null;
      _weightSource = WeightSource.none;
      _weightNote = c.weightError;
      _weightDoubt = null;
    }
  }

  /// 秤有啟用卻沒有可信的重量時,先問過使用者再上傳。回傳是否繼續。
  Future<bool> _confirmWeight() async {
    final doubt = _weightReading != null
        ? _weightDoubt
        : (_weightG == null && _records.scaleEnabled ? tr('這筆紀錄沒有重量。') : null);
    if (doubt == null) return true;
    final proceed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => WeightWarningDialog(message: doubt),
    );
    return proceed ?? false;
  }

  Future<void> _retake() async {
    final state = context.read<RecordState>();
    try {
      final capture = await runCaptureFlow(
        context,
        method: widget.captureMethod,
      );
      if (capture == null) return;
      await state.discardImage(_imagePath);
      if (!mounted) return;
      setState(() {
        _applyCapture(capture);
        _error = null;
      });
    } on Object catch (e) {
      if (mounted) setState(() => _error = state.errorMessage(e));
    }
  }

  Future<void> _reweigh() async {
    final state = context.read<RecordState>();
    setState(() {
      _weighing = true;
      _weightNote = null;
    });
    try {
      final w = await state.readWeight();
      if (!mounted) return;
      setState(() {
        if (w == null) {
          _weightNote = tr('沒有讀到秤的數值');
        } else {
          _weightG = w.grams;
          _weightSource = state.scaleWeightSource;
          _weightReading = w;
          _weightNote = w.stable ? null : tr('秤未穩定,請再試一次');
          _weightDoubt = w.stable ? null : tr('秤的讀數還沒穩定,這個重量可能不準。');
        }
      });
    } on Object catch (e) {
      if (mounted) setState(() => _weightNote = state.errorMessage(e));
    } finally {
      if (mounted) setState(() => _weighing = false);
    }
  }

  Future<void> _enterWeight() async {
    final initial = _weightG == null ? '' : _weightG!.round().toString();
    final value = await showNumericKeypad(
      context,
      initial: initial,
      maxLength: 5,
    );
    if (value == null) return;
    final grams = double.tryParse(value);
    setState(() {
      _weightReading = null;
      if (grams == null) {
        _weightG = null;
        _weightSource = WeightSource.none;
      } else {
        _weightG = grams;
        _weightSource = WeightSource.manual;
      }
      _weightNote = null;
      _weightDoubt = null;
    });
  }

  Future<void> _upload() async {
    final state = context.read<RecordState>();
    final slot = _slot;
    if (slot == null) {
      setState(() => _error = tr('請選擇用餐時段'));
      return;
    }
    const MealData? meal = null;
    setState(() => _error = null);
    // 重拍規則:已經有餐後還重拍餐前 → 那張餐後作廢,要重拍。上傳前重新查一次
    // 本機紀錄,有的話先問過才繼續。
    var voidAfter = const <LocalMealRecord>[];
    if (widget.phase == MealPhase.before) {
      voidAfter = await state.afterRecordsToVoid(
        bed: widget.bed,
        meal: meal,
        slot: slot,
        day: _captureDay,
      );
      if (!mounted) return;
      if (voidAfter.isNotEmpty) {
        final proceed = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => const VoidAfterDialog(),
        );
        if (proceed != true || !mounted) return;
      }
    }
    // 標記了缺餐後的一餐不能拍餐後 (要先取消標記)。上傳前重新查一次。
    if (widget.phase == MealPhase.after) {
      final blocked = await state.afterBlockedByMark(
        bed: widget.bed,
        meal: meal,
        slot: slot,
        day: _captureDay,
      );
      if (!mounted) return;
      if (blocked) {
        setState(() => _error = afterBlockedMessage);
        unawaited(_loadDayMarks());
        return;
      }
    }
    if (!await _confirmWeight() || !mounted) return;
    try {
      final outcome = await state.upload(
        bed: widget.bed,
        meal: meal,
        slot: slot,
        phase: widget.phase,
        imagePath: _imagePath,
        depthPath: _depthPath,
        depthMetaPath: _depthMetaPath,
        captureTime: _capturedAt,
        weightG: _weightG,
        weightSource: _weightSource,
        weightReading: _weightReading,
        quality: _quality,
        noteTags: _noteTags,
        note: _noteText,
        voidAfter: voidAfter,
      );
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => UploadResultDialog(outcome: outcome),
      );
      if (!mounted) return;
      // 完成後返回病房列表 (主畫面)
      Navigator.of(context).popUntil((r) => r.isFirst);
    } on Object catch (e) {
      // 本機驗證失敗 → 立即顯示,讓使用者重新拍攝
      if (mounted) setState(() => _error = state.errorMessage(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<RecordState>();
    final bed = widget.bed;
    final busy = state.uploading || state.capturing || _weighing;
    final error = _error ?? (_afterBlocked ? afterBlockedMessage : null);
    final noteSummary = LocalMealRecord.describeNote(_noteTags, _noteText);

    // 上傳 / 拍照 / 秤重進行中不能離開:返回會刪掉正在上傳的照片。
    return PopScope(
      canPop: !busy,
      child: Scaffold(
        backgroundColor: Colors.white,
        body: Stack(
          children: [
            Positioned(
              left: 25,
              top: 23,
              child: Opacity(
                opacity: busy ? 0.45 : 1,
                child: BackTile(
                  width: 110,
                  height: 108,
                  onTap: () async {
                    if (busy) return;
                    await state.discardImage(_imagePath);
                    if (context.mounted) Navigator.of(context).pop();
                  },
                ),
              ),
            ),
            Positioned(
              left: 25,
              top: 150,
              width: 470,
              height: 420,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: ColoredBox(
                  color: AppColors.periwinkleLight.withValues(alpha: 0.4),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Image.file(
                        File(_imagePath),
                        key: ValueKey(_imagePath),
                        fit: BoxFit.contain,
                        errorBuilder: (_, _, _) => const Center(
                          child: Icon(Icons.broken_image_outlined, size: 80),
                        ),
                      ),
                      if (!_quality.passed)
                        Positioned(
                          left: 0,
                          right: 0,
                          top: 0,
                          child: _QualityBanner(issues: _quality.issues),
                        ),
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: _WeightBar(
                          grams: _weightG,
                          source: _weightSource,
                          note: _weightNote,
                          scaleEnabled: state.scaleEnabled,
                          weighing: _weighing,
                          onReweigh: busy ? null : _reweigh,
                          onManual: busy ? null : _enterWeight,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Positioned(
              left: 160,
              top: 40,
              right: 20,
              child: fitTranslatedText(
                Text(
                  tr('確認照片與餐別'),
                  style: AppText.size(44, color: AppColors.navy).copyWith(
                    letterSpacing: L10n.current == AppLanguage.zhTW ? 4 : 0,
                  ),
                ),
              ),
            ),
            Positioned(
              left: 520,
              top: 150,
              right: 24,
              bottom: 16,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _InfoLine(
                    '${widget.room.roomName}  ${bed.bedName}  '
                    '${bed.patientName ?? ''}',
                  ),
                  const SizedBox(height: 6),
                  _Chip(label: widget.phase.label, selected: true, onTap: null),
                  const SizedBox(height: 14),
                  // 時段很多時可以捲動,「重拍 / 上傳」固定留在底部。
                  Expanded(
                    child: SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _SectionTitle(tr('用餐時段')),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final s in state.timeSlots)
                                _Chip(
                                  label:
                                      '${s.inferredMealType.label} ${s.timeSlotName}',
                                  selected: s.timeSlotId == _slot?.timeSlotId,
                                  onTap: () => setState(() {
                                    _error = null;
                                    _slot = s;
                                  }),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (_planeWarning != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        _planeWarning!,
                        key: const Key('plane-warning'),
                        style: AppText.size(18, color: AppColors.orangeText),
                      ),
                    ),
                  if (_beforeBlocked)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        beforeVoidsAfterMessage,
                        key: const Key('before-voids-after'),
                        style: AppText.size(18, color: AppColors.orangeText),
                      ),
                    ),
                  if (state.uploading)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 10),
                      child: WorkProgress(
                        key: Key('upload-progress'),
                        width: double.infinity,
                        fontSize: 20,
                      ),
                    ),
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        error,
                        key: const Key('upload-error'),
                        style: AppText.size(22, color: AppColors.error),
                      ),
                    ),
                  if (noteSummary.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        tr('備註:{note}', {'note': noteSummary}),
                        key: const Key('note-summary'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.size(20, color: AppColors.ticketText),
                      ),
                    ),
                  Row(
                    children: [
                      PrimaryButton(
                        key: const Key('retake'),
                        label: tr('重拍'),
                        width: 124,
                        height: 78,
                        fontSize: 32,
                        background: AppColors.periwinkle,
                        onPressed: busy ? null : _retake,
                      ),
                      const SizedBox(width: 10),
                      PrimaryButton(
                        key: const Key('note-button'),
                        label: noteSummary.isEmpty ? tr('備註') : tr('備註 ✓'),
                        width: 124,
                        height: 78,
                        fontSize: noteSummary.isEmpty ? 32 : 28,
                        background: noteSummary.isEmpty
                            ? AppColors.periwinkle
                            : AppColors.ticketText,
                        onPressed: busy ? null : _editNote,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: PrimaryButton(
                          key: const Key('upload'),
                          label: tr('上傳'),
                          height: 78,
                          fontSize: 38,
                          loading: state.uploading,
                          onPressed: busy ? null : _upload,
                        ),
                      ),
                    ],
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

/// 上傳前的重量提醒:秤的讀數不可信或沒有重量時,讓使用者決定要不要照樣上傳。
class WeightWarningDialog extends StatelessWidget {
  const WeightWarningDialog({super.key, required this.message});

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
            Text(
              tr('請確認重量'),
              key: const Key('weight-warning'),
              style: AppText.size(38, color: AppColors.orangeText),
            ),
            const SizedBox(height: 12),
            Text(
              '$message\n${tr('可以返回重新秤重或手動輸入,也可以照樣上傳。')}',
              style: AppText.size(26, color: Colors.black87),
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                PrimaryButton(
                  key: const Key('weight-warning-back'),
                  label: tr('返回'),
                  width: 170,
                  height: 64,
                  fontSize: 28,
                  onPressed: () => Navigator.of(context).pop(false),
                ),
                const SizedBox(width: 12),
                PrimaryButton(
                  key: const Key('weight-warning-upload'),
                  label: tr('照樣上傳'),
                  width: 190,
                  height: 64,
                  fontSize: 26,
                  background: AppColors.periwinkle,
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

/// 照片上方的品質警示 (使用者選擇「仍要使用」時提醒)。
class _QualityBanner extends StatelessWidget {
  const _QualityBanner({required this.issues});
  final List<QualityIssue> issues;

  /// 橫幅上的短標題 ([QualityIssue.message] 逗號前的那一段)。
  static String _shortLabel(QualityIssue issue) => switch (issue) {
    QualityIssue.tooDark => tr('照片過暗'),
    QualityIssue.tooBright => tr('照片過亮'),
    QualityIssue.blurry => tr('照片模糊'),
    QualityIssue.trayMissing => tr('畫面中沒有餐盒'),
  };

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: AppColors.orangeText.withValues(alpha: 0.9),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          const Icon(
            Icons.warning_amber_rounded,
            color: Colors.white,
            size: 24,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              issues.map(_shortLabel).join(tr('、')),
              key: const Key('quality-banner'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppText.size(20, color: Colors.white),
            ),
          ),
        ],
      ),
    ),
  );
}

/// 照片下方的重量列:顯示秤的讀數 / 手動輸入值,並可重新秤重或手動輸入。
class _WeightBar extends StatelessWidget {
  const _WeightBar({
    required this.grams,
    required this.source,
    required this.note,
    required this.scaleEnabled,
    required this.weighing,
    required this.onReweigh,
    required this.onManual,
  });

  final double? grams;
  final WeightSource source;
  final String? note;
  final bool scaleEnabled;
  final bool weighing;
  final VoidCallback? onReweigh;
  final VoidCallback? onManual;

  @override
  Widget build(BuildContext context) {
    final sourceLabel = switch (source) {
      WeightSource.scale => tr('秤'),
      WeightSource.manual => tr('手動'),
      WeightSource.dummy => tr('模擬'),
      WeightSource.none => '',
    };
    final text = grams == null
        ? (scaleEnabled ? tr('未取得重量') : tr('未秤重'))
        : '${grams!.toStringAsFixed(0)} g';
    return ColoredBox(
      color: Colors.black.withValues(alpha: 0.55),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.scale_rounded, color: Colors.white, size: 28),
                const SizedBox(width: 8),
                // 讀數與來源標籤佔剩下的寬度,放不下時縮小,不擠掉右邊的按鈕。
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            text,
                            key: const Key('weight-value'),
                            style: AppText.size(30, color: Colors.white),
                          ),
                          if (sourceLabel.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.25),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                sourceLabel,
                                style: AppText.size(18, color: Colors.white),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
                if (scaleEnabled)
                  _SmallButton(
                    key: const Key('reweigh'),
                    label: tr('重新秤重'),
                    loading: weighing,
                    onTap: onReweigh,
                  ),
                const SizedBox(width: 8),
                _SmallButton(
                  key: const Key('weight-manual'),
                  label: tr('手動輸入'),
                  onTap: onManual,
                ),
              ],
            ),
            if (note != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  note!,
                  key: const Key('weight-note'),
                  style: AppText.size(18, color: AppColors.ticketYellow),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SmallButton extends StatelessWidget {
  const _SmallButton({
    super.key,
    required this.label,
    required this.onTap,
    this.loading = false,
  });

  final String label;
  final VoidCallback? onTap;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(10);
    return Material(
      color: Colors.white.withValues(alpha: onTap == null ? 0.5 : 0.92),
      borderRadius: radius,
      child: InkWell(
        borderRadius: radius,
        onTap: loading ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: loading
              ? const SizedBox.square(
                  dimension: 22,
                  child: CircularProgressIndicator(strokeWidth: 3),
                )
              // 中文四個字約 80 px;其他語言的字比較長,超過上限就縮小,不把讀數擠出框外。
              : ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 122),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label,
                      style: AppText.size(20, color: AppColors.navy),
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}

class _InfoLine extends StatelessWidget {
  const _InfoLine(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: AppText.size(30, color: AppColors.ticketText),
  );
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Text(text, style: AppText.size(24, color: AppColors.navy)),
  );
}

class _Chip extends StatelessWidget {
  const _Chip({
    super.key,
    required this.label,
    required this.selected,
    this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(24);
    return Material(
      color: selected ? AppColors.navy : Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: const BorderSide(color: AppColors.navy, width: 2),
      ),
      child: InkWell(
        borderRadius: radius,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          child: Text(
            label,
            style: AppText.size(
              22,
              color: selected ? Colors.white : AppColors.navy,
            ),
          ),
        ),
      ),
    );
  }
}

/// 已經拍過餐後還要上傳餐前:確認要讓那張餐後作廢。「確定」回傳 true。
class VoidAfterDialog extends StatelessWidget {
  const VoidAfterDialog({super.key});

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
              tr('餐後會作廢'),
              key: const Key('void-after-dialog'),
              style: AppText.size(38, color: AppColors.orangeText),
            ),
            const SizedBox(height: 12),
            Text(
              tr('這一餐已經拍過餐後。上傳這張餐前之後,那張餐後會作廢,要重新拍餐後。\n確定要上傳嗎?'),
              style: AppText.size(26, color: Colors.black87),
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                PrimaryButton(
                  key: const Key('void-after-cancel'),
                  label: tr('取消'),
                  width: 150,
                  height: 64,
                  fontSize: 26,
                  background: AppColors.periwinkle,
                  onPressed: () => Navigator.of(context).pop(false),
                ),
                const SizedBox(width: 12),
                PrimaryButton(
                  key: const Key('void-after-ok'),
                  label: tr('確定'),
                  width: 150,
                  height: 64,
                  fontSize: 26,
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

/// 備註對話框的結果:勾選的項目 ([MealNoteTag.code]) 與自由文字。
typedef MealNote = ({List<String> tags, String text});

/// 備註 (實驗流程 6-4.7):快速勾選常見狀況 (可複選),也可以自己寫。都可以不填。
/// 按「確定」回傳 [MealNote],取消時為 null。
class MealNoteDialog extends StatefulWidget {
  const MealNoteDialog({super.key, this.tags = const [], this.text = ''});

  final List<String> tags;
  final String text;

  /// 自由文字的長度上限。
  static const maxTextLength = 100;

  @override
  State<MealNoteDialog> createState() => _MealNoteDialogState();
}

class _MealNoteDialogState extends State<MealNoteDialog> {
  late final Set<String> _selected = {...widget.tags};
  late final TextEditingController _text = TextEditingController(
    text: widget.text,
  );

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _done() {
    // 依固定順序輸出,不受點選先後影響;不認得的舊代碼保留在最後。
    final known = [
      for (final t in MealNoteTag.values)
        if (_selected.contains(t.code)) t.code,
    ];
    final unknown = _selected.where((c) => !known.contains(c));
    Navigator.of(context)
        .pop<MealNote>((tags: [...known, ...unknown], text: _text.text.trim()));
  }

  @override
  Widget build(BuildContext context) => Dialog(
    backgroundColor: Colors.white,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    child: SizedBox(
      width: 760,
      // 選項與文字欄可以捲動,按鈕固定在下面:其他語言的選項比較長、行數比較多,
      // 整個一起捲的話「取消 / 確定」會被擠到螢幕外。
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tr('備註(可不填,可複選)'),
                      key: const Key('note-dialog'),
                      style: AppText.size(34, color: AppColors.navy),
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        for (final t in MealNoteTag.values)
                          _Chip(
                            key: Key('note-chip-${t.code}'),
                            label: t.label,
                            selected: _selected.contains(t.code),
                            onTap: () => setState(() {
                              if (!_selected.remove(t.code)) {
                                _selected.add(t.code);
                              }
                            }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      key: const Key('note-text'),
                      controller: _text,
                      maxLength: MealNoteDialog.maxTextLength,
                      style: const TextStyle(fontSize: 24),
                      decoration: InputDecoration(
                        hintText: tr('其他狀況(可不填)'),
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                PrimaryButton(
                  key: const Key('note-clear'),
                  label: tr('清除'),
                  width: 130,
                  height: 64,
                  fontSize: 26,
                  background: AppColors.periwinkle,
                  onPressed: () => setState(() {
                    _selected.clear();
                    _text.clear();
                  }),
                ),
                const Spacer(),
                PrimaryButton(
                  key: const Key('note-cancel'),
                  label: tr('取消'),
                  width: 130,
                  height: 64,
                  fontSize: 26,
                  background: AppColors.periwinkle,
                  onPressed: () => Navigator.of(context).pop(),
                ),
                const SizedBox(width: 12),
                PrimaryButton(
                  key: const Key('note-ok'),
                  label: tr('確定'),
                  width: 170,
                  height: 64,
                  fontSize: 28,
                  onPressed: _done,
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

/// 上傳結果。標題明確分成三種 (實驗流程 6-4.2「等畫面顯示上傳成功才算完成」):
/// 「上傳成功」— server 已收下,並顯示 AI 辨識結果;
/// 「已存在機台,連線後自動上傳」— 還沒送到 server,排在離線佇列;
/// 「上傳失敗」— server 拒收,下面顯示原因。
/// 餐後紀錄另外提醒湯汁灑到秤盤要先擦乾 (6-4.9)。
class UploadResultDialog extends StatelessWidget {
  const UploadResultDialog({super.key, required this.outcome});

  final UploadOutcome outcome;

  static String get syncedTitle => tr('上傳成功');
  static String get queuedTitle => tr('已存在機台,連線後自動上傳');
  static String get failedTitle => tr('上傳失敗');
  static String get spillReminder => tr('湯汁灑到秤盤請先擦乾,再進行下一位');

  @override
  Widget build(BuildContext context) {
    final (mascot, color, title) = switch (outcome.status) {
      UploadOutcomeStatus.synced => (
        AppAssets.mascotPixelHappy,
        AppColors.success,
        syncedTitle,
      ),
      UploadOutcomeStatus.queued => (
        AppAssets.mascotPixelWorried,
        AppColors.orangeText,
        queuedTitle,
      ),
      UploadOutcomeStatus.failed => (
        AppAssets.mascotPixelDizzy,
        AppColors.error,
        failedTitle,
      ),
    };
    final weight = outcome.record.weightG;
    final detail = outcome.message == title ? null : outcome.message;
    final spill =
        outcome.record.beforeAfter == MealPhase.after &&
        outcome.status != UploadOutcomeStatus.failed;
    return Dialog(
      backgroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: SizedBox(
        width: 680,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Image.asset(mascot, width: 110),
                  const SizedBox(width: 20),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          key: const Key('upload-result-message'),
                          style: AppText.size(34, color: color),
                        ),
                        if (detail != null)
                          Text(
                            detail,
                            key: const Key('upload-result-detail'),
                            style: AppText.size(22, color: Colors.black87),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              if (weight != null) ...[
                const SizedBox(height: 8),
                Text(
                  tr('整盤重量 {g} g', {'g': weight.toStringAsFixed(0)}),
                  style: AppText.size(24, color: AppColors.navy),
                ),
              ],
              if (outcome.status == UploadOutcomeStatus.synced) ...[
                const SizedBox(height: 12),
                AiResultView(record: outcome.record),
              ],
              if (spill) ...[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.ticketYellow.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.cleaning_services_rounded,
                        color: AppColors.orangeText,
                        size: 28,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          spillReminder,
                          key: const Key('spill-reminder'),
                          style: AppText.size(24, color: Colors.black87),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 18),
              PrimaryButton(
                key: const Key('upload-done'),
                label: tr('完成'),
                width: 240,
                height: 72,
                fontSize: 36,
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
