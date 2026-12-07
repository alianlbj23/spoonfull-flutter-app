import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/api_models.dart';
import '../../data/models/hardware_config.dart';
import '../../data/models/scale_calibration.dart';
import '../../l10n/date_format.dart';
import '../../l10n/l10n.dart';
import '../../services/calibration_service.dart';
import '../../services/hardware/hardware_service.dart';
import '../../state/hardware_state.dart';
import '../widgets/buttons.dart';
import '../widgets/fit_translated_text.dart';
import '../widgets/pill_field.dart';
import 'calibration_check_screen.dart';
import 'scale_calibration_screen.dart';

/// 機台硬體設定 (ARCHITECTURE.md §5.1):空秤校正與每日檢查、相機來源、秤、品質檢查、空秤參考照。
class HardwareSettingsScreen extends StatefulWidget {
  const HardwareSettingsScreen({super.key});

  @override
  State<HardwareSettingsScreen> createState() => _HardwareSettingsScreenState();
}

class _HardwareSettingsScreenState extends State<HardwareSettingsScreen> {
  late HardwareConfig _config;
  late final HardwareState _state;
  late final TextEditingController _cameraDevice;
  late final TextEditingController _scaleDevice;
  late final TextEditingController _scaleHost;
  late final TextEditingController _scalePort;
  late final TextEditingController _scaleBaud;
  late final TextEditingController _mockWeight;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _state = context.read<HardwareState>();
    _config = _state.config;
    _cameraDevice = TextEditingController(text: _config.camera.device);
    _scaleDevice = TextEditingController(text: _config.scale.device);
    _scaleHost = TextEditingController(text: _config.scale.host);
    _scalePort = TextEditingController(text: '${_config.scale.port}');
    _scaleBaud = TextEditingController(text: '${_config.scale.baudRate}');
    _mockWeight = TextEditingController(
      text: _config.scale.mockWeightG.toStringAsFixed(0),
    );
  }

  @override
  void dispose() {
    // dispose 中不能再查 context 的祖先,用 initState 存下的參考。
    _state.stopLiveWeight();
    for (final c in [
      _cameraDevice,
      _scaleDevice,
      _scaleHost,
      _scalePort,
      _scaleBaud,
      _mockWeight,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  HardwareConfig get _edited => _config.copyWith(
    camera: _config.camera.copyWith(device: _cameraDevice.text.trim()),
    scale: _config.scale.copyWith(
      device: _scaleDevice.text.trim(),
      host: _scaleHost.text.trim(),
      port: int.tryParse(_scalePort.text.trim()) ?? _config.scale.port,
      baudRate: int.tryParse(_scaleBaud.text.trim()) ?? _config.scale.baudRate,
      mockWeightG:
          double.tryParse(_mockWeight.text.trim()) ?? _config.scale.mockWeightG,
    ),
  );

  Future<void> _save({bool pop = true}) async {
    setState(() => _saving = true);
    final state = context.read<HardwareState>();
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    try {
      await state.save(_edited);
    } on Object catch (e) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(tr('儲存失敗:{error}', {'error': state.errorMessage(e)})),
        ),
      );
      return;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    setState(() => _config = state.config);
    messenger.showSnackBar(SnackBar(content: Text(tr('硬體設定已儲存'))));
    if (pop) unawaited(navigator.maybePop());
  }

  /// 測試前先套用目前畫面上的設定,才會用新的相機 / 秤。
  Future<void> _applyThen(Future<void> Function() op) async {
    final state = context.read<HardwareState>();
    await state.save(_edited);
    if (!mounted) return;
    setState(() => _config = state.config);
    await op();
  }

  Future<void> _testCapture() => _applyThen(() async {
    final state = context.read<HardwareState>();
    await state.testCapture();
    final result = state.lastTest;
    if (!mounted || result == null) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _TestCaptureDialog(result: result),
    );
    // 測試照片看完就刪,不留在照片資料夾。
    await state.discardTest();
  });

  Future<void> _probeCamera() => _applyThen(() async {
    await context.read<HardwareState>().probeCamera();
  });

  Future<void> _captureReference() => _applyThen(() async {
    final state = context.read<HardwareState>();
    await state.captureReference();
    if (mounted) setState(() => _config = state.config);
  });

  Future<void> _clearReference() async {
    final state = context.read<HardwareState>();
    await state.clearReference();
    if (mounted) setState(() => _config = state.config);
  }

  Future<void> _toggleLiveWeight() => _applyThen(() async {
    final state = context.read<HardwareState>();
    if (state.liveWeightRunning) {
      await state.stopLiveWeight();
      if (mounted) setState(() {});
    } else {
      await state.startLiveWeight();
    }
  });

  /// 改成序列埠時,若鮑率還是舊版預設 9600 (之前沒用過序列埠),
  /// 帶入 ESP32 + HX711 韌體的 115200;使用者仍可改。
  void _suggestFirmwareBaud(ScaleKind from, ScaleKind to) {
    if (to != ScaleKind.serial || from == ScaleKind.serial) return;
    if (_state.config.scale.kind == ScaleKind.serial) return;
    if (_scaleBaud.text.trim() == '9600') {
      _scaleBaud.text = '${ScaleSettings.defaultBaudRate}';
    }
  }

  /// 開秤校正精靈 (§5.3);先套用畫面上的秤設定,並停掉即時讀數 (序列埠只能一個讀者)。
  Future<void> _openScaleCalibration() => _applyThen(() async {
    final state = context.read<HardwareState>();
    await state.stopLiveWeight();
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<ScaleCalibration>(
        builder: (_) => const ScaleCalibrationScreen(),
      ),
    );
    if (mounted) setState(() => _config = state.config);
  });

  /// 開空秤校正 / 每日檢查 (PDF 3-4);先套用畫面上的設定並停掉即時讀數
  /// (流程裡會歸零,序列埠只能一個讀者)。回來後重讀設定:歸零會改秤的 offset。
  Future<void> _openCalibrationCheck(CalibrationKind kind) =>
      _applyThen(() async {
        final state = context.read<HardwareState>();
        await state.stopLiveWeight();
        if (!mounted) return;
        await CalibrationCheckScreen.open(context, kind);
        if (mounted) setState(() => _config = state.config);
      });

  /// 歸零 (§5.2):只改 offset;即時讀數開著的話歸零後再開回來。
  Future<void> _tareScale() async {
    final state = context.read<HardwareState>();
    final messenger = ScaffoldMessenger.of(context);
    final wasLive = state.liveWeightRunning;
    await _applyThen(() async {
      await state.tareScale();
      if (!mounted) return;
      setState(() => _config = state.config);
      if (state.error != null) return;
      messenger.showSnackBar(SnackBar(content: Text(tr('秤已歸零'))));
      if (wasLive) await state.startLiveWeight();
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<HardwareState>();
    final cam = _config.camera;
    final sc = _config.scale;
    final ref = _config.referenceImagePath;

    return Scaffold(
      backgroundColor: Colors.white,
      resizeToAvoidBottomInset: false,
      body: Stack(
        children: [
          Positioned(
            left: 17,
            top: 19,
            child: BackTile(
              width: 96,
              height: 92,
              onTap: () => Navigator.of(context).maybePop(),
            ),
          ),
          Positioned(
            left: 130,
            right: 194,
            top: 30,
            child: fitTranslatedText(
              Text(
                tr('硬體設定'),
                style: AppText.size(40, color: AppColors.navy).copyWith(
                  letterSpacing: L10n.current == AppLanguage.zhTW ? 4 : 0,
                ),
              ),
            ),
          ),
          Positioned(
            right: 24,
            top: 28,
            child: PrimaryButton(
              key: const Key('save-hardware'),
              label: tr('儲存'),
              width: 150,
              height: 60,
              fontSize: 28,
              loading: _saving || state.busy,
              onPressed: _save,
            ),
          ),
          Positioned(
            left: 24,
            right: 24,
            top: 120,
            bottom: 12,
            child: ListView(
              children: [
                if (state.error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Text(
                      state.error!,
                      key: const Key('hardware-error'),
                      style: AppText.size(22, color: AppColors.error),
                    ),
                  ),
                // ---------------- 空秤校正與每日檢查 ----------------
                if (state.calibrationApplicable) ...[
                  _Section(
                    key: const Key('world-calibration-section'),
                    title: tr('空秤校正與每日檢查'),
                    subtitle: tr('拍空秤盤上傳,由伺服器當場判定;相機與秤通電暖機 15 分鐘後再做'),
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: _CalibrationEntry(
                              buttonKey: const Key('open-calibration'),
                              infoKey: const Key('last-calibration-info'),
                              label: tr('空秤校正'),
                              record: state.lastCalibration,
                              never: tr('尚未做過。安裝完成、相機或秤被動過之後要做一次。'),
                              onPressed: state.busy
                                  ? null
                                  : () => _openCalibrationCheck(
                                      CalibrationKind.calibration,
                                    ),
                            ),
                          ),
                          const SizedBox(width: 20),
                          Expanded(
                            child: _CalibrationEntry(
                              buttonKey: const Key('open-daily-check'),
                              infoKey: const Key('last-daily-check-info'),
                              label: tr('每日檢查'),
                              record: state.lastDailyCheck,
                              never: tr('尚未做過。每天開機後做一次。'),
                              onPressed: state.busy
                                  ? null
                                  : () => _openCalibrationCheck(
                                      CalibrationKind.dailyCheck,
                                    ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                ],
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // ---------------- 相機 ----------------
                    Expanded(
                      child: _Section(
                        title: tr('相機'),
                        subtitle: state.cameraDescription,
                        children: [
                          _Label(tr('來源')),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final s in CameraSource.values)
                                OptionChip(
                                  key: Key('camera-${s.name}'),
                                  label: s.label,
                                  selected: cam.source == s,
                                  onTap: () => setState(
                                    () => _config = _config.copyWith(
                                      camera: cam.copyWith(source: s),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          if (cam.source == CameraSource.realsense) ...[
                            _Label(tr('相機序號 (只接一台時留空)')),
                            Row(
                              children: [
                                Flexible(
                                  child: PillField(
                                    fieldKey: const Key('camera-device'),
                                    controller: _cameraDevice,
                                    width: 280,
                                    height: 46,
                                    fontSize: 22,
                                    hint: tr('自動'),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                PrimaryButton(
                                  key: const Key('probe-camera'),
                                  label: tr('偵測相機'),
                                  width: 150,
                                  height: 46,
                                  fontSize: 22,
                                  background: AppColors.periwinkle,
                                  loading: state.busy,
                                  onPressed: _probeCamera,
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              state.cameraInfo?.summary ??
                                  tr(
                                    '拍照時同時擷取 RGB 與深度圖 (1280x720,對齊到彩色影像),兩者一起上傳。相機請接 USB 3 埠。',
                                  ),
                              key: const Key('camera-info'),
                              style: AppText.size(18, color: Colors.black87),
                            ),
                          ] else
                            Text(
                              tr('從檔案選擇照片,沒有深度圖 (開發與測試用)。'),
                              style: AppText.size(18, color: Colors.black87),
                            ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              PrimaryButton(
                                key: const Key('test-capture'),
                                label: tr('測試拍照'),
                                width: 170,
                                height: 54,
                                fontSize: 24,
                                loading: state.busy,
                                onPressed: _testCapture,
                              ),
                              const SizedBox(width: 10),
                              Flexible(
                                child: PrimaryButton(
                                  key: const Key('capture-reference'),
                                  label: tr('拍攝空秤參考照'),
                                  width: 230,
                                  height: 54,
                                  fontSize: 24,
                                  background: AppColors.periwinkle,
                                  onPressed: state.busy
                                      ? null
                                      : _captureReference,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              if (ref != null && File(ref).existsSync())
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(8),
                                  child: Image.file(
                                    File(ref),
                                    key: ValueKey(
                                      '$ref-${File(ref).lastModifiedSync()}',
                                    ),
                                    width: 120,
                                    height: 68,
                                    fit: BoxFit.cover,
                                  ),
                                ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  ref == null
                                      ? tr(
                                          '尚無參考照:以畫面中央的邊緣密度判斷餐盒是否在畫面。\n建議在秤上不放任何東西時拍一張,判斷會更準。',
                                        )
                                      : tr('已設定空秤參考照,拍照時會與它比對。'),
                                  style: AppText.size(
                                    18,
                                    color: Colors.black87,
                                  ),
                                ),
                              ),
                              if (ref != null)
                                TextButton(
                                  key: const Key('clear-reference'),
                                  onPressed: state.busy
                                      ? null
                                      : _clearReference,
                                  child: Text(tr('清除')),
                                ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Switch(
                                key: const Key('quality-toggle'),
                                value: _config.qualityCheckEnabled,
                                activeThumbColor: AppColors.navy,
                                onChanged: (v) => setState(
                                  () => _config = _config.copyWith(
                                    qualityCheckEnabled: v,
                                  ),
                                ),
                              ),
                              Expanded(
                                child: Text(
                                  tr('拍照品質檢查 (過暗 / 過亮 / 模糊 / 餐盒不在畫面時提示重拍)'),
                                  style: AppText.size(
                                    20,
                                    color: AppColors.navy,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 20),
                    // ---------------- 秤 ----------------
                    Expanded(
                      child: _Section(
                        title: tr('秤'),
                        subtitle: state.scaleDescription,
                        children: [
                          _Label(tr('類型')),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final k in ScaleKind.values)
                                OptionChip(
                                  key: Key('scale-${k.name}'),
                                  label: k.label,
                                  selected: sc.kind == k,
                                  onTap: () => setState(() {
                                    _config = _config.copyWith(
                                      scale: sc.copyWith(kind: k),
                                    );
                                    _suggestFirmwareBaud(sc.kind, k);
                                  }),
                                ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          if (sc.kind == ScaleKind.hid ||
                              sc.kind == ScaleKind.serial) ...[
                            _Label(
                              sc.kind == ScaleKind.hid
                                  ? tr('裝置 (/dev/hidrawN)')
                                  : tr('裝置 (/dev/ttyUSB0 或 /dev/ttyACM0)'),
                            ),
                            PillField(
                              fieldKey: const Key('scale-device'),
                              controller: _scaleDevice,
                              width: 440,
                              height: 46,
                              fontSize: 22,
                            ),
                          ],
                          if (sc.kind == ScaleKind.serial) ...[
                            const SizedBox(height: 10),
                            _Label(tr('鮑率')),
                            PillField(
                              fieldKey: const Key('scale-baud'),
                              controller: _scaleBaud,
                              width: 200,
                              height: 46,
                              fontSize: 22,
                              keyboardType: TextInputType.number,
                            ),
                          ],
                          if (sc.kind == ScaleKind.tcp) ...[
                            _Label(
                              tr(
                                'bridge 位址與埠 (deploy/spoonfull.py 的 HX711 服務)',
                              ),
                            ),
                            Row(
                              children: [
                                Flexible(
                                  child: PillField(
                                    fieldKey: const Key('scale-host'),
                                    controller: _scaleHost,
                                    width: 280,
                                    height: 46,
                                    fontSize: 22,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                PillField(
                                  fieldKey: const Key('scale-port'),
                                  controller: _scalePort,
                                  width: 140,
                                  height: 46,
                                  fontSize: 22,
                                  keyboardType: TextInputType.number,
                                ),
                              ],
                            ),
                          ],
                          if (sc.kind == ScaleKind.mock) ...[
                            _Label(tr('模擬重量 (g)')),
                            PillField(
                              fieldKey: const Key('scale-mock-weight'),
                              controller: _mockWeight,
                              width: 200,
                              height: 46,
                              fontSize: 22,
                              keyboardType: TextInputType.number,
                            ),
                          ],
                          if (sc.kind == ScaleKind.none)
                            Text(
                              tr(
                                '沒有秤時不會送 weight_g,server 會用菜單標準份量估算並標記 estimated。',
                              ),
                              style: AppText.size(18, color: Colors.black87),
                            ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              PrimaryButton(
                                key: const Key('live-weight'),
                                label: state.liveWeightRunning
                                    ? tr('停止讀取')
                                    : tr('即時讀數'),
                                width: 170,
                                height: 54,
                                fontSize: 24,
                                onPressed: sc.enabled
                                    ? _toggleLiveWeight
                                    : null,
                              ),
                              const SizedBox(width: 16),
                              Expanded(child: _LiveWeight(state: state)),
                              if (sc.calibrated)
                                PrimaryButton(
                                  key: const Key('tare-scale'),
                                  label: tr('歸零'),
                                  width: 110,
                                  height: 54,
                                  fontSize: 24,
                                  background: AppColors.periwinkle,
                                  loading: state.busy,
                                  onPressed: _tareScale,
                                ),
                            ],
                          ),
                          if (sc.supportsCalibration) ...[
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                PrimaryButton(
                                  key: const Key('scale-calibration'),
                                  label: tr('秤校正'),
                                  width: 170,
                                  height: 54,
                                  fontSize: 24,
                                  onPressed: state.busy
                                      ? null
                                      : _openScaleCalibration,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    _calibrationSummary(sc.calibration),
                                    key: const Key('scale-calibration-info'),
                                    style: AppText.size(
                                      17,
                                      color: Colors.black87,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _calibrationSummary(ScaleCalibration? cal) {
  if (cal == null) {
    return tr('尚未校正:數值直接當公克。ESP32 + HX711 (RAW 原始值) 請先做秤校正。');
  }
  final parts = [
    tr('已校正 {time}', {
      'time': formatAppDateTime(
        cal.calibratedAt.toLocal(),
        chineseHyphens: true,
      ),
    }),
    if (cal.r2 != null) 'R² ${cal.r2!.toStringAsFixed(5)}',
    if (cal.maxAbsResidualG != null)
      tr('最大殘差 {g} g', {'g': cal.maxAbsResidualG!.toStringAsFixed(1)}),
    if (cal.taredAt != null)
      tr('歸零 {time}', {
        'time': formatAppDateTime(cal.taredAt!.toLocal(), chineseHyphens: true),
      }),
  ];
  return parts.join(' · ');
}

/// 空秤校正 / 每日檢查的一格:開流程的按鈕 + 上次結果 (時間、合格與否、說明)。
class _CalibrationEntry extends StatelessWidget {
  const _CalibrationEntry({
    required this.buttonKey,
    required this.infoKey,
    required this.label,
    required this.record,
    required this.never,
    required this.onPressed,
  });

  final Key buttonKey;
  final Key infoKey;
  final String label;
  final CalibrationRecord? record;

  /// 還沒做過時的說明。
  final String never;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final r = record;
    final body = AppText.size(17, color: Colors.black87);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        PrimaryButton(
          key: buttonKey,
          label: label,
          width: 170,
          height: 60,
          fontSize: 26,
          onPressed: onPressed,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: r == null
              ? Text(never, key: infoKey, style: body)
              : Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text:
                            '${tr('上次 {time}', {'time': formatAppDateTime(r.at.toLocal(), chineseHyphens: true)})} ',
                      ),
                      TextSpan(
                        text: r.ok ? tr('合格') : tr('不合格'),
                        style: AppText.size(
                          19,
                          color: r.ok ? AppColors.success : AppColors.error,
                        ),
                      ),
                      TextSpan(text: '\n${r.message}'),
                      if (r.attribution.isNotEmpty)
                        TextSpan(
                          text: '\n${r.attribution}',
                          style: AppText.size(16, color: Colors.black54),
                        ),
                    ],
                  ),
                  key: infoKey,
                  style: body,
                  maxLines: r.attribution.isEmpty ? 4 : 5,
                  overflow: TextOverflow.ellipsis,
                ),
        ),
      ],
    );
  }
}

class _LiveWeight extends StatelessWidget {
  const _LiveWeight({required this.state});
  final HardwareState state;

  @override
  Widget build(BuildContext context) {
    final r = state.liveReading;
    if (!state.liveWeightRunning) {
      return Text('—', style: AppText.size(30, color: AppColors.periwinkle));
    }
    if (r == null) {
      return Text(tr('等待秤回應…'), style: AppText.size(22, color: AppColors.navy));
    }
    return Row(
      children: [
        Text(
          '${r.grams.toStringAsFixed(1)} g',
          key: const Key('live-weight-value'),
          style: AppText.size(34, color: AppColors.navy),
        ),
        const SizedBox(width: 10),
        Icon(
          r.stable ? Icons.check_circle_rounded : Icons.sync_rounded,
          color: r.stable ? AppColors.success : AppColors.orangeText,
          size: 28,
        ),
      ],
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({
    super.key,
    required this.title,
    required this.subtitle,
    required this.children,
  });

  final String title;
  final String subtitle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: AppColors.periwinkleLight.withValues(alpha: 0.25),
      borderRadius: BorderRadius.circular(16),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: AppText.size(30, color: AppColors.navy)),
        Text(
          subtitle,
          style: AppText.size(16, color: Colors.black54),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 10),
        ...children,
      ],
    ),
  );
}

class _Label extends StatelessWidget {
  const _Label(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Text(text, style: AppText.size(20, color: AppColors.navy)),
  );
}

/// 可選取的膠囊標籤 (硬體設定頁)。
class OptionChip extends StatelessWidget {
  const OptionChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(20);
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
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          child: Text(
            label,
            style: AppText.size(
              19,
              color: selected ? Colors.white : AppColors.navy,
            ),
          ),
        ),
      ),
    );
  }
}

/// 測試拍照結果:照片縮圖 + 品質指標。
class _TestCaptureDialog extends StatelessWidget {
  const _TestCaptureDialog({required this.result});
  final CaptureResult result;

  @override
  Widget build(BuildContext context) {
    final q = result.quality;
    final style = AppText.size(20, color: Colors.black87);
    return AlertDialog(
      backgroundColor: Colors.white,
      title: Text(
        q.passed ? tr('品質檢查通過') : tr('品質檢查未通過'),
        key: const Key('test-capture-result'),
        style: AppText.size(
          30,
          color: q.passed ? AppColors.success : AppColors.orangeText,
        ),
      ),
      content: SizedBox(
        width: 760,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Image.file(
                File(result.imagePath),
                width: 400,
                height: 225,
                fit: BoxFit.contain,
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    tr('尺寸 {w}x{h}', {'w': result.width, 'h': result.height}),
                    style: style,
                  ),
                  Text(
                    switch (result.depth) {
                      null => tr('深度:無 (未使用 RealSense)'),
                      final d => switch (d.centerMedianMm) {
                        null => tr('深度:有效 {pct}%', {
                          'pct': (d.validRatio * 100).toStringAsFixed(0),
                        }),
                        final mm => tr('深度:有效 {pct}%,中央 {cm} cm', {
                          'pct': (d.validRatio * 100).toStringAsFixed(0),
                          'cm': (mm / 10).toStringAsFixed(1),
                        }),
                      },
                    },
                    key: const Key('test-capture-depth'),
                    style: style,
                  ),
                  Text(
                    tr('平均亮度 {luma} / 255', {
                      'luma': q.meanLuma.toStringAsFixed(0),
                    }),
                    style: style,
                  ),
                  Text(
                    tr('清晰度 {score}', {
                      'score': q.blurScore.toStringAsFixed(1),
                    }),
                    style: style,
                  ),
                  Text(
                    q.trayScoreMethod == 'reference'
                        ? tr('餐盒 {score} (與參考照差異)', {
                            'score': q.trayScore.toStringAsFixed(2),
                          })
                        : tr('餐盒 {score} (邊緣密度)', {
                            'score': q.trayScore.toStringAsFixed(2),
                          }),
                    style: style,
                  ),
                  const SizedBox(height: 8),
                  for (final i in q.issues)
                    Text(
                      '• ${i.message}',
                      style: AppText.size(20, color: AppColors.orangeText),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(tr('關閉')),
        ),
      ],
    );
  }
}
