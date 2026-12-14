import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../l10n/l10n.dart';
import '../../services/update_service.dart';

/// 「檢查更新」的結果說明 (白話,給現場人員看)。
String updateCheckMessage(UpdateCheckResult result) => switch (result.outcome) {
  UpdateCheckOutcome.disabled => tr('開發版不會自動更新'),
  UpdateCheckOutcome.upToDate => tr('已是最新版本'),
  UpdateCheckOutcome.ready => tr('有新版本 build {build},可以立即更新', {
    'build': result.build ?? 0,
  }),
  UpdateCheckOutcome.failed => switch (result.failure) {
    UpdateFailure.network => tr('連不到更新伺服器,請確認網路後再試'),
    UpdateFailure.checksum => tr('下載的檔案驗證失敗,請稍後再試'),
    _ => tr('檢查更新失敗,請稍後再試'),
  },
};

/// 「立即更新」沒有裝成時的說明;裝成了 (即將重新啟動) 回 null。
String? updateInstallMessage(UpdateInstallOutcome outcome) => switch (outcome) {
  UpdateInstallOutcome.installed => null,
  UpdateInstallOutcome.busy => tr('正在拍照或上傳,完成後再按「立即更新」'),
  UpdateInstallOutcome.nothingReady => tr('沒有可安裝的新版本'),
  UpdateInstallOutcome.failed => tr('更新失敗,已保留目前版本'),
};

/// 系統狀態裡的「檢查更新 / 立即更新」。
class UpdateControls extends StatefulWidget {
  const UpdateControls({
    super.key,
    required this.available,
    required this.status,
    required this.onCheck,
    required this.onInstall,
  });

  /// 已下載好的新版 build ([UpdateService.availableBuild])。
  final ValueListenable<int?> available;
  final ValueListenable<UpdateStatus> status;
  final Future<UpdateCheckResult> Function() onCheck;
  final Future<UpdateInstallOutcome> Function() onInstall;

  @override
  State<UpdateControls> createState() => _UpdateControlsState();
}

class _UpdateControlsState extends State<UpdateControls> {
  bool _working = false;
  bool _installing = false;
  String? _message;
  bool _messageIsError = false;

  Future<void> _check() async {
    setState(() {
      _working = true;
      _message = null;
    });
    final result = await widget.onCheck();
    if (!mounted) return;
    setState(() {
      _working = false;
      _message = updateCheckMessage(result);
      _messageIsError = result.outcome == UpdateCheckOutcome.failed;
    });
  }

  Future<void> _install() async {
    setState(() {
      _working = true;
      _installing = true;
      _message = null;
    });
    final outcome = await widget.onInstall();
    if (!mounted) return;
    setState(() {
      _working = false;
      _installing = false;
      _message = updateInstallMessage(outcome);
      _messageIsError = outcome == UpdateInstallOutcome.failed;
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.available, widget.status]),
      builder: (context, _) {
        final available = widget.available.value;
        final downloading = widget.status.value == UpdateStatus.downloading;
        final busy = _working || downloading;
        final text = !busy
            ? _message
            : downloading
            ? tr('下載新版本中…')
            : _installing
            ? tr('正在更新…')
            : tr('檢查中…');
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              if (busy)
                const Padding(
                  padding: EdgeInsets.only(right: 12),
                  child: SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(strokeWidth: 3),
                  ),
                ),
              Expanded(
                child: Text(
                  text ?? '',
                  key: const Key('update-message'),
                  style: AppText.size(
                    22,
                    color: _messageIsError && !busy
                        ? AppColors.error
                        : AppColors.navy,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              if (available != null)
                FilledButton.icon(
                  key: const Key('action-update-now'),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.orangeText,
                  ),
                  onPressed: busy ? null : _install,
                  icon: const Icon(Icons.system_update_alt),
                  label: Text(tr('立即更新')),
                )
              else
                OutlinedButton.icon(
                  key: const Key('action-check-update'),
                  onPressed: busy ? null : _check,
                  icon: const Icon(Icons.refresh),
                  label: Text(tr('檢查更新')),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// 新版已下載好時,畫面右上角的「有新版本 [立即更新]」。
/// 不按的話,閒置時一樣會自動安裝 ([UpdateService] 的自動更新)。
class UpdateAvailableBanner extends StatefulWidget {
  const UpdateAvailableBanner({
    super.key,
    required this.available,
    required this.status,
    required this.onInstall,
  });

  final ValueListenable<int?> available;
  final ValueListenable<UpdateStatus> status;
  final Future<UpdateInstallOutcome> Function() onInstall;

  @override
  State<UpdateAvailableBanner> createState() => _UpdateAvailableBannerState();
}

class _UpdateAvailableBannerState extends State<UpdateAvailableBanner> {
  bool _working = false;
  String? _message;
  Timer? _clear;

  Future<void> _install() async {
    setState(() {
      _working = true;
      _message = null;
    });
    final outcome = await widget.onInstall();
    if (!mounted) return;
    setState(() {
      _working = false;
      _message = updateInstallMessage(outcome);
    });
    // 說明顯示一陣子就收起,不要一直蓋住畫面
    _clear?.cancel();
    _clear = Timer(const Duration(seconds: 8), () {
      if (mounted) setState(() => _message = null);
    });
  }

  @override
  void dispose() {
    _clear?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([widget.available, widget.status]),
      builder: (context, _) {
        final build = widget.available.value;
        // 安裝中由 UpdateOverlay 蓋住整個畫面
        if (build == null || widget.status.value == UpdateStatus.installing) {
          return const SizedBox.shrink();
        }
        return Positioned(
          top: 8,
          right: 8,
          child: Material(
            key: const Key('update-banner'),
            color: Colors.white,
            elevation: 4,
            borderRadius: BorderRadius.circular(14),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 6, 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        tr('有新版本 (build {build})', {'build': build}),
                        style: AppText.size(20, color: AppColors.navy),
                      ),
                      const SizedBox(width: 12),
                      FilledButton(
                        key: const Key('banner-update-now'),
                        style: FilledButton.styleFrom(
                          backgroundColor: AppColors.orangeText,
                        ),
                        onPressed: _working ? null : _install,
                        child: Text(tr('立即更新')),
                      ),
                    ],
                  ),
                  if (_message != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4, right: 10),
                      child: SizedBox(
                        width: 360,
                        child: Text(
                          _message!,
                          key: const Key('update-banner-message'),
                          textAlign: TextAlign.right,
                          style: AppText.size(18, color: AppColors.error),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
