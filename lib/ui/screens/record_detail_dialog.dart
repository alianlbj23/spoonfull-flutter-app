import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../core/utils/time_utils.dart';
import '../../data/models/local_meal_record.dart';
import '../../data/models/weight_reading.dart';
import '../../l10n/date_format.dart';
import '../../l10n/l10n.dart';
import '../../state/record_state.dart';
import '../widgets/buttons.dart';

/// 單筆紀錄:照片、同步狀態、AI 辨識結果,失敗時可重新上傳。
class RecordDetailDialog extends StatelessWidget {
  const RecordDetailDialog({
    super.key,
    required this.record,
    required this.title,
  });

  final LocalMealRecord record;
  final String title;

  @override
  Widget build(BuildContext context) {
    final (syncLabel, syncColor) = switch (record.syncStatus) {
      SyncStatus.synced => (tr('已上傳'), AppColors.success),
      SyncStatus.pending => (tr('等待上傳'), AppColors.orangeText),
      SyncStatus.failed => (tr('上傳失敗'), AppColors.error),
    };
    final time = formatAppDateTime(fromUnix(record.captureTime));

    return Dialog(
      backgroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: SizedBox(
        width: 880,
        height: 500,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: ColoredBox(
                    color: AppColors.periwinkleLight.withValues(alpha: 0.4),
                    child: Image.file(
                      File(record.imagePath),
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) => const Center(
                        child: Icon(Icons.broken_image_outlined, size: 72),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 24),
              SizedBox(
                width: 360,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // 內容多 (備註、錯誤、AI 結果) 時可以捲動,按鈕固定在底部。
                    Expanded(
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              style: AppText.size(40, color: AppColors.navy),
                            ),
                            const SizedBox(height: 8),
                            _kv(tr('拍攝時間'), time),
                            _kv(tr('同步狀態'), syncLabel, color: syncColor),
                            if (record.bedMismatch || record.assignmentMismatch)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 3,
                                ),
                                child: Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  children: [
                                    if (record.bedMismatch)
                                      MismatchBadge(
                                        key: const Key('badge-bed-mismatch'),
                                        label: tr('床位與住民不符'),
                                      ),
                                    if (record.assignmentMismatch)
                                      MismatchBadge(
                                        key: const Key(
                                          'badge-assignment-mismatch',
                                        ),
                                        label: tr('非指派膳食'),
                                      ),
                                  ],
                                ),
                              ),
                            if (record.recordId != null)
                              _kv(tr('紀錄編號'), record.recordId!),
                            if (record.weightG != null)
                              _kv(
                                tr('整盤重量'),
                                record.weightSource == WeightSource.manual
                                    ? tr('{g} g (手動)', {
                                        'g': record.weightG!.toStringAsFixed(0),
                                      })
                                    : '${record.weightG!.toStringAsFixed(0)} g',
                              ),
                            if (record.hasNote)
                              KeyedSubtree(
                                key: const Key('record-note'),
                                child: _kv(
                                  tr('備註'),
                                  record.noteSummary,
                                  maxLines: 3,
                                ),
                              ),
                            if (record.errorMessage != null)
                              _kv(
                                tr('錯誤'),
                                record.errorMessage!,
                                color: AppColors.error,
                              ),
                            const Divider(height: 24),
                            AiResultView(record: record),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        if (record.syncStatus == SyncStatus.failed) ...[
                          _RetryButton(record: record),
                          const SizedBox(width: 12),
                        ],
                        PrimaryButton(
                          label: tr('關閉'),
                          width: 130,
                          height: 64,
                          fontSize: 28,
                          background: AppColors.periwinkle,
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static Widget _kv(String k, String v, {Color? color, int? maxLines}) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: L10n.current == AppLanguage.zhTW ? 110 : 160,
              child: Padding(
                padding: EdgeInsets.only(
                  right: L10n.current == AppLanguage.zhTW ? 0 : 8,
                ),
                child: Text(k, style: AppText.size(20, color: AppColors.navy)),
              ),
            ),
            Expanded(
              child: Text(
                v,
                maxLines: maxLines,
                overflow: maxLines == null ? null : TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 20,
                  color: color ?? Colors.black87,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      );
}

/// server 收下紀錄但標記有問題 (bed_mismatch / assignment_mismatch) 的小標籤。
class MismatchBadge extends StatelessWidget {
  const MismatchBadge({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(
      color: AppColors.orangeText.withValues(alpha: 0.12),
      border: Border.all(color: AppColors.orangeText),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(
          Icons.warning_amber_rounded,
          size: 16,
          color: AppColors.orangeText,
        ),
        const SizedBox(width: 4),
        Text(
          label,
          style: const TextStyle(
            fontSize: 16,
            color: AppColors.orangeText,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );
}

/// AI 辨識結果 (has_food / has_person / leftover / confidence / note)。
class AiResultView extends StatelessWidget {
  const AiResultView({super.key, required this.record});

  final LocalMealRecord record;

  @override
  Widget build(BuildContext context) {
    final ai = record.aiResult;
    final status = switch (record.aiStatus) {
      AiStatus.pending => tr('AI 辨識:等待辨識'),
      AiStatus.processing => tr('AI 辨識:辨識中'),
      AiStatus.completed => tr('AI 辨識:辨識完成'),
      AiStatus.failed => tr('AI 辨識:辨識失敗'),
    };
    String yesNo(bool? v) => v == null ? '—' : (v ? tr('是') : tr('否'));

    return Column(
      key: const Key('ai-result'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(status, style: AppText.size(24, color: AppColors.navy)),
        if (ai != null) ...[
          const SizedBox(height: 6),
          if (ai.leftoverPercentage != null)
            _Meter(
              label: tr('剩餘量'),
              value: ai.leftoverPercentage! / 100,
              text: '${ai.leftoverPercentage!.toStringAsFixed(0)}%',
            ),
          if (ai.confidence != null)
            _Meter(
              label: tr('信心度'),
              value: ai.confidence!,
              text: '${(ai.confidence! * 100).toStringAsFixed(0)}%',
            ),
          Text(
            tr('偵測到食物:{food}   偵測到人員:{person}', {
              'food': yesNo(ai.hasFood),
              'person': yesNo(ai.hasPerson),
            }),
            style: const TextStyle(fontSize: 18),
          ),
          if (ai.note != null && ai.note!.isNotEmpty)
            Text(
              tr('備註:{note}', {'note': ai.note}),
              style: const TextStyle(fontSize: 18),
            ),
        ],
      ],
    );
  }
}

class _Meter extends StatelessWidget {
  const _Meter({required this.label, required this.value, required this.text});

  final String label;
  final double value;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      children: [
        SizedBox(
          width: L10n.current == AppLanguage.zhTW ? 80 : 140,
          child: Padding(
            padding: EdgeInsets.only(
              right: L10n.current == AppLanguage.zhTW ? 0 : 8,
            ),
            child: Text(label, style: const TextStyle(fontSize: 18)),
          ),
        ),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: value.clamp(0, 1),
              minHeight: 12,
              color: AppColors.blueButtonTop,
              backgroundColor: AppColors.periwinkleLight.withValues(alpha: 0.5),
            ),
          ),
        ),
        SizedBox(
          width: 60,
          child: Text(
            text,
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    ),
  );
}

/// 「重新上傳」:放回佇列後就關閉對話框,實際上傳在背景進行。
class _RetryButton extends StatefulWidget {
  const _RetryButton({required this.record});

  final LocalMealRecord record;

  @override
  State<_RetryButton> createState() => _RetryButtonState();
}

class _RetryButtonState extends State<_RetryButton> {
  bool _busy = false;

  Future<void> _retry() async {
    final state = context.read<RecordState>();
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      await state.retry(widget.record);
      navigator.pop();
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(state.errorMessage(e))));
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PrimaryButton(
    key: const Key('retry-upload'),
    label: tr('重新上傳'),
    width: 170,
    height: 64,
    fontSize: 28,
    loading: _busy,
    onPressed: _busy ? null : _retry,
  );
}
