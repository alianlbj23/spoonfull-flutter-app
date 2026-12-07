import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/api_models.dart';
import '../../l10n/l10n.dart';
import '../../services/hardware/bridge_protocol.dart';
import '../../services/hardware/camera_service.dart';
import '../../state/hardware_state.dart';
import '../widgets/buttons.dart';
import '../widgets/work_progress.dart';

/// 每次開 App 都要做的空秤校正,一步一步帶著做:
///
/// 1. 清空秤盤;
/// 2. 看著相機畫面確認 4 個 ArUco 標記都看得到 —— 沒有 4 個都看到不能往下;
/// 3. 拍空秤盤上傳,server 判定合格才算完成。
///
/// 合格才回傳 true (歡迎畫面才會進病房列表)。不合格或出錯只能重試或返回,沒有略過。
class StartupCalibrationScreen extends StatefulWidget {
  const StartupCalibrationScreen({super.key, this.reason = ''});

  /// 為什麼要校正 (開機比對的結果,第 1 步顯示);空字串不顯示。
  final String reason;

  static Future<bool?> open(BuildContext context, {String reason = ''}) =>
      Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute<bool>(
          builder: (_) => StartupCalibrationScreen(reason: reason),
        ),
      );

  /// 相機有畫面卻這麼久沒回報標記 → 這台相機不會偵測標記 (舊版擷取程式、
  /// OpenCV 沒有 aruco 模組),改請使用者自己確認,不然會永遠卡在這一步。
  static const markerInfoTimeout = Duration(seconds: 5);

  /// 拍 30 幀空秤盤大概要這麼久 (進度條的拍攝段用;相機不回報拍到第幾幀)。
  static const captureEstimate = Duration(seconds: 8);

  /// 超過這麼久沒有新的標記回報,就不再相信上一次的結果。
  static const markersStaleAfter = Duration(seconds: 3);

  @override
  State<StartupCalibrationScreen> createState() =>
      _StartupCalibrationScreenState();
}

enum _Step { clear, markers, running, passed, failed }

class _StartupCalibrationScreenState extends State<StartupCalibrationScreen> {
  late final HardwareState _state;
  _Step _step = _Step.clear;

  CameraPreview? _preview;
  StreamSubscription<Uint8List>? _frameSub;
  StreamSubscription<ArucoMarkers>? _markerSub;
  Timer? _staleTimer;
  Timer? _noInfoTimer;
  Uint8List? _frame;
  ArucoMarkers? _markers;

  /// 這台相機沒辦法即時回報標記 (沒有預覽,或有畫面但不偵測標記)。
  bool _markerInfoUnavailable = false;

  /// 預覽開不起來或中斷的原因。
  String? _previewError;

  /// 校正不合格的說明,或拍攝 / 上傳出錯的訊息。
  String? _failure;

  bool get _canCalibrate =>
      _previewError == null &&
      (_markerInfoUnavailable || (_markers?.allVisible ?? false));

  @override
  void initState() {
    super.initState();
    _state = context.read<HardwareState>();
  }

  @override
  void dispose() {
    unawaited(_closePreview());
    super.dispose();
  }

  Future<void> _closePreview() async {
    final preview = _preview;
    _preview = null;
    _staleTimer?.cancel();
    _noInfoTimer?.cancel();
    await _frameSub?.cancel();
    await _markerSub?.cancel();
    _frameSub = null;
    _markerSub = null;
    await preview?.close();
  }

  Future<void> _showMarkers() async {
    await _closePreview();
    if (!mounted) return;
    setState(() {
      _step = _Step.markers;
      _frame = null;
      _markers = null;
      _previewError = null;
      _failure = null;
      _markerInfoUnavailable = !_state.previewSupported;
    });
    if (_markerInfoUnavailable) return;
    final CameraPreview preview;
    try {
      preview = _state.openPreview();
    } on Object catch (e) {
      setState(() => _previewError = _state.errorMessage(e));
      return;
    }
    _preview = preview;
    bool current() => mounted && identical(_preview, preview);
    _frameSub = preview.frames.listen(
      (frame) {
        if (!current()) return;
        // 有畫面了才開始等標記回報。
        if (_frame == null && _markers == null) {
          _noInfoTimer = Timer(StartupCalibrationScreen.markerInfoTimeout, () {
            if (current() && _markers == null) {
              setState(() => _markerInfoUnavailable = true);
            }
          });
        }
        setState(() => _frame = frame);
      },
      onDone: () {
        if (!current()) return;
        setState(() {
          _markers = null;
          _previewError ??= tr('相機的畫面中斷了,請確認 USB 線有接好,再按「重試」');
        });
      },
    );
    _markerSub = preview.markers.listen((markers) {
      if (!current()) return;
      _noInfoTimer?.cancel();
      _staleTimer?.cancel();
      _staleTimer = Timer(StartupCalibrationScreen.markersStaleAfter, () {
        if (current()) setState(() => _markers = null);
      });
      setState(() {
        _markers = markers;
        _markerInfoUnavailable = false;
      });
    });
    unawaited(
      preview.ready.then(
        (_) {},
        onError: (Object e) {
          if (current()) setState(() => _previewError = _state.errorMessage(e));
        },
      ),
    );
  }

  Future<void> _calibrate() async {
    if (!_canCalibrate) return;
    setState(() => _step = _Step.running);
    // 拍攝要用同一台相機:先把預覽關掉。
    await _closePreview();
    try {
      if (_state.scaleCanTare) await _state.tareForCalibration();
      final record = await _state.runCalibration(CalibrationKind.calibration);
      if (!mounted) return;
      setState(() {
        _failure = record.ok ? null : record.message;
        _step = record.ok ? _Step.passed : _Step.failed;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _failure = _state.calibrationErrorMessage(e);
        _step = _Step.failed;
      });
    }
  }

  void _leave() {
    if (_step == _Step.running) return;
    Navigator.of(context).pop(_step == _Step.passed);
  }

  int get _stepNumber => switch (_step) {
    _Step.clear => 1,
    _Step.markers => 2,
    _ => 3,
  };

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _step != _Step.running,
      child: Scaffold(
        backgroundColor: Colors.white,
        body: Padding(
          padding: const EdgeInsets.fromLTRB(17, 14, 20, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 84,
                child: Row(
                  children: [
                    Opacity(
                      opacity: _step == _Step.running ? 0.4 : 1,
                      child: BackTile(
                        key: const Key('startup-back'),
                        width: 84,
                        height: 80,
                        onTap: _leave,
                      ),
                    ),
                    const SizedBox(width: 18),
                    Expanded(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          tr('開始使用前的校正'),
                          key: const Key('startup-title'),
                          style: AppText.size(38, color: AppColors.navy),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Text(
                      tr('步驟 {n}/3', {'n': _stepNumber}),
                      key: const Key('startup-step'),
                      style: AppText.size(28, color: AppColors.navy),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: AppColors.periwinkleLight.withValues(alpha: 0.25),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: switch (_step) {
                    _Step.clear => _clearStep(),
                    _Step.markers => _markersStep(),
                    _Step.running => _runningStep(),
                    _Step.passed => _passedStep(),
                    _Step.failed => _failedStep(),
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _headline(String text, {Key? key, Color color = AppColors.navy}) =>
      Text(
        text,
        key: key,
        style: AppText.size(40, color: color),
      );

  Widget _body(String text, {Key? key}) => Text(
    text,
    key: key,
    style: AppText.size(28, color: Colors.black87),
  );

  Widget _action(String keyName, String label, VoidCallback? onPressed) =>
      Align(
        alignment: Alignment.centerRight,
        child: PrimaryButton(
          key: Key(keyName),
          label: label,
          width: 320,
          height: 84,
          fontSize: 34,
          onPressed: onPressed,
        ),
      );

  // ---------------- 1. 清空秤盤 ----------------

  Widget _clearStep() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _headline(tr('清空秤盤')),
      const SizedBox(height: 16),
      Expanded(
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.reason.isNotEmpty) ...[
                Text(
                  widget.reason,
                  key: const Key('startup-reason'),
                  style: AppText.size(26, color: AppColors.navy),
                ),
                const SizedBox(height: 14),
              ],
              _body(tr('1. 把秤盤上的東西全部拿走,只留底墊和 4 個標記')),
              const SizedBox(height: 12),
              _body(tr('2. 手和袖子離開畫面')),
              const SizedBox(height: 12),
              _body(tr('3. 準備好了按「下一步」')),
            ],
          ),
        ),
      ),
      _action('startup-next', tr('下一步'), _showMarkers),
    ],
  );

  // ---------------- 2. 確認 4 個標記 ----------------

  Widget _markersStep() {
    final frame = _frame;
    final error = _previewError;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          flex: 5,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: ColoredBox(
              color: Colors.black,
              child: frame != null
                  ? Image.memory(
                      frame,
                      key: const Key('startup-frame'),
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                    )
                  : Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                          error ??
                              (_markerInfoUnavailable
                                  ? tr('這台相機沒有即時畫面')
                                  : tr('正在開啟相機…')),
                          textAlign: TextAlign.center,
                          style: AppText.size(26, color: Colors.white),
                        ),
                      ),
                    ),
            ),
          ),
        ),
        const SizedBox(width: 18),
        Expanded(
          flex: 4,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: SingleChildScrollView(child: _markerStatus(error)),
              ),
              const SizedBox(height: 10),
              if (error != null)
                _action('startup-reopen', tr('重試'), _showMarkers)
              else
                _action(
                  'startup-calibrate',
                  tr('開始校正'),
                  _canCalibrate ? _calibrate : null,
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _markerStatus(String? error) {
    final markers = _markers;
    final List<Widget> status;
    if (error != null) {
      status = [_body(error, key: const Key('startup-preview-error'))];
    } else if (_markerInfoUnavailable) {
      status = [
        _body(
          tr('這台相機無法即時偵測標記。請自己確認 4 個標記都沒有被擋住,再按「開始校正」。'),
          key: const Key('startup-markers-unknown'),
        ),
      ];
    } else if (markers == null) {
      status = [_body(tr('正在找標記…'), key: const Key('startup-markers-waiting'))];
    } else if (markers.allVisible) {
      status = [
        _headline(
          tr('4 個標記都看到了'),
          key: const Key('startup-markers-ok'),
          color: AppColors.success,
        ),
        const SizedBox(height: 10),
        _body(tr('請按「開始校正」')),
      ];
    } else {
      status = [
        _headline(
          tr('只看到 {seen}/4 個標記', {'seen': markers.visible.length}),
          key: const Key('startup-markers-missing'),
          color: AppColors.error,
        ),
        const SizedBox(height: 10),
        _body(
          tr('標記 ID {ids} 被擋住或沒拍到。請把擋住的東西移開,或調整秤盤位置。', {
            'ids': markers.missing.join(tr('、')),
          }),
          key: const Key('startup-markers-hint'),
        ),
      ];
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _body(tr('4 個標記都要在畫面裡看得到,才能繼續。')),
        const SizedBox(height: 16),
        ...status,
      ],
    );
  }

  // ---------------- 3. 校正 ----------------

  Widget _runningStep() => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          tr('校正中,請不要碰秤盤和相機'),
          key: const Key('startup-progress'),
          textAlign: TextAlign.center,
          style: AppText.size(36, color: AppColors.navy),
        ),
        const SizedBox(height: 28),
        const WorkProgress(
          captureEstimate: StartupCalibrationScreen.captureEstimate,
        ),
      ],
    ),
  );

  Widget _passedStep() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _headline(
        tr('校正完成'),
        key: const Key('startup-passed'),
        color: AppColors.success,
      ),
      const SizedBox(height: 16),
      Expanded(child: _body(tr('可以開始使用了。'))),
      _action('startup-done', tr('開始使用'), _leave),
    ],
  );

  Widget _failedStep() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _headline(
        tr('校正沒有通過'),
        key: const Key('startup-failed'),
        color: AppColors.error,
      ),
      const SizedBox(height: 16),
      Expanded(
        child: SingleChildScrollView(
          child: _body(_failure ?? '', key: const Key('startup-failure')),
        ),
      ),
      _action('startup-retry', tr('重試'), _showMarkers),
    ],
  );
}
