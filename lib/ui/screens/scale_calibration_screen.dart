import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/errors/app_exception.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/hardware_config.dart';
import '../../data/models/scale_calibration.dart';
import '../../l10n/l10n.dart';
import '../../services/hardware/scale_calibration.dart';
import '../../services/hardware/scale_service.dart';
import '../../state/hardware_state.dart';
import '../widgets/buttons.dart';
import '../widgets/fit_translated_text.dart';
import '../widgets/numeric_keypad.dart';
import '../widgets/pill_field.dart';
import 'calibration_check_screen.dart';

/// 秤校正精靈 (規格 §5.3,硬體設定 → 秤校正),研究人員操作。
///
/// 歸零 → 多個砝碼各量數次 → 最小平方法 (殘差、R²) → 重複性 → 漂移 (選做) → 儲存。
/// 全程只開一條原始值串流 (序列埠同時只能有一個讀者),「記錄」都從這條串流取穩定值。
/// 儲存時把係數寫進硬體設定的秤,並在本機校正紀錄 (§6) 加一筆 `scale`。
class ScaleCalibrationScreen extends StatefulWidget {
  const ScaleCalibrationScreen({
    super.key,
    this.weights = defaultWeights,
    this.repeats = 3,
    this.repeatabilityWeightG = 500,
    this.repeatabilityCount = 10,
    this.driftWeightG = 1000,
    this.driftDuration = const Duration(minutes: 30),
    this.driftSampleEvery = const Duration(minutes: 1),
    this.stableWindow = 10,
    this.stableToleranceG = 1.0,
    this.stableTimeout = const Duration(seconds: 10),
    this.noDataWarningAfter = const Duration(seconds: 3),
  });

  static const defaultWeights = <double>[100, 500, 1000, 2000, 5000];

  /// 預設砝碼清單 (公克),畫面上可增減。
  final List<double> weights;

  /// 每個砝碼量幾次。
  final int repeats;
  final double repeatabilityWeightG;
  final int repeatabilityCount;
  final double driftWeightG;
  final Duration driftDuration;
  final Duration driftSampleEvery;

  /// 「記錄」的穩定條件:連續 [stableWindow] 筆落在 [stableToleranceG] 內。
  final int stableWindow;
  final double stableToleranceG;
  final Duration stableTimeout;
  final Duration noDataWarningAfter;

  @override
  State<ScaleCalibrationScreen> createState() => _ScaleCalibrationScreenState();
}

enum _Step {
  zero,
  weights,
  result,
  repeatability,
  drift,
  save;

  String get label => switch (this) {
    _Step.zero => tr('歸零'),
    _Step.weights => tr('砝碼'),
    _Step.result => tr('結果'),
    _Step.repeatability => tr('重複性'),
    _Step.drift => tr('漂移'),
    _Step.save => tr('儲存'),
  };
}

class _ScaleCalibrationScreenState extends State<ScaleCalibrationScreen> {
  late final HardwareState _state;
  late final ScaleService _scale;
  StreamSubscription<double>? _sub;
  final _live = StreamController<double>.broadcast();
  final _recent = <double>[];
  double? _latest;
  String? _liveError;

  /// 開啟幾秒後還沒有任何原始讀數 → 顯示可能原因 (鮑率、接線)。
  Timer? _noDataTimer;
  bool _noData = false;

  _Step _step = _Step.zero;
  bool _recording = false;
  bool _saving = false;
  String? _error;

  double? _zeroCounts;
  late List<double> _weights = List.of(widget.weights);
  late int _repeats = widget.repeats;

  /// 依 [_targets] 順序記錄的原始值。
  final _captured = <double>[];

  ScaleFit? _fit;
  String? _fitError;

  final _repeatCounts = <double>[];
  bool _awaitingRemoval = false;

  final _driftCounts = <double>[];
  Timer? _driftTimer;
  Duration _driftElapsed = Duration.zero;
  bool _driftRunning = false;

  /// 做校正的人 (可不填),寫進校正紀錄;預填上次的名字。
  late final TextEditingController _operator;

  @override
  void initState() {
    super.initState();
    _state = context.read<HardwareState>();
    _operator = TextEditingController(text: _state.lastOperator);
    _scale = _state.scale;
    _noDataTimer = Timer(widget.noDataWarningAfter, () {
      if (mounted && _latest == null) setState(() => _noData = true);
    });
    _sub = _scale.rawCounts().listen(
      _onRaw,
      onError: (Object e) {
        if (mounted) setState(() => _liveError = _state.errorMessage(e));
      },
    );
  }

  @override
  void dispose() {
    _driftTimer?.cancel();
    _noDataTimer?.cancel();
    _operator.dispose();
    // 不等關閉完成:序列埠沒有資料時 cancel 可能一直不返回。
    unawaited(_sub?.cancel());
    unawaited(_live.close());
    super.dispose();
  }

  void _onRaw(double c) {
    _latest = c;
    _noData = false;
    _recent.add(c);
    if (_recent.length > widget.stableWindow) _recent.removeAt(0);
    _live.add(c);
    // 重複性:讀數掉到一半以下就當作砝碼已拿下。
    final fit = _fit;
    if (_step == _Step.repeatability && _awaitingRemoval && fit != null) {
      if (fit.toGrams(c).abs() < widget.repeatabilityWeightG / 2) {
        _awaitingRemoval = false;
      }
    }
    if (mounted) setState(() {});
  }

  // ---------------- 衍生值 ----------------

  List<double> get _targets => [
    for (final w in _weights)
      for (var i = 0; i < _repeats; i++) w,
  ];

  List<ScaleCalibrationPoint> get _points => [
    if (_zeroCounts != null)
      ScaleCalibrationPoint(referenceG: 0, rawCounts: _zeroCounts!),
    for (var i = 0; i < _captured.length; i++)
      ScaleCalibrationPoint(referenceG: _targets[i], rawCounts: _captured[i]),
  ];

  /// 換算公克用的暫定斜率 / 偏移:完成的擬合 → 目前已記錄的點 → 舊校正。
  double? _toGrams(double counts) {
    final fit = _fit ?? _provisionalFit();
    if (fit != null) return fit.toGrams(counts);
    final old = _scale.settings.calibration;
    if (old == null) return null;
    return (counts - (_zeroCounts ?? old.offsetCounts)) * old.slopeGPerCount;
  }

  ScaleFit? _provisionalFit() {
    final points = _points;
    if (points.length < 2) return null;
    try {
      return ScaleCalibrationMath.fit(points);
    } on AppException {
      return null;
    }
  }

  double get _toleranceCounts {
    final slope =
        (_fit ?? _provisionalFit())?.slopeGPerCount ??
        _scale.settings.calibration?.slopeGPerCount;
    return slope == null
        ? _scale.countsTolerance(widget.stableToleranceG)
        : widget.stableToleranceG / slope.abs();
  }

  bool get _liveStable =>
      ScaleCalibrationMath.stableMean(
        _recent,
        window: widget.stableWindow,
        tolerance: _toleranceCounts,
      ) !=
      null;

  List<double> get _repeatGrams => _fit == null
      ? const []
      : [for (final c in _repeatCounts) _fit!.toGrams(c)];

  List<double> get _driftGrams => _fit == null
      ? const []
      : [for (final c in _driftCounts) _fit!.toGrams(c)];

  double? get _repeatabilityStd => _repeatGrams.length >= 2
      ? ScaleCalibrationMath.sampleStd(_repeatGrams)
      : null;

  double? get _driftG =>
      _driftGrams.length >= 2 ? ScaleCalibrationMath.drift(_driftGrams) : null;

  bool get _dirty => _zeroCounts != null || _captured.isNotEmpty;

  // ---------------- 動作 ----------------

  /// 從即時串流等一筆穩定的原始值;不穩定或出錯時顯示原因並回 null。
  Future<double?> _captureStable() async {
    setState(() {
      _recording = true;
      _error = null;
    });
    try {
      final v = await ScaleCalibrationOps.waitStableCounts(
        _live.stream,
        timeout: widget.stableTimeout,
        window: widget.stableWindow,
        toleranceCounts: _toleranceCounts,
      );
      if (v == null && mounted) {
        setState(() => _error = tr('讀數不穩定:請確認砝碼放穩、沒有碰到秤盤,再按一次「記錄」'));
      }
      return v;
    } on Object catch (e) {
      if (mounted) setState(() => _error = _state.errorMessage(e));
      return null;
    } finally {
      if (mounted) setState(() => _recording = false);
    }
  }

  Future<void> _recordZero() async {
    final v = await _captureStable();
    if (v != null && mounted) setState(() => _zeroCounts = v);
  }

  Future<void> _recordWeight() async {
    if (_captured.length >= _targets.length) return;
    final v = await _captureStable();
    if (v != null && mounted) setState(() => _captured.add(v));
  }

  Future<void> _recordRepeat() async {
    final v = await _captureStable();
    if (v == null || !mounted) return;
    setState(() {
      _repeatCounts.add(v);
      _awaitingRemoval = _repeatCounts.length < widget.repeatabilityCount;
    });
  }

  Future<void> _addWeight() async {
    final value = await showNumericKeypad(context, maxLength: 5);
    final w = double.tryParse(value ?? '');
    if (w == null || w <= 0 || !mounted) return;
    setState(() {
      if (!_weights.contains(w)) _weights = [..._weights, w]..sort();
    });
  }

  void _startDrift() {
    setState(() {
      _driftCounts.clear();
      _driftElapsed = Duration.zero;
      _driftRunning = true;
      _sampleDrift();
    });
    _driftTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      setState(() {
        _driftElapsed += const Duration(seconds: 1);
        if (_driftElapsed.inSeconds %
                math.max(1, widget.driftSampleEvery.inSeconds) ==
            0) {
          _sampleDrift();
        }
        if (_driftElapsed >= widget.driftDuration) _stopDrift();
      });
    });
  }

  /// 每分鐘一筆:取最近一秒讀數的平均,避免單筆雜訊。
  void _sampleDrift() {
    if (_recent.isEmpty) return;
    _driftCounts.add(_recent.reduce((a, b) => a + b) / _recent.length);
  }

  void _stopDrift() {
    _driftTimer?.cancel();
    _driftTimer = null;
    _driftRunning = false;
  }

  void _goTo(_Step step) {
    setState(() {
      _error = null;
      if (step == _Step.result) {
        _fit = null;
        _fitError = null;
        try {
          _fit = ScaleCalibrationMath.fit(_points);
        } on AppException catch (e) {
          _fitError = e.message;
        }
      }
      if (step == _Step.repeatability) _awaitingRemoval = false;
      _step = step;
    });
  }

  ScaleCalibration _buildCalibration() => ScaleCalibrationMath.build(
    _fit!,
    _points,
    at: DateTime.now(),
    repeatabilityStdG: _repeatabilityStd,
    driftG: _driftG,
  );

  Future<void> _save() async {
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final cal = _buildCalibration();
      await _state.saveScaleCalibration(cal, operator: _operator.text);
      messenger.showSnackBar(SnackBar(content: Text(tr('秤校正已儲存'))));
      navigator.pop(cal);
    } on Object catch (e) {
      if (mounted) {
        final message = _state.errorMessage(e);
        setState(() => _error = tr('儲存失敗:{error}', {'error': message}));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _leave() async {
    final navigator = Navigator.of(context);
    if (_dirty) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(tr('放棄這次秤校正?')),
          content: Text(tr('已記錄的讀數不會儲存,秤會繼續用原本的校正。')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('繼續校正')),
            ),
            FilledButton(
              key: const Key('cal-discard'),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('放棄')),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    unawaited(navigator.maybePop());
  }

  // ---------------- 畫面 ----------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      resizeToAvoidBottomInset: false,
      body: Stack(
        children: [
          Positioned(
            left: 17,
            top: 14,
            child: BackTile(width: 84, height: 80, onTap: _leave),
          ),
          Positioned(
            left: 118,
            width: 156,
            top: 26,
            child: fitTranslatedText(
              Text(
                tr('秤校正'),
                style: AppText.size(38, color: AppColors.navy).copyWith(
                  letterSpacing: L10n.current == AppLanguage.zhTW ? 4 : 0,
                ),
              ),
            ),
          ),
          Positioned(
            left: 290,
            right: 20,
            top: 30,
            child: _StepBar(current: _step),
          ),
          Positioned(
            left: 20,
            right: 20,
            top: 108,
            bottom: 14,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(width: 290, child: _buildLeft()),
                const SizedBox(width: 16),
                Expanded(child: _buildRight()),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLeft() {
    final grams = _latest == null ? null : _toGrams(_latest!);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: fitTranslatedText(
                      Text(
                        tr('即時讀數'),
                        style: AppText.size(20, color: AppColors.navy),
                      ),
                    ),
                  ),
                  if (_latest != null)
                    Icon(
                      _liveStable
                          ? Icons.check_circle_rounded
                          : Icons.sync_rounded,
                      color: _liveStable
                          ? AppColors.success
                          : AppColors.orangeText,
                      size: 26,
                    ),
                ],
              ),
              const SizedBox(height: 4),
              if (_liveError != null)
                Text(
                  _liveError!,
                  key: const Key('cal-live-error'),
                  style: AppText.size(18, color: AppColors.error),
                )
              else if (_latest == null && _noData)
                Text(
                  _noDataMessage,
                  key: const Key('cal-no-data'),
                  style: AppText.size(18, color: AppColors.orangeText),
                )
              else if (_latest == null)
                Text(
                  tr('等待秤回應…'),
                  style: AppText.size(22, color: AppColors.navy),
                )
              else ...[
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    grams == null ? '— g' : '${grams.toStringAsFixed(1)} g',
                    key: const Key('cal-live-grams'),
                    style: AppText.size(40, color: AppColors.navy),
                  ),
                ),
                Text(
                  tr('原始值 {counts}', {'counts': _latest!.toStringAsFixed(0)}),
                  key: const Key('cal-live-raw'),
                  style: AppText.size(20, color: Colors.black87),
                ),
                if (grams == null)
                  Text(
                    tr('尚未校正,只顯示原始值'),
                    style: AppText.size(16, color: Colors.black54),
                  ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: SingleChildScrollView(
            child: Text(
              _instruction,
              key: const Key('cal-instruction'),
              style: AppText.size(22, color: AppColors.navy),
            ),
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              _error!,
              key: const Key('cal-error'),
              style: AppText.size(18, color: AppColors.error),
            ),
          ),
        ..._leftActions(),
      ],
    );
  }

  String get _noDataMessage {
    final s = _scale.settings;
    if (s.kind == ScaleKind.serial &&
        s.baudRate != ScaleSettings.defaultBaudRate) {
      return tr(
        '沒有收到 RAW 讀數。ESP32 + HX711 韌體使用 {expected} 鮑率,目前設定為 {baud},請回硬體設定修改後再校正。',
        {'expected': ScaleSettings.defaultBaudRate, 'baud': s.baudRate},
      );
    }
    return tr('沒有收到讀數,請確認秤的 USB 已接上、裝置路徑正確。');
  }

  String get _instruction => switch (_step) {
    _Step.zero => tr('1. 清空秤盤 (只留底墊),不要碰觸秤,按「記錄空秤」。'),
    _Step.weights =>
      _captured.length >= _targets.length
          ? tr('所有砝碼都量好了,拿下砝碼後按「下一步」看結果。')
          : tr(
              '2. 把 {weight} 砝碼放在秤盤中央(第 {n} / {total} 次),放穩後按「記錄」。\n每次記錄後拿下再放上。',
              {
                'weight': _g(_targets[_captured.length]),
                'n': _captured.length % _repeats + 1,
                'total': _repeats,
              },
            ),
    _Step.result => tr('3. 檢查每點殘差與 R²;最大殘差超過 2 g 建議重做。'),
    _Step.repeatability =>
      _repeatCounts.length >= widget.repeatabilityCount
          ? tr('重複性量完了,拿下砝碼後按「下一步」。')
          : _awaitingRemoval
          ? tr('請拿下砝碼 (讀數回到接近 0 會自動繼續)。')
          : tr('4. 放上 {weight} 砝碼(第 {n} / {total} 次),放穩後按「記錄」。', {
              'weight': _g(widget.repeatabilityWeightG),
              'n': _repeatCounts.length + 1,
              'total': widget.repeatabilityCount,
            }),
    _Step.drift => tr(
      '5. (選做) 放上 {weight} 砝碼,按「開始」,{total} 分鐘內每 {every} 分鐘記一筆。可中途停止或略過。',
      {
        'weight': _g(widget.driftWeightG),
        'total': widget.driftDuration.inMinutes,
        'every': widget.driftSampleEvery.inMinutes,
      },
    ),
    _Step.save => tr('6. 確認結果後按「儲存校正」。之後每天開機只需要歸零。'),
  };

  List<Widget> _leftActions() {
    Widget big(String label, VoidCallback? onPressed, {Key? key}) =>
        PrimaryButton(
          key: key,
          label: label,
          width: 290,
          height: 84,
          fontSize: 32,
          loading: _recording,
          onPressed: _liveError == null ? onPressed : null,
        );
    switch (_step) {
      case _Step.zero:
        return [
          big(
            _zeroCounts == null ? tr('記錄空秤') : tr('重新記錄空秤'),
            _recordZero,
            key: const Key('cal-record'),
          ),
        ];
      case _Step.weights:
        return [
          big(
            tr('記錄'),
            _captured.length < _targets.length ? _recordWeight : null,
            key: const Key('cal-record'),
          ),
        ];
      case _Step.repeatability:
        final done = _repeatCounts.length >= widget.repeatabilityCount;
        if (_awaitingRemoval) {
          return [
            PrimaryButton(
              key: const Key('cal-removed'),
              label: tr('已拿下'),
              width: 290,
              height: 84,
              fontSize: 32,
              background: AppColors.periwinkle,
              onPressed: () => setState(() => _awaitingRemoval = false),
            ),
          ];
        }
        return [
          big(
            tr('記錄'),
            done ? null : _recordRepeat,
            key: const Key('cal-record'),
          ),
        ];
      case _Step.drift:
        return [
          if (_driftRunning)
            PrimaryButton(
              key: const Key('cal-drift-stop'),
              label: tr('停止'),
              width: 290,
              height: 84,
              fontSize: 32,
              background: AppColors.orangeText,
              onPressed: () => setState(_stopDrift),
            )
          else
            big(
              _driftCounts.isEmpty ? tr('開始') : tr('重新開始'),
              _startDrift,
              key: const Key('cal-drift-start'),
            ),
        ];
      case _Step.result:
      case _Step.save:
        return const [];
    }
  }

  Widget _buildRight() {
    return _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: switch (_step) {
              _Step.zero => _zeroView(),
              _Step.weights => _weightsView(),
              _Step.result => _resultView(),
              _Step.repeatability => _repeatabilityView(),
              _Step.drift => _driftView(),
              _Step.save => _saveView(),
            },
          ),
          const SizedBox(height: 10),
          _navigation(),
        ],
      ),
    );
  }

  Widget _navigation() {
    final (String label, VoidCallback? onNext, String? skip) = switch (_step) {
      _Step.zero => (
        tr('下一步'),
        _zeroCounts == null ? null : () => _goTo(_Step.weights),
        null,
      ),
      _Step.weights => (
        tr('下一步'),
        _captured.length >= _targets.length && _targets.isNotEmpty
            ? () => _goTo(_Step.result)
            : null,
        null,
      ),
      _Step.result => (
        tr('下一步'),
        _fit == null ? null : () => _goTo(_Step.repeatability),
        null,
      ),
      _Step.repeatability => (
        tr('下一步'),
        _repeatCounts.length >= widget.repeatabilityCount
            ? () => _goTo(_Step.drift)
            : null,
        tr('略過'),
      ),
      _Step.drift => (
        tr('下一步'),
        !_driftRunning && _driftCounts.length >= 2
            ? () => _goTo(_Step.save)
            : null,
        _driftRunning ? null : tr('略過'),
      ),
      _Step.save => (tr('儲存校正'), _saving ? null : _save, null),
    };
    final isSave = _step == _Step.save;
    return Row(
      children: [
        if (_step != _Step.zero)
          PrimaryButton(
            key: const Key('cal-prev'),
            label: tr('上一步'),
            width: 150,
            height: 60,
            fontSize: 26,
            background: AppColors.periwinkle,
            onPressed: _recording || _driftRunning || _saving
                ? null
                : () => _goTo(_Step.values[_step.index - 1]),
          ),
        const Spacer(),
        if (skip != null) ...[
          PrimaryButton(
            key: const Key('cal-skip'),
            label: skip,
            width: 130,
            height: 60,
            fontSize: 26,
            background: AppColors.periwinkle,
            onPressed: _recording ? null : () => _skip(),
          ),
          const SizedBox(width: 12),
        ],
        PrimaryButton(
          key: Key(isSave ? 'cal-save' : 'cal-next'),
          label: label,
          width: isSave ? 220 : 170,
          height: 60,
          fontSize: 26,
          loading: _saving,
          onPressed: _recording ? null : onNext,
        ),
      ],
    );
  }

  /// 略過重複性 / 漂移:不保留這一步的讀數。
  void _skip() {
    if (_step == _Step.repeatability) {
      _repeatCounts.clear();
      _goTo(_Step.drift);
    } else if (_step == _Step.drift) {
      _driftCounts.clear();
      _goTo(_Step.save);
    }
  }

  // ---- 各步驟右側內容 ----

  Widget _zeroView() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _Title(tr('空秤歸零')),
      const SizedBox(height: 8),
      Text(
        _zeroCounts == null
            ? tr('尚未記錄')
            : tr('空秤原始值:{counts}', {'counts': _zeroCounts!.toStringAsFixed(0)}),
        key: const Key('cal-zero-value'),
        style: AppText.size(28, color: AppColors.navy),
      ),
      const SizedBox(height: 12),
      Text(
        tr('每次「記錄」會等讀數連續 {n} 筆都在 ±{tol} g 內,取平均值。\n相機與秤開機需暖機 15 分鐘再校正。', {
          'n': widget.stableWindow,
          'tol': widget.stableToleranceG.toStringAsFixed(1),
        }),
        style: AppText.size(18, color: Colors.black87),
      ),
    ],
  );

  Widget _weightsView() {
    final editable = _captured.isEmpty;
    final next = _captured.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            _Title(tr('砝碼')),
            const SizedBox(width: 12),
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final w in _weights)
                    InputChip(
                      key: Key('cal-weight-${w.toStringAsFixed(0)}'),
                      label: Text(_g(w), style: AppText.size(18)),
                      deleteIcon: Icon(
                        Icons.close_rounded,
                        key: Key('cal-remove-weight-${w.toStringAsFixed(0)}'),
                      ),
                      onDeleted: editable && _weights.length > 1
                          ? () => setState(
                              () => _weights = [..._weights]..remove(w),
                            )
                          : null,
                    ),
                  if (editable)
                    ActionChip(
                      key: const Key('cal-add-weight'),
                      avatar: const Icon(Icons.add, color: AppColors.navy),
                      label: Text(tr('新增'), style: AppText.size(18)),
                      onPressed: _addWeight,
                    ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Text(tr('每個砝碼'), style: AppText.size(20, color: AppColors.navy)),
            IconButton(
              key: const Key('cal-repeats-minus'),
              iconSize: 34,
              onPressed: editable && _repeats > 1
                  ? () => setState(() => _repeats--)
                  : null,
              icon: const Icon(Icons.remove_circle_outline),
            ),
            Text(
              tr('{n} 次', {'n': _repeats}),
              key: const Key('cal-repeats'),
              style: AppText.size(22, color: AppColors.navy),
            ),
            IconButton(
              key: const Key('cal-repeats-plus'),
              iconSize: 34,
              onPressed: editable && _repeats < 10
                  ? () => setState(() => _repeats++)
                  : null,
              icon: const Icon(Icons.add_circle_outline),
            ),
            const Spacer(),
            if (!editable) ...[
              TextButton.icon(
                key: const Key('cal-undo'),
                onPressed: _recording
                    ? null
                    : () => setState(() => _captured.removeLast()),
                icon: const Icon(Icons.undo_rounded),
                label: Text(tr('刪除上一筆'), style: AppText.size(18)),
              ),
              TextButton.icon(
                key: const Key('cal-clear'),
                onPressed: _recording ? null : () => setState(_captured.clear),
                icon: const Icon(Icons.restart_alt_rounded),
                label: Text(tr('全部重來'), style: AppText.size(18)),
              ),
            ],
          ],
        ),
        Text(
          tr('進度 {done} / {total}', {'done': next, 'total': _targets.length}),
          key: const Key('cal-progress'),
          style: AppText.size(18, color: Colors.black54),
        ),
        const SizedBox(height: 4),
        Expanded(
          child: SingleChildScrollView(
            child: _Table(
              header: [
                tr('砝碼'),
                for (var r = 0; r < _repeats; r++) tr('第 {n} 次', {'n': r + 1}),
              ],
              rows: [
                for (var wi = 0; wi < _weights.length; wi++)
                  [
                    _g(_weights[wi]),
                    for (var r = 0; r < _repeats; r++)
                      switch (wi * _repeats + r) {
                        final i when i < next => _captured[i].toStringAsFixed(
                          0,
                        ),
                        final i when i == next => tr('▶ 放上'),
                        _ => '—',
                      },
                  ],
              ],
              highlight: (row, col) =>
                  col > 0 && row * _repeats + col - 1 == next,
            ),
          ),
        ),
      ],
    );
  }

  Widget _resultView() {
    final fit = _fit;
    if (fit == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _Title(tr('無法計算')),
          Text(
            _fitError ?? '',
            key: const Key('cal-fit-error'),
            style: AppText.size(22, color: AppColors.error),
          ),
        ],
      );
    }
    final points = _points;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 18,
          runSpacing: 4,
          children: [
            _Stat(
              tr('斜率'),
              '${fit.slopeGPerCount.toStringAsExponential(5)} g/count',
              key: const Key('cal-slope'),
            ),
            _Stat(tr('偏移'), '${fit.offsetCounts.toStringAsFixed(1)} counts'),
            _Stat('R²', fit.r2.toStringAsFixed(6), key: const Key('cal-r2')),
            _Stat(
              tr('最大殘差'),
              '${fit.maxAbsResidualG.toStringAsFixed(2)} g',
              key: const Key('cal-max-residual'),
            ),
          ],
        ),
        if (fit.exceedsResidualLimit)
          _Warning(
            key: const Key('cal-residual-warning'),
            text: tr(
              '最大殘差 {max} g 超過 {limit} g:請確認砝碼放在中央、秤盤水平沒有碰到東西,建議回上一步重量。',
              {
                'max': fit.maxAbsResidualG.toStringAsFixed(2),
                'limit': ScaleCalibrationMath.maxResidualWarningG
                    .toStringAsFixed(0),
              },
            ),
          ),
        const SizedBox(height: 6),
        Expanded(
          child: SingleChildScrollView(
            child: _Table(
              header: [tr('砝碼'), tr('原始值'), tr('換算'), tr('殘差')],
              rows: [
                for (var i = 0; i < points.length; i++)
                  [
                    _g(points[i].referenceG),
                    points[i].rawCounts.toStringAsFixed(0),
                    '${fit.toGrams(points[i].rawCounts).toStringAsFixed(2)} g',
                    '${fit.residualsG[i] >= 0 ? '+' : ''}'
                        '${fit.residualsG[i].toStringAsFixed(2)} g',
                  ],
              ],
              warn: (row) =>
                  fit.residualsG[row].abs() >
                  ScaleCalibrationMath.maxResidualWarningG,
            ),
          ),
        ),
      ],
    );
  }

  Widget _repeatabilityView() {
    final grams = _repeatGrams;
    final std = _repeatabilityStd;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: _Title(
                tr('重複性 {weight}', {'weight': _g(widget.repeatabilityWeightG)}),
              ),
            ),
            Text(
              '${grams.length} / ${widget.repeatabilityCount}',
              key: const Key('cal-repeat-progress'),
              style: AppText.size(24, color: AppColors.navy),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (var i = 0; i < grams.length; i++)
              _Cell('${i + 1}', '${grams[i].toStringAsFixed(2)} g'),
          ],
        ),
        const SizedBox(height: 12),
        if (std != null)
          _Stat(
            tr('標準差'),
            '${std.toStringAsFixed(3)} g',
            key: const Key('cal-repeat-std'),
          ),
        if (grams.length >= 2)
          _Stat(
            tr('最大 − 最小'),
            '${ScaleCalibrationMath.drift(grams).toStringAsFixed(2)} g',
          ),
      ],
    );
  }

  Widget _driftView() {
    final grams = _driftGrams;
    final total = widget.driftDuration;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: _Title(
                tr('漂移 {weight} (選做)', {'weight': _g(widget.driftWeightG)}),
              ),
            ),
            Text(
              '${_mmss(_driftElapsed)} / ${_mmss(total)}',
              key: const Key('cal-drift-elapsed'),
              style: AppText.size(26, color: AppColors.navy),
            ),
          ],
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(
          value: total.inSeconds == 0
              ? 0
              : (_driftElapsed.inSeconds / total.inSeconds).clamp(0, 1),
          minHeight: 10,
          color: AppColors.navy,
          backgroundColor: AppColors.periwinkleLight,
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 18,
          runSpacing: 4,
          children: [
            _Stat(tr('筆數'), '${grams.length}'),
            if (grams.isNotEmpty)
              _Stat(
                tr('目前變化'),
                '${(grams.last - grams.first).toStringAsFixed(2)} g',
              ),
            if (_driftG != null)
              _Stat(
                tr('最大變化'),
                '${_driftG!.toStringAsFixed(2)} g',
                key: const Key('cal-drift-max'),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: SingleChildScrollView(
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (var i = 0; i < grams.length; i++)
                  _Cell(
                    tr('{min} 分', {
                      'min': i * widget.driftSampleEvery.inMinutes,
                    }),
                    '${grams[i].toStringAsFixed(1)} g',
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _saveView() {
    final fit = _fit!;
    final std = _repeatabilityStd;
    final drift = _driftG;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: _Title(tr('校正結果'))),
              Text(tr('操作人員'), style: AppText.size(20, color: Colors.black54)),
              const SizedBox(width: 8),
              PillField(
                fieldKey: const Key('cal-operator'),
                controller: _operator,
                width: 260,
                height: 44,
                fontSize: 22,
                hint: tr('可不填'),
                inputFormatters: [
                  LengthLimitingTextInputFormatter(
                    CalibrationCheckScreen.maxOperatorLength,
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          _SummaryLine(
            tr('斜率'),
            '${fit.slopeGPerCount.toStringAsExponential(6)} g/count',
          ),
          _SummaryLine(
            tr('偏移'),
            '${fit.offsetCounts.toStringAsFixed(1)} counts',
          ),
          _SummaryLine('R²', fit.r2.toStringAsFixed(6)),
          _SummaryLine(
            tr('最大殘差'),
            '${fit.maxAbsResidualG.toStringAsFixed(2)} g',
          ),
          _SummaryLine(tr('量測點'), tr('{n} 點 (含空秤)', {'n': _points.length})),
          _SummaryLine(
            tr('重複性'),
            std == null
                ? tr('未量')
                : tr('標準差 {std} g', {'std': std.toStringAsFixed(3)}),
          ),
          _SummaryLine(
            tr('漂移'),
            drift == null
                ? tr('未量')
                : tr('最大變化 {g} g', {'g': drift.toStringAsFixed(2)}),
          ),
          if (fit.exceedsResidualLimit)
            _Warning(text: tr('最大殘差超過 2 g,仍可儲存,但建議重做校正。')),
        ],
      ),
    );
  }

  static String _g(double g) => g >= 1000 && g % 1000 == 0
      ? '${(g / 1000).toStringAsFixed(0)} kg'
      : '${g.toStringAsFixed(0)} g';

  static String _mmss(Duration d) =>
      '${d.inMinutes.toString().padLeft(2, '0')}:'
      '${(d.inSeconds % 60).toString().padLeft(2, '0')}';
}

class _StepBar extends StatelessWidget {
  const _StepBar({required this.current});
  final _Step current;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      for (final s in _Step.values) ...[
        Expanded(
          child: Container(
            height: 46,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: s == current
                  ? AppColors.navy
                  : s.index < current.index
                  ? AppColors.periwinkleLight
                  : Colors.white,
              borderRadius: BorderRadius.circular(23),
              border: Border.all(color: AppColors.navy, width: 2),
            ),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                '${s.index + 1} ${s.label}',
                style: AppText.size(
                  19,
                  color: s == current ? Colors.white : AppColors.navy,
                ),
              ),
            ),
          ),
        ),
        if (s != _Step.values.last) const SizedBox(width: 6),
      ],
    ],
  );
}

class _Panel extends StatelessWidget {
  const _Panel({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: AppColors.periwinkleLight.withValues(alpha: 0.25),
      borderRadius: BorderRadius.circular(16),
    ),
    child: child,
  );
}

class _Title extends StatelessWidget {
  const _Title(this.text);
  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: AppText.size(26, color: AppColors.navy));
}

class _Stat extends StatelessWidget {
  const _Stat(this.label, this.value, {super.key});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Text.rich(
    TextSpan(
      children: [
        TextSpan(
          text: '$label ',
          style: AppText.size(18, color: Colors.black54),
        ),
        TextSpan(
          text: value,
          style: AppText.size(22, color: AppColors.navy),
        ),
      ],
    ),
  );
}

class _SummaryLine extends StatelessWidget {
  const _SummaryLine(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: Row(
      children: [
        SizedBox(
          width: L10n.current == AppLanguage.zhTW ? 120 : 190,
          child: Padding(
            padding: EdgeInsets.only(
              right: L10n.current == AppLanguage.zhTW ? 0 : 8,
            ),
            child: Text(label, style: AppText.size(20, color: Colors.black54)),
          ),
        ),
        Expanded(
          child: Text(value, style: AppText.size(22, color: AppColors.navy)),
        ),
      ],
    ),
  );
}

class _Warning extends StatelessWidget {
  const _Warning({super.key, required this.text});
  final String text;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(top: 8),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(
      color: AppColors.orangeText.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: AppColors.orangeText, width: 2),
    ),
    child: Row(
      children: [
        const Icon(Icons.warning_amber_rounded, color: AppColors.orangeText),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: AppText.size(18, color: AppColors.orangeText),
          ),
        ),
      ],
    ),
  );
}

class _Cell extends StatelessWidget {
  const _Cell(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Container(
    width: 120,
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: AppColors.periwinkle),
    ),
    child: Column(
      children: [
        Text(label, style: AppText.size(14, color: Colors.black54)),
        Text(value, style: AppText.size(18, color: AppColors.navy)),
      ],
    ),
  );
}

/// 簡單的表格:表頭 + 文字列,可標示目前格或警告列。
class _Table extends StatelessWidget {
  const _Table({
    required this.header,
    required this.rows,
    this.highlight,
    this.warn,
  });

  final List<String> header;
  final List<List<String>> rows;
  final bool Function(int row, int col)? highlight;
  final bool Function(int row)? warn;

  @override
  Widget build(BuildContext context) {
    TableRow row(List<String> cells, {int? index}) => TableRow(
      decoration: BoxDecoration(
        color: index == null
            ? AppColors.periwinkleLight.withValues(alpha: 0.6)
            : (warn?.call(index) ?? false)
            ? AppColors.orangeText.withValues(alpha: 0.15)
            : Colors.white,
      ),
      children: [
        for (var c = 0; c < cells.length; c++)
          Container(
            height: 40,
            alignment: Alignment.center,
            color: index != null && (highlight?.call(index, c) ?? false)
                ? AppColors.ticketYellow
                : null,
            child: fitTranslatedText(
              Text(
                cells[c],
                style: AppText.size(
                  index == null ? 18 : 19,
                  color: AppColors.navy,
                ),
              ),
              alignment: Alignment.center,
            ),
          ),
      ],
    );
    return Table(
      border: TableBorder.all(
        color: AppColors.periwinkle,
        borderRadius: BorderRadius.circular(8),
      ),
      children: [
        row(header),
        for (var i = 0; i < rows.length; i++) row(rows[i], index: i),
      ],
    );
  }
}
