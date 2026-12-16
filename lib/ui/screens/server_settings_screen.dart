import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../config/app_config.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../core/utils/time_utils.dart';
import '../../data/models/device_config.dart';
import '../../l10n/date_format.dart';
import '../../l10n/l10n.dart';
import '../../services/app_services.dart';
import '../../services/camera_runtime/camera_runtime_service.dart';
import '../../state/device_state.dart';
import '../../state/sync_state.dart';
import '../widgets/buttons.dart';
import '../widgets/fit_translated_text.dart';
import '../widgets/language_dialog.dart';
import '../widgets/numeric_keypad.dart';
import '../widgets/pill_field.dart';
import '../widgets/update_controls.dart';
import 'camera_runtime_gate.dart';
import 'device_pairing_screen.dart';
import 'hardware_settings_screen.dart';

/// 設定畫面:伺服器位址 / 埠 / 場域 (Figma 設定頁)。
///
/// [embedded] 為 true 時嵌在主畫面 (側欄右側),並提供系統狀態與維護功能。
class ServerSettingsScreen extends StatefulWidget {
  const ServerSettingsScreen({super.key, this.embedded = false, this.onBack});

  final bool embedded;
  final VoidCallback? onBack;

  @override
  State<ServerSettingsScreen> createState() => _ServerSettingsScreenState();
}

class _ServerSettingsScreenState extends State<ServerSettingsScreen> {
  late final TextEditingController _host;
  late final TextEditingController _place;
  String _port = '';
  bool _showErrors = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final s = context.read<DeviceState>().serverSettings;
    _host = TextEditingController(text: s.host)
      ..addListener(() => setState(() {}));
    _place = TextEditingController(text: s.placeId);
    _port = s.port;
  }

  @override
  void dispose() {
    _host.dispose();
    _place.dispose();
    super.dispose();
  }

  ServerSettings get _settings => ServerSettings(
    host: _host.text.trim(),
    port: _port.trim(),
    placeId: _place.text.trim(),
  );

  bool get _hostInvalid => !_settings.address.isValid;

  /// 埠可省略 (依協定預設 443 / 80);有填就必須是合法的埠。
  bool get _portInvalid {
    if (_port.trim().isEmpty) return false;
    final p = int.tryParse(_port);
    return p == null || p <= 0 || p > 65535;
  }

  bool get _placeInvalid => _place.text.trim().isEmpty;

  void _back() {
    if (widget.onBack != null) {
      widget.onBack!();
    } else {
      Navigator.of(context).maybePop();
    }
  }

  Future<void> _editPort() async {
    final value = await showNumericKeypad(
      context,
      initial: _port,
      maxLength: 5,
    );
    if (value != null) setState(() => _port = value);
  }

  Future<void> _save() async {
    setState(() => _showErrors = true);
    if (_hostInvalid || _portInvalid || _placeInvalid) return;
    setState(() => _saving = true);
    final device = context.read<DeviceState>();
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await device.saveServerSettings(_settings);
    } on Object catch (e) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(tr('儲存失敗:{error}', {'error': device.errorMessage(e)})),
        ),
      );
      return;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;

    if (!device.isPaired) {
      // 嵌在主畫面時,解除配對會由 MainShell 帶回歡迎畫面,再由歡迎畫面開配對。
      if (widget.embedded) return;
      // 尚未配對 → 進入配對畫面 (顯示配對碼,等管理員核准)
      await navigator.push(
        MaterialPageRoute<void>(builder: (_) => const DevicePairingScreen()),
      );
      return;
    }
    messenger.showSnackBar(SnackBar(content: Text(tr('設定已儲存'))));
    if (!widget.embedded) navigator.maybePop();
  }

  Widget _label(String text, bool error) => Padding(
    padding: const EdgeInsets.only(left: 12, bottom: 6),
    child: fitTranslatedText(
      Text(
        error ? '*$text' : text,
        style: AppText.size(
          40,
          color: error ? AppColors.error : AppColors.navy,
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final hostErr = _showErrors && _hostInvalid;
    final portErr = _showErrors && _portInvalid;
    final placeErr = _showErrors && _placeInvalid;
    final left = widget.embedded ? 122.0 : 186.0;

    return Scaffold(
      backgroundColor: Colors.white,
      resizeToAvoidBottomInset: false,
      body: Stack(
        children: [
          Positioned(left: 17, top: 19, child: BackTile(onTap: _back)),
          // 語言:沒配對、進不了主畫面選單時也要能換 (看不懂中文的人第一步就要它)。
          Positioned(
            right: widget.embedded ? 92 : 16,
            top: 16,
            child: FilledButton.tonalIcon(
              key: const Key('settings-language'),
              onPressed: () => showLanguageDialog(context),
              icon: const Icon(Icons.language_rounded, size: 30),
              label: Text(
                L10n.current.nativeName,
                style: AppText.size(22, color: AppColors.navy),
              ),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 56),
                padding: const EdgeInsets.symmetric(horizontal: 16),
              ),
            ),
          ),
          if (widget.embedded)
            Positioned(
              right: 16,
              top: 16,
              child: IconButton.filledTonal(
                key: const Key('system-status'),
                tooltip: tr('系統狀態'),
                iconSize: 36,
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => const SystemStatusDialog(),
                ),
                icon: const Icon(Icons.tune_rounded),
              ),
            ),
          Positioned(
            left: left,
            right: 86,
            top: 24,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _label(tr('伺服器位址'), hostErr),
                PillField(
                  fieldKey: const Key('field-host'),
                  controller: _host,
                  error: hostErr,
                  keyboardType: TextInputType.url,
                  hint: 'https://foodintakesystem.com',
                ),
                _ResolvedAddress(settings: _settings, showErrors: _showErrors),
                _label(tr('埠 (選填)'), portErr),
                PillField(
                  fieldKey: const Key('field-port'),
                  value: _port,
                  error: portErr,
                  hint: tr('預設 443 / 80'),
                  onTap: _editPort,
                ),
                const SizedBox(height: 22),
                _label(tr('場域'), placeErr),
                PillField(
                  fieldKey: const Key('field-place'),
                  controller: _place,
                  error: placeErr,
                ),
              ],
            ),
          ),
          if (context.watch<DeviceState>().clockSkewWarning case final w?)
            Positioned(
              left: left,
              right: 16,
              top: 440,
              child: Row(
                key: const Key('clock-skew-warning'),
                children: [
                  const Icon(
                    Icons.schedule_rounded,
                    color: AppColors.orangeText,
                    size: 26,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      w,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.size(20, color: AppColors.orangeText),
                    ),
                  ),
                ],
              ),
            ),
          Positioned(
            left: left + 165,
            top: 485,
            child: PrimaryButton(
              key: const Key('save-settings'),
              label: tr('儲存設定'),
              loading: _saving,
              onPressed: _save,
            ),
          ),
          Positioned(
            left: left + 165 + 322 + 24,
            top: 485,
            child: PrimaryButton(
              key: const Key('hardware-settings'),
              label: tr('硬體設定'),
              width: 220,
              fontSize: 36,
              background: AppColors.periwinkle,
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const HardwareSettingsScreen(),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 位址欄下方的一行:實際會連到的網址,或格式錯誤 / 公開網域用 http 的提示。
class _ResolvedAddress extends StatelessWidget {
  const _ResolvedAddress({required this.settings, required this.showErrors});

  final ServerSettings settings;
  final bool showErrors;

  @override
  Widget build(BuildContext context) {
    final address = settings.address;
    final empty = settings.host.trim().isEmpty;
    final String text;
    final Color color;
    if (empty) {
      text = tr('可輸入完整網址,例如 https://foodintakesystem.com');
      color = AppColors.navy.withValues(alpha: 0.6);
    } else if (address.error != null) {
      // 打字中不要一直顯示紅字;按過儲存或格式已可判斷 (http 公開網址) 才顯示。
      text = address.error!;
      color = showErrors || address.uri != null
          ? AppColors.error
          : AppColors.navy.withValues(alpha: 0.6);
    } else {
      text = tr('將連線到 {url}', {'url': address.baseUrl});
      color = AppColors.navy;
    }
    return Padding(
      padding: const EdgeInsets.only(left: 16, top: 2, bottom: 4),
      child: SizedBox(
        width: 726,
        child: Text(
          text,
          key: const Key('resolved-url'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppText.size(20, color: color),
        ),
      ),
    );
  }
}

/// 系統狀態與維護 (規格 9.2 設定:刷新快取 / 重新配對 / 連線狀態 / 清除快取)。
class SystemStatusDialog extends StatelessWidget {
  const SystemStatusDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final device = context.watch<DeviceState>();
    final sync = context.watch<SyncState>();
    final updates = context.read<AppServices>().updates;
    final cameraRuntime = context.read<AppServices>().cameraRuntime;
    final lastSync = sync.lastSync == null
        ? tr('尚未同步')
        : formatAppDateTime(fromUnix(sync.lastSync!));
    final style = AppText.size(24, color: AppColors.navy);

    Widget row(String k, String v, {Color? color}) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: L10n.current == AppLanguage.zhTW
            ? CrossAxisAlignment.center
            : CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: L10n.current == AppLanguage.zhTW ? 170 : 210,
            child: Padding(
              padding: EdgeInsets.only(
                right: L10n.current == AppLanguage.zhTW ? 0 : 12,
              ),
              child: Text(k, style: style),
            ),
          ),
          Expanded(
            child: Text(
              v,
              style: style.copyWith(color: color, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );

    return AlertDialog(
      backgroundColor: Colors.white,
      scrollable: true,
      title: Text(tr('系統狀態'), style: AppText.size(34, color: AppColors.navy)),
      content: SizedBox(
        width: 620,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            row(
              tr('版本'),
              AppConfig.buildNumber > 0
                  ? 'build ${AppConfig.buildNumber}'
                  : tr('開發版 (不會自動更新)'),
            ),
            if (updates.enabled)
              UpdateControls(
                available: updates.availableBuild,
                status: updates.status,
                onCheck: updates.checkNow,
                onInstall: updates.installNow,
              ),
            if (cameraRuntime != null)
              ValueListenableBuilder<CameraRuntimeState>(
                valueListenable: cameraRuntime.state,
                builder: (context, state, _) {
                  final text = cameraRuntimeStatusText(state);
                  return text == null
                      ? const SizedBox.shrink()
                      : row(tr('相機元件'), text);
                },
              ),
            row(tr('設備 ID'), device.config.deviceId),
            row(
              tr('設備名稱'),
              device.config.deviceName.isEmpty
                  ? tr('(由管理員在網頁設定)')
                  : device.config.deviceName,
            ),
            if (device.config.serverDeviceId case final id?)
              row(tr('伺服器編號'), '$id'),
            row(
              tr('配對狀態'),
              device.isPaired ? tr('已配對') : tr('未配對'),
              color: device.isPaired ? AppColors.success : AppColors.error,
            ),
            row(
              tr('網路'),
              sync.isOnline ? tr('在線') : tr('離線'),
              color: sync.isOnline ? AppColors.success : AppColors.error,
            ),
            row(
              tr('伺服器'),
              device.serverReachable ? tr('可連線') : tr('無法連線'),
              color: device.serverReachable
                  ? AppColors.success
                  : AppColors.error,
            ),
            row(tr('伺服器網址'), device.serverSettings.baseUrl ?? tr('未設定')),
            if (device.serverSettings.baseUrl?.startsWith('http://') ?? false)
              row(
                tr('連線加密'),
                tr('未加密 (http),資料以明文傳輸'),
                color: AppColors.orangeText,
              ),
            if (device.clockSkewWarning != null)
              row(
                tr('機台時間'),
                device.clockSkewWarning!,
                color: AppColors.orangeText,
              ),
            if (device.serverHealth?.legacy ?? false)
              row(tr('伺服器版本'), tr('舊版 (沒有健康檢查 API)')),
            row(tr('最後同步'), lastSync),
            row(tr('待上傳'), tr('{n} 筆', {'n': sync.pendingCount})),
            row(
              tr('上傳失敗'),
              tr('{n} 筆', {'n': sync.failedCount}),
              color: sync.failedCount > 0 ? AppColors.error : null,
            ),
            if (sync.lastError != null)
              row(tr('最近錯誤'), sync.lastError!, color: AppColors.error),
          ],
        ),
      ),
      actionsAlignment: MainAxisAlignment.spaceBetween,
      actions: [
        TextButton.icon(
          key: const Key('action-clear-cache'),
          icon: const Icon(Icons.delete_sweep_outlined),
          label: Text(tr('清除本機快取')),
          style: TextButton.styleFrom(foregroundColor: AppColors.error),
          onPressed: () async {
            final ok = await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: Text(tr('清除本機快取?')),
                content: Text(tr('將刪除病房、床位與膳食快取資料 (不會刪除未上傳的紀錄)。')),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(tr('取消')),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(tr('清除')),
                  ),
                ],
              ),
            );
            if (ok == true) await sync.clearCache();
          },
        ),
        TextButton.icon(
          key: const Key('action-repair'),
          icon: const Icon(Icons.link_off_rounded),
          label: Text(tr('重新配對')),
          onPressed: () async {
            final navigator = Navigator.of(context);
            await device.unpair();
            navigator.popUntil((r) => r.isFirst);
          },
        ),
        FilledButton.icon(
          key: const Key('action-refresh'),
          icon: sync.isSyncing
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Icon(Icons.refresh_rounded),
          label: Text(tr('重新整理資料')),
          onPressed: sync.isSyncing
              ? null
              : () {
                  sync.refreshNow();
                  device.checkServer();
                },
        ),
      ],
    );
  }
}
