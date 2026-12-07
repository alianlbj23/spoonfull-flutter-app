import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/image_quality.dart';
import '../../l10n/l10n.dart';
import '../../services/hardware/hardware_service.dart';
import '../../state/record_state.dart';
import '../widgets/app_assets.dart';
import '../widgets/buttons.dart';
import 'camera_preview_screen.dart';

/// 品質檢查不通過時使用者的選擇。
enum QualityChoice { retake, keep, cancel }

/// 拍照流程 (ARCHITECTURE.md §5.1):
/// 相機能即時預覽時 (RealSense) 開 [CameraPreviewScreen]:顯示畫面、按快門才拍,
/// 品質不佳的重拍也在同一個畫面裡完成。
/// 其他情況顯示「拍照中」→ 擷取 + 秤重 → 品質檢查不通過時提示重拍 → 回傳結果。
/// [method] 為 [CaptureMethod.file] 時改為選擇圖片檔案,重拍也沿用同一種方式。
/// 使用者取消時回傳 null;錯誤會往外丟,由呼叫端顯示。
Future<CaptureResult?> runCaptureFlow(
  BuildContext context, {
  CaptureMethod method = CaptureMethod.camera,
}) async {
  final state = context.read<RecordState>();
  if (method == CaptureMethod.camera && state.previewSupported) {
    return Navigator.of(context).push<CaptureResult?>(
      MaterialPageRoute(builder: (_) => const CameraPreviewScreen()),
    );
  }
  while (true) {
    if (!context.mounted) return null;
    final result = await _withProgress(
      context,
      state.capture(method: method),
      method,
    );
    if (result == null) return null;
    if (!state.qualityCheckEnabled || result.quality.passed) return result;
    if (!context.mounted) return result;

    final choice = await showDialog<QualityChoice>(
      context: context,
      barrierDismissible: false,
      builder: (_) => QualityWarningDialog(result: result),
    );
    switch (choice) {
      case QualityChoice.keep:
        return result;
      case QualityChoice.retake:
        await state.discardImage(result.imagePath);
        continue;
      case QualityChoice.cancel:
      case null:
        await state.discardImage(result.imagePath);
        return null;
    }
  }
}

Future<T> _withProgress<T>(
  BuildContext context,
  Future<T> future,
  CaptureMethod method,
) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  var dialogOpen = true;
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          PopScope(canPop: false, child: CaptureProgressDialog(method: method)),
    ).then((_) => dialogOpen = false),
  );
  try {
    return await future;
  } finally {
    if (dialogOpen && navigator.canPop()) navigator.pop();
  }
}

/// 「拍照與秤重中」提示。
///
/// 有秤時拍照會先等秤穩定才按快門 (實驗流程 6-4.2、U3.1),等待與拍攝都在同一次
/// [RecordState.capture] 裡,所以提示把兩件事一起說:手離開餐盤、不要動餐盒。
class CaptureProgressDialog extends StatelessWidget {
  const CaptureProgressDialog({super.key, this.method = CaptureMethod.camera});

  final CaptureMethod method;

  /// 有秤時按下快門後的提示 (等秤穩定)。
  static String get waitingForScale => tr('等待秤穩定…手請離開餐盤');

  /// [waitingForScale] 下面的第二行。
  static String get waitingForScaleDetail => tr('穩定後自動拍攝,請勿移動餐盒');

  /// 沒有秤、直接拍的提示。
  static String get shooting => tr('拍攝中,請勿移動餐盒…');

  @override
  Widget build(BuildContext context) {
    final scale = context.select<RecordState, bool>((s) => s.scaleEnabled);
    final (title, detail) = switch ((method, scale)) {
      (CaptureMethod.file, true) => (tr('選擇圖片與秤重中…'), null),
      (CaptureMethod.file, false) => (tr('請選擇圖片檔案…'), null),
      (CaptureMethod.camera, true) => (waitingForScale, waitingForScaleDetail),
      (CaptureMethod.camera, false) => (shooting, null),
    };
    return Dialog(
      key: const Key('capture-progress'),
      backgroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40, vertical: 32),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox.square(
              dimension: 56,
              child: CircularProgressIndicator(
                strokeWidth: 5,
                color: AppColors.navy,
              ),
            ),
            const SizedBox(width: 28),
            Flexible(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    key: const Key('capture-status'),
                    style: AppText.size(32, color: AppColors.navy),
                  ),
                  if (detail != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      detail,
                      key: const Key('capture-status-detail'),
                      style: AppText.size(24, color: AppColors.ticketText),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 品質檢查不通過:列出問題,可重拍或仍要使用這張照片。
class QualityWarningDialog extends StatelessWidget {
  const QualityWarningDialog({super.key, required this.result});

  final CaptureResult result;

  @override
  Widget build(BuildContext context) {
    final issues = result.quality.issues;
    return Dialog(
      backgroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: SizedBox(
        width: 720,
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Image.asset(AppAssets.mascotPixelWorried, width: 110),
                  const SizedBox(width: 20),
                  Expanded(
                    child: Text(
                      tr('照片品質不佳'),
                      key: const Key('quality-warning'),
                      style: AppText.size(38, color: AppColors.orangeText),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              for (final issue in issues)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(
                        Icons.warning_amber_rounded,
                        color: AppColors.orangeText,
                        size: 30,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          issue.message,
                          style: AppText.size(26, color: Colors.black87),
                        ),
                      ),
                    ],
                  ),
                ),
              if (result.scaleLooksEmpty &&
                  !issues.contains(QualityIssue.trayMissing))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text(
                    tr('秤上幾乎沒有重量,請確認餐盒已放在秤面上'),
                    style: AppText.size(24, color: AppColors.orangeText),
                  ),
                ),
              const SizedBox(height: 20),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  PrimaryButton(
                    key: const Key('quality-cancel'),
                    label: tr('取消'),
                    width: 130,
                    height: 64,
                    fontSize: 26,
                    background: AppColors.periwinkle,
                    onPressed: () =>
                        Navigator.of(context).pop(QualityChoice.cancel),
                  ),
                  const SizedBox(width: 12),
                  PrimaryButton(
                    key: const Key('quality-keep'),
                    label: tr('仍要使用'),
                    width: 170,
                    height: 64,
                    fontSize: 26,
                    background: AppColors.periwinkle,
                    onPressed: () =>
                        Navigator.of(context).pop(QualityChoice.keep),
                  ),
                  const SizedBox(width: 12),
                  PrimaryButton(
                    key: const Key('quality-retake'),
                    label: tr('重拍'),
                    width: 170,
                    height: 64,
                    fontSize: 28,
                    onPressed: () =>
                        Navigator.of(context).pop(QualityChoice.retake),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
