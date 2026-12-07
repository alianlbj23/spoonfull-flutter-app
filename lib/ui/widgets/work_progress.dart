import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../data/api/api_client.dart' as api;
import '../../l10n/l10n.dart';

/// 拍攝 + 上傳的進度條 (校正、用餐紀錄上傳)。
///
/// 進度分三段:
/// * 拍攝 (只有給 [captureEstimate] 時才有):相機不回報進度,依預估時間從 0 走到
///   [_captureShare],時間到了就停在那裡等;
/// * 上傳:依實際送出的位元組 ([api.uploadProgress]);
/// * 等 server 回應:停在 [_sentShare],回應回來畫面就會換掉。
class WorkProgress extends StatefulWidget {
  const WorkProgress({
    super.key,
    this.captureEstimate,
    this.width = 520,
    this.fontSize = 26,
    this.progress,
  });

  /// 拍攝大概要多久;null 表示沒有拍攝這一段 (已經拍好,只剩上傳)。
  final Duration? captureEstimate;
  final double width;
  final double fontSize;

  /// 測試用:改用這個進度來源。
  final ValueListenable<double?>? progress;

  static const _captureShare = 0.3;
  static const _sentShare = 0.95;

  @override
  State<WorkProgress> createState() => _WorkProgressState();
}

class _WorkProgressState extends State<WorkProgress>
    with SingleTickerProviderStateMixin {
  late final AnimationController _capture;

  /// 這次已經開始上傳過 (上傳結束、進度變回 null 之後不要退回拍攝那一段)。
  bool _uploadSeen = false;

  ValueListenable<double?> get _progress =>
      widget.progress ?? api.uploadProgress;

  @override
  void initState() {
    super.initState();
    _capture = AnimationController(
      vsync: this,
      duration: widget.captureEstimate ?? Duration.zero,
    );
    if (widget.captureEstimate != null) _capture.forward();
  }

  @override
  void dispose() {
    _capture.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([_capture, _progress]),
      builder: (context, _) {
        final sent = _progress.value;
        if (sent != null) _uploadSeen = true;
        final hasCapture = widget.captureEstimate != null;
        final base = hasCapture ? WorkProgress._captureShare : 0.0;
        final double value;
        final String label;
        if (sent == null && !_uploadSeen) {
          value = hasCapture ? _capture.value * base : 0;
          label = hasCapture ? tr('拍攝中…') : tr('準備上傳…');
        } else if (sent != null && sent < 1) {
          value = base + (WorkProgress._sentShare - base) * sent;
          label = tr('上傳中 {percent}%', {'percent': (sent * 100).round()});
        } else {
          value = WorkProgress._sentShare;
          label = tr('等待伺服器回應…');
        }
        return SizedBox(
          width: widget.width,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(9),
                child: LinearProgressIndicator(
                  key: const Key('work-progress-bar'),
                  value: value,
                  minHeight: 18,
                  color: AppColors.navy,
                  backgroundColor: AppColors.periwinkleLight,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                label,
                key: const Key('work-progress-label'),
                textAlign: TextAlign.center,
                style: AppText.size(widget.fontSize, color: AppColors.navy),
              ),
            ],
          ),
        );
      },
    );
  }
}
