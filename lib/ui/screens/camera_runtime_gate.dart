import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../l10n/l10n.dart';
import '../../services/camera_runtime/camera_runtime_service.dart';
import '../../services/camera_runtime/camera_runtime_setup.dart';
import '../widgets/buttons.dart';

/// 位元組換成 MB (無條件進位,給畫面顯示)。
int _mb(int bytes) => (bytes / 1000000).ceil();

/// 「系統狀態」對話框的相機元件那一列;這台不需要相機元件時 null (不顯示)。
String? cameraRuntimeStatusText(CameraRuntimeState s) => switch (s.kind) {
  CameraRuntimeStateKind.notApplicable => null,
  CameraRuntimeStateKind.checking => tr('檢查中…'),
  CameraRuntimeStateKind.ready => 'v${s.version}',
  CameraRuntimeStateKind.systemDriver => tr('使用系統的驅動'),
  CameraRuntimeStateKind.notInstalled => tr('未安裝'),
  CameraRuntimeStateKind.installing => tr('安裝中 {percent}%', {
    'percent': '${((s.fraction ?? 0) * 100).floor()}',
  }),
  CameraRuntimeStateKind.unsupported => tr('不支援這版系統'),
};

/// App 啟動時擋在歡迎畫面前面:檢查相機元件,需要時全螢幕自動安裝 (設計文件 §7.3)。
/// 不需要安裝時 (大部分的啟動) 一下子就顯示 [child]。
class CameraRuntimeGate extends StatefulWidget {
  const CameraRuntimeGate({
    super.key,
    required this.createSetup,
    required this.child,
  });

  /// 只在第一次建立時呼叫一次 (換語言重畫時不會重來)。
  final CameraRuntimeSetup Function() createSetup;
  final Widget child;

  @override
  State<CameraRuntimeGate> createState() => _CameraRuntimeGateState();
}

class _CameraRuntimeGateState extends State<CameraRuntimeGate> {
  late final CameraRuntimeSetup _setup = widget.createSetup();

  @override
  void initState() {
    super.initState();
    unawaited(_setup.start());
  }

  @override
  void dispose() {
    _setup.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _setup,
    builder: (context, _) => _setup.phase == CameraSetupPhase.done
        ? widget.child
        : _CameraRuntimeScreen(setup: _setup),
  );
}

class _CameraRuntimeScreen extends StatelessWidget {
  const _CameraRuntimeScreen({required this.setup});

  final CameraRuntimeSetup setup;

  @override
  Widget build(BuildContext context) {
    final phase = setup.phase;
    final canSkip = switch (phase) {
      CameraSetupPhase.installing ||
      CameraSetupPhase.waitingForNetwork ||
      CameraSetupPhase.failed ||
      CameraSetupPhase.detecting => true,
      _ => false,
    };
    return Scaffold(
      key: const Key('camera-runtime-gate'),
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 48),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: _content(phase),
                  ),
                ),
              ),
            ),
            if (canSkip)
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: TextButton(
                  key: const Key('camera-runtime-skip'),
                  onPressed: setup.skip,
                  child: Text(
                    tr('先進入 App (相機暫時不能用)'),
                    style: AppText.size(26, color: AppColors.navy),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  List<Widget> _content(CameraSetupPhase phase) {
    Widget title(String text, {Color color = AppColors.navy}) => Text(
      text,
      textAlign: TextAlign.center,
      style: AppText.size(48, color: color),
    );
    Widget message(String text, {Key? key}) => Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Text(
        text,
        key: key,
        textAlign: TextAlign.center,
        style: AppText.size(28, color: AppColors.navy),
      ),
    );
    Widget button(String label, Key key, VoidCallback onPressed) => Padding(
      padding: const EdgeInsets.only(top: 32),
      child: PrimaryButton(
        key: key,
        label: label,
        width: 280,
        height: 80,
        fontSize: 36,
        onPressed: onPressed,
      ),
    );

    switch (phase) {
      case CameraSetupPhase.checking:
      case CameraSetupPhase.done:
        return [message(tr('檢查相機元件…'))];
      case CameraSetupPhase.installing:
        final p = setup.progress;
        final total = p?.total ?? 0;
        // 只有下載有真的進度;檢查、解開、測試可能要好幾分鐘,用會動的進度條,滿格會像當掉。
        final downloading = p != null && p.stage == CameraRuntimeStage.download;
        return [
          title(tr('正在安裝相機元件')),
          message(
            total > 0
                ? tr('第一次使用需要下載相機程式,大約 {mb} MB,請保持網路連線', {
                    'mb': '${_mb(total)}',
                  })
                : tr('第一次使用需要下載相機程式,請保持網路連線'),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 32),
            child: SizedBox(
              width: 640,
              child: LinearProgressIndicator(
                value: downloading ? p.fraction : null,
                minHeight: 18,
                color: AppColors.navy,
                backgroundColor: AppColors.arrowTint,
                borderRadius: BorderRadius.circular(9),
              ),
            ),
          ),
          if (p != null)
            message(
              key: const Key('camera-runtime-message'),
              [
                switch (p.stage) {
                  CameraRuntimeStage.download => tr('下載中'),
                  CameraRuntimeStage.verify => tr('檢查檔案'),
                  CameraRuntimeStage.extract => tr('解開檔案'),
                  CameraRuntimeStage.test => tr('測試相機程式'),
                },
                if (downloading) ...[
                  '${(p.fraction * 100).floor()}%',
                  tr('{done} / {total} MB', {
                    'done': '${p.received ~/ 1000000}',
                    'total': '${_mb(p.total)}',
                  }),
                ],
              ].join(' · '),
            ),
          if (setup.lastFailure == CameraRuntimeFailure.checksum)
            message(tr('下載的檔案不完整,重新下載中')),
        ];
      case CameraSetupPhase.waitingForNetwork:
        return [title(tr('等待網路連線…')), message(tr('網路恢復後會自動繼續'))];
      case CameraSetupPhase.failed:
        return [
          title(tr('相機元件安裝失敗'), color: AppColors.error),
          message(
            key: const Key('camera-runtime-message'),
            switch (setup.lastFailure) {
              CameraRuntimeFailure.checksum => tr('下載的檔案一直不完整,請按「重試」'),
              CameraRuntimeFailure.diskSpace => tr('儲存空間不足,還需要約 {mb} MB', {
                'mb': '${_mb(setup.shortfallBytes ?? 0)}',
              }),
              _ => tr('詳細原因已記錄在 log'),
            },
          ),
          button(
            tr('重試'),
            const Key('camera-runtime-retry'),
            () => unawaited(setup.retry()),
          ),
        ];
      case CameraSetupPhase.detecting:
        return [
          title(tr('請把相機插到藍色的 USB 孔')),
          message(tr('插上後會自動偵測')),
          if (setup.showNotFoundHint)
            message(
              key: const Key('camera-runtime-message'),
              tr(
                '還是偵測不到?請確認相機線有插緊,或換一條線、換一個藍色 USB 孔;都試過了仍不行,可能是這台機器缺少相機權限設定,請聯絡管理員',
              ),
            ),
        ];
      case CameraSetupPhase.cameraFound:
        return [
          title(tr('✅ 相機正常'), color: AppColors.success),
          message(
            key: const Key('camera-runtime-message'),
            setup.camera?.summary ?? '',
          ),
        ];
      case CameraSetupPhase.unsupported:
        return [
          title(tr('這版系統不支援自動安裝相機元件')),
          message(tr('App 的其他功能可以照常使用')),
          button(
            tr('進入 App'),
            const Key('camera-runtime-continue'),
            setup.continueFromNotice,
          ),
        ];
    }
  }
}
