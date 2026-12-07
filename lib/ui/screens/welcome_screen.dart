import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../l10n/l10n.dart';
import '../../services/calibration_service.dart';
import '../../state/device_state.dart';
import '../../state/hardware_state.dart';
import '../../state/record_state.dart';
import '../widgets/app_assets.dart';
import '../widgets/buttons.dart';
import '../widgets/speech_bubble.dart';
import '../widgets/status_indicator.dart';
import 'device_pairing_screen.dart';
import 'main_shell.dart';
import 'server_settings_screen.dart';
import 'startup_calibration_screen.dart';

/// 開機畫面:設定圖示、開始使用、伺服器/資料庫燈號。
///
/// 已有伺服器設定但沒有 token (第一次開機、401 被撤銷、重新配對) 時自動開啟
/// 配對畫面,無人看管的機台也能把配對碼顯示出來等管理員核准。
class WelcomeScreen extends StatefulWidget {
  const WelcomeScreen({super.key});

  @override
  State<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends State<WelcomeScreen> {
  PairingStatus? _lastStatus;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final device = context.read<DeviceState>();
    final message = device.forcedLogoutMessage;
    if (message != null) {
      device.consumeForcedLogout();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      });
    }
    // 從「載入中 / 已配對」變成「未配對」且設定齊全 → 自動進入配對畫面。
    // 只在狀態改變那一刻做,使用者從配對畫面按返回不會被再推回去。
    final status = device.status;
    final became =
        status == PairingStatus.notPaired &&
        _lastStatus != null &&
        _lastStatus != PairingStatus.notPaired &&
        _lastStatus != PairingStatus.pairing;
    _lastStatus = status;
    // 已配對:趁使用者還沒按「開始使用」,先在背景比對秤盤標記 (進場不用再等相機)。
    if (device.isPaired) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) context.read<HardwareState>().prewarmStartupCheck();
      });
    }
    if (became && device.isConfigured) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // 設定畫面儲存後會自己開配對畫面;只有歡迎畫面在最上層時才由這裡開。
        if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return;
        _openPairing();
      });
    }
  }

  void _openSettings() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const ServerSettingsScreen()),
    );
  }

  void _openPairing() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const DevicePairingScreen()),
    );
  }

  /// 開機比對進行中 (拍一張空秤盤,約 1 秒):「開始使用」顯示轉圈,不能重複按。
  bool _checking = false;

  /// 每次開 App 第一次按「開始使用」(RealSense 機台) 先把秤盤的 ArUco 標記和上次
  /// 空秤校正比對:沒有偏移就直接進病房列表;有偏移 (或比不出來) 才進開機校正,
  /// 沒通過或中途返回就留在歡迎畫面。
  Future<void> _start() async {
    if (_checking) return;
    final hardware = context.read<HardwareState>();
    if (hardware.startupCalibrationDue) {
      setState(() => _checking = true);
      final StartupPlaneCheck check;
      try {
        check = await hardware.checkStartupPlane();
      } finally {
        if (mounted) setState(() => _checking = false);
      }
      if (!mounted) return;
      if (!check.ok) {
        final passed = await StartupCalibrationScreen.open(
          context,
          reason: check.message,
        );
        if (passed != true || !mounted) return;
      }
    }
    if (!mounted) return;
    unawaited(
      Navigator.of(context)
          .push(MaterialPageRoute<void>(builder: (_) => const MainShell())),
    );
  }

  @override
  Widget build(BuildContext context) {
    final device = context.watch<DeviceState>();
    final hasCache = context.select<RecordState, bool>(
      (s) => s.rooms.isNotEmpty,
    );
    final initializing = device.status == PairingStatus.initializing;
    final ready = device.isPaired;
    // 設定齊全但還沒配對:「開始使用」改成進入配對畫面。
    final needsPairing = !initializing && !ready && device.isConfigured;

    return Scaffold(
      backgroundColor: Colors.white,
      body: Stack(
        children: [
          Positioned(
            left: 20,
            top: 20,
            child: Semantics(
              button: true,
              label: tr('設定'),
              child: InkWell(
                key: const Key('welcome-settings'),
                customBorder: const CircleBorder(),
                onTap: _openSettings,
                child: Image.asset(AppAssets.gearLight, width: 95, height: 95),
              ),
            ),
          ),
          if (!initializing && !ready)
            Positioned(
              left: 248,
              top: 96,
              child: SpeechBubble(
                key: const Key('welcome-hint'),
                text: needsPairing
                    ? tr('機台尚未配對,點擊「開始使用」\n取得配對碼給管理員核准')
                    : tr('點擊設定圖示進行登入設定才能\n開始使用喔!'),
                color: AppColors.periwinkle,
                tail: BubbleTail.bottomLeft,
                width: 625,
                height: 172,
                fontSize: 38,
                textAlign: TextAlign.left,
              ),
            ),
          Positioned(
            left: 170,
            top: 280,
            child: Image.asset(AppAssets.mascotPixelHappy, width: 185),
          ),
          Positioned(
            left: 422,
            top: 281,
            child: PrimaryButton(
              key: const Key('start-button'),
              label: tr('開始使用'),
              width: 402,
              height: 132,
              fontSize: 64,
              loading: initializing || _checking,
              onPressed: ready
                  ? _start
                  : needsPairing
                  ? _openPairing
                  : null,
            ),
          ),
          Positioned(
            left: 475,
            right: 14,
            bottom: 12,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Flexible(
                  child: StatusIndicator(
                    label: tr('伺服器'),
                    ok: device.serverReachable,
                  ),
                ),
                const SizedBox(width: 16),
                Flexible(
                  child: StatusIndicator(
                    label: tr('資料庫'),
                    ok: device.databaseReady && ready && hasCache,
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
