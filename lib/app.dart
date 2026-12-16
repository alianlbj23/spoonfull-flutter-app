import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';

import 'core/theme/app_theme.dart';
import 'l10n/l10n.dart';
import 'services/app_services.dart';
import 'services/camera_runtime/camera_runtime_setup.dart';
import 'services/hardware/camera_service.dart';
import 'state/device_state.dart';
import 'state/hardware_state.dart';
import 'state/record_state.dart';
import 'state/sync_state.dart';
import 'ui/screens/camera_runtime_gate.dart';
import 'ui/screens/welcome_screen.dart';
import 'ui/widgets/design_canvas.dart';
import 'ui/widgets/update_controls.dart';
import 'ui/widgets/update_overlay.dart';

class SpoonfullApp extends StatelessWidget {
  const SpoonfullApp({super.key, required this.services});

  final AppServices services;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        Provider<AppServices>.value(value: services),
        // lazy: false — 啟動流程與下面的 isBusy 不能等到有畫面讀取才接上。
        ChangeNotifierProvider(
          lazy: false,
          create: (_) => DeviceState(services)..initialize(),
        ),
        ChangeNotifierProvider(create: (_) => SyncState(services)),
        ChangeNotifierProvider(
          lazy: false,
          create: (_) {
            final records = RecordState(services)..loadAll();
            // 拍照、上傳中或照片還在等確認時不安裝更新
            services.updates.isBusy = () =>
                records.capturing ||
                records.uploading ||
                records.confirmingCapture;
            return records;
          },
        ),
        ChangeNotifierProvider(create: (_) => HardwareState(services)),
      ],
      child: ValueListenableBuilder<AppLanguage>(
        valueListenable: L10n.language,
        builder: (context, language, _) => _app(language),
      ),
    );
  }

  /// 首頁前面先檢查相機元件,需要時自動安裝 (設計文件 §7)。
  Widget _home() {
    final runtime = services.cameraRuntime;
    if (runtime == null) return const WelcomeScreen();
    return CameraRuntimeGate(
      createSetup: () {
        final camera = services.storage.hardwareConfig.camera;
        return CameraRuntimeSetup(
          installer: runtime,
          connectivity: services.connectivity,
          source: camera.source,
          // 裝好之後才建立,才會用到剛裝好的 Python
          probe: () => RealSenseCameraService(
            camera,
            runtimePython: runtime.sessionPython,
          ).probe(),
          systemProbe: () => RealSenseCameraService(camera).probe(),
        );
      },
      child: const WelcomeScreen(),
    );
  }

  Widget _app(AppLanguage language) {
    return LanguageScope(
      language: language,
      child: MaterialApp(
        title: 'Spoonfull',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light,
        locale: language.locale,
        supportedLocales: [for (final l in AppLanguage.values) l.locale],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        builder: (context, child) => Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) => services.updates.noteActivity(),
          child: DesignCanvas(
            child: Stack(
              children: [
                child!,
                UpdateAvailableBanner(
                  available: services.updates.availableBuild,
                  status: services.updates.status,
                  onInstall: services.updates.installNow,
                ),
                UpdateOverlay(status: services.updates.status),
              ],
            ),
          ),
        ),
        home: _home(),
      ),
    );
  }
}

/// 介面語言改變時讓底下所有畫面重畫。
///
/// 畫面上的文字是 build 時用 `tr()` 查出來的,不依賴任何 InheritedWidget,
/// 所以換語言後要逐一把現有的 element 標成需要重建 (已開啟的頁面、對話框都包含在內)。
class LanguageScope extends StatefulWidget {
  const LanguageScope({super.key, required this.language, required this.child});

  final AppLanguage language;
  final Widget child;

  @override
  State<LanguageScope> createState() => _LanguageScopeState();
}

class _LanguageScopeState extends State<LanguageScope> {
  @override
  void initState() {
    super.initState();
    L10n.language.addListener(_rebuildAll);
  }

  @override
  void dispose() {
    L10n.language.removeListener(_rebuildAll);
    super.dispose();
  }

  // 由 [L10n.language] 的通知呼叫 (在 build 之外),這時才能把別的 element 標成要重建。
  void _rebuildAll() {
    if (!mounted) return;
    void visit(Element e) {
      e.markNeedsBuild();
      e.visitChildren(visit);
    }

    context.visitChildElements(visit);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
