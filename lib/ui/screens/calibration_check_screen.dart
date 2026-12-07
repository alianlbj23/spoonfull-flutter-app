import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/api_models.dart';
import '../../l10n/date_format.dart';
import '../../l10n/l10n.dart';
import '../../services/calibration_service.dart';
import '../../state/hardware_state.dart';
import '../widgets/buttons.dart';
import '../widgets/fit_translated_text.dart';
import '../widgets/pill_field.dart';
import '../widgets/work_progress.dart';

/// 空秤校正與每日檢查共用的流程 (《RealSense 便當攝食量測實驗流程》3-1、3-4、每天開機檢查):
/// 拍攝前確認 (可順手記操作人員與當天溫濕度) → (秤歸零) → 拍空秤盤上傳 →
/// server 當場回合格 / 不合格。
///
/// 每日檢查發現空秤校正不能用了 (相機或秤盤被移動過、還沒有校正) 會自動接著重做空秤校正,
/// 結果合成一句話顯示。
///
/// 只是提醒與檢查,不擋用餐紀錄:隨時可以按返回離開 (拍攝上傳中除外)。
class CalibrationCheckScreen extends StatefulWidget {
  const CalibrationCheckScreen({super.key, required this.kind});

  final CalibrationKind kind;

  /// 操作人員名字的長度上限。
  static const maxOperatorLength = 30;

  /// 以整個畫面開啟 (蓋過左側欄);回傳這次是否合格。
  static Future<bool?> open(BuildContext context, CalibrationKind kind) =>
      Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute<bool>(
          builder: (_) => CalibrationCheckScreen(kind: kind),
        ),
      );

  @override
  State<CalibrationCheckScreen> createState() => _CalibrationCheckScreenState();
}

enum _Phase { checklist, running, result, error }

class _CalibrationCheckScreenState extends State<CalibrationCheckScreen> {
  late final HardwareState _state;
  late CalibrationKind _kind = widget.kind;
  _Phase _phase = _Phase.checklist;

  /// 目前在歸零 (true) 還是拍攝上傳 (false)。
  bool _taring = false;

  /// 這一輪有沒有歸零;失敗原因放 [_tareError]。
  bool _tared = false;
  String? _tareError;

  /// 每日檢查正在自動重做空秤校正。
  bool _recalibrating = false;

  CalibrationRecord? _record;

  /// 自動重做空秤校正時的說明 (原因 + 結果);沒有自動校正為 null,顯示 [_record] 的訊息。
  String? _autoMessage;
  String? _error;

  /// 操作人員與當天溫濕度:都可不填,只寫進本機校正紀錄。
  /// 名字預填上次的;溫濕度每天不同,不預填。
  late final TextEditingController _operator;
  final _temperature = TextEditingController();
  final _humidity = TextEditingController();
  String? _temperatureError;
  String? _humidityError;

  bool get _isCalibration => _kind == CalibrationKind.calibration;

  @override
  void initState() {
    super.initState();
    _state = context.read<HardwareState>();
    _operator = TextEditingController(text: _state.lastOperator);
  }

  @override
  void dispose() {
    _operator.dispose();
    _temperature.dispose();
    _humidity.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    // 溫濕度可不填;填了但不是合理的數字就先請操作的人改,不拍。
    final (temperature, temperatureError) = CalibrationEnvironment.parseInput(
      _temperature.text,
      name: tr('溫度'),
      unit: '°C',
      min: CalibrationEnvironment.minTemperatureC,
      max: CalibrationEnvironment.maxTemperatureC,
    );
    final (humidity, humidityError) = CalibrationEnvironment.parseInput(
      _humidity.text,
      name: tr('濕度'),
      unit: '%',
      min: CalibrationEnvironment.minHumidityPct,
      max: CalibrationEnvironment.maxHumidityPct,
    );
    if (temperatureError != null || humidityError != null) {
      setState(() {
        _temperatureError = temperatureError;
        _humidityError = humidityError;
        _phase = _Phase.checklist;
      });
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    final canTare = _state.scaleCanTare;
    setState(() {
      _temperatureError = null;
      _humidityError = null;
      _phase = _Phase.running;
      _taring = canTare;
      _tared = false;
      _tareError = null;
      _recalibrating = false;
      _record = null;
      _autoMessage = null;
      _error = null;
    });
    if (canTare) {
      // 歸零失敗不擋拍攝:世界座標只看影像與深度,備註給操作的人知道就好。
      final tareError = await _state.tareForCalibration();
      if (!mounted) return;
      setState(() {
        _taring = false;
        _tared = tareError == null;
        _tareError = tareError;
      });
    }
    final environment = CalibrationEnvironment(
      temperatureC: temperature,
      humidityPct: humidity,
    );
    try {
      final CalibrationRecord record;
      String? autoMessage;
      if (_isCalibration) {
        record = await _state.runCalibration(
          _kind,
          operator: _operator.text,
          environment: environment,
        );
      } else {
        final run = await _state.runDailyCheck(
          operator: _operator.text,
          environment: environment,
          onRecalibrating: () {
            // 之後這個畫面就是空秤校正 (標題、重拍都跟著換)。
            if (mounted) {
              setState(() {
                _recalibrating = true;
                _kind = CalibrationKind.calibration;
              });
            }
          },
        );
        record = run.record;
        if (run.recalibrated) autoMessage = run.message;
      }
      if (!mounted) return;
      setState(() {
        _record = record;
        _autoMessage = autoMessage;
        _phase = _Phase.result;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _state.calibrationErrorMessage(e);
        _phase = _Phase.error;
      });
    }
  }

  void _leave() {
    if (_phase == _Phase.running) return;
    Navigator.of(context).pop(_record?.ok ?? false);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 拍攝上傳中不能離開 (結果會寫進本機紀錄,中途離開就看不到了)。
      canPop: _phase != _Phase.running,
      child: Scaffold(
        backgroundColor: Colors.white,
        resizeToAvoidBottomInset: false,
        body: Stack(
          children: [
            Positioned(
              left: 17,
              top: 14,
              child: Opacity(
                opacity: _phase == _Phase.running ? 0.4 : 1,
                child: BackTile(
                  key: const Key('calib-back'),
                  width: 84,
                  height: 80,
                  onTap: _leave,
                ),
              ),
            ),
            Positioned(
              left: 118,
              right: 20,
              top: 26,
              child: fitTranslatedText(
                Text(
                  _kind.label,
                  key: const Key('calib-title'),
                  style: AppText.size(38, color: AppColors.navy).copyWith(
                    letterSpacing: L10n.current == AppLanguage.zhTW ? 4 : 0,
                  ),
                ),
              ),
            ),
            Positioned(
              left: 20,
              right: 20,
              top: 108,
              bottom: 14,
              child: Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: AppColors.periwinkleLight.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: switch (_phase) {
                  _Phase.checklist => _checklist(),
                  _Phase.running => _running(),
                  _Phase.result => _result(_record!),
                  _Phase.error => _failed(),
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------- 拍攝前確認 ----------------

  Widget _checklist() {
    final remaining = _state.warmupRemaining;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: SingleChildScrollView(child: _checkItems(remaining)),
              ),
              const SizedBox(width: 16),
              SizedBox(
                width: 290,
                child: SingleChildScrollView(child: _logInputs()),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Align(
          alignment: Alignment.centerRight,
          child: PrimaryButton(
            key: const Key('calib-start'),
            label: tr('已確認,開始拍攝'),
            width: 360,
            height: 84,
            fontSize: 34,
            onPressed: _start,
          ),
        ),
      ],
    );
  }

  Widget _checkItems(Duration remaining) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(tr('拍攝前請確認'), style: AppText.size(28, color: AppColors.navy)),
      const SizedBox(height: 8),
      if (_isCalibration && _state.recalibrationNeeded)
        _Note(
          key: const Key('calib-moved'),
          text: tr('拍攝時發現相機或秤盤的位置和上次空秤校正時不同,請清空秤盤後重新校正。'),
        ),
      _CheckItem(tr('相機與秤已通電暖機 15 分鐘')),
      if (remaining > Duration.zero)
        _Note(
          key: const Key('calib-warmup'),
          text: tr('還需暖機約 {min} 分鐘。現在拍讀值可能會漂,建議等一下;急用時仍可繼續。', {
            'min': _minutes(remaining),
          }),
        ),
      _CheckItem(tr('秤盤已清空,只留底墊與 4 個 ArUco 標記')),
      _CheckItem(tr('手和袖子離開畫面')),
      const SizedBox(height: 10),
      Text(
        _isCalibration
            ? tr('什麼時候要做空秤校正:安裝完成、相機或秤被移動或撞到、換秤盤、重做相機校正、更新相機韌體之後。')
            : tr('每天開機後做一次,確認相機與秤盤沒有被動過。'),
        key: const Key('calib-when'),
        style: AppText.size(20, color: Colors.black87),
      ),
    ],
  );

  /// 操作人員與當天溫濕度 (校正紀錄要記日期、人員、項目、結果;每天開機要記溫濕度)。
  Widget _logInputs() {
    Widget field({
      required String label,
      required String keyName,
      required TextEditingController controller,
      String? error,
      TextInputType? keyboardType,
      List<TextInputFormatter>? inputFormatters,
      VoidCallback? onChanged,
    }) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 6),
        Text(label, style: AppText.size(20, color: AppColors.navy)),
        const SizedBox(height: 2),
        PillField(
          fieldKey: Key(keyName),
          controller: controller,
          error: error != null,
          width: 290,
          height: 46,
          fontSize: 22,
          keyboardType: keyboardType,
          inputFormatters: inputFormatters,
          onChanged: onChanged == null ? null : (_) => onChanged(),
        ),
        if (error != null)
          Text(
            error,
            key: Key('$keyName-error'),
            style: AppText.size(16, color: AppColors.error),
          ),
      ],
    );
    const number = TextInputType.numberWithOptions(decimal: true, signed: true);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(tr('紀錄 (可不填)'), style: AppText.size(24, color: AppColors.navy)),
        field(
          label: tr('操作人員'),
          keyName: 'calib-operator',
          controller: _operator,
          inputFormatters: [
            LengthLimitingTextInputFormatter(
              CalibrationCheckScreen.maxOperatorLength,
            ),
          ],
        ),
        field(
          label: tr('溫度 °C'),
          keyName: 'calib-temperature',
          controller: _temperature,
          error: _temperatureError,
          keyboardType: number,
          onChanged: () {
            if (_temperatureError != null) {
              setState(() => _temperatureError = null);
            }
          },
        ),
        field(
          label: tr('濕度 %'),
          keyName: 'calib-humidity',
          controller: _humidity,
          error: _humidityError,
          keyboardType: number,
          onChanged: () {
            if (_humidityError != null) setState(() => _humidityError = null);
          },
        ),
      ],
    );
  }

  // ---------------- 拍攝上傳中 ----------------

  Widget _running() => Column(
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      Text(
        _taring
            ? tr('秤歸零中,請勿碰觸秤盤…')
            : _recalibrating
            ? tr('相機或秤盤的位置變了,自動重新做空秤校正中,請勿碰觸秤盤…')
            : tr('拍攝空秤盤並上傳中,請勿碰觸秤盤…'),
        key: const Key('calib-progress'),
        textAlign: TextAlign.center,
        style: AppText.size(32, color: AppColors.navy),
      ),
      const SizedBox(height: 28),
      if (_taring)
        const SizedBox.square(
          dimension: 56,
          child: CircularProgressIndicator(
            color: AppColors.navy,
            strokeWidth: 6,
          ),
        )
      else
        // 自動重新校正是第二輪拍攝上傳:換一個 key,進度條從頭開始。
        WorkProgress(
          key: ValueKey('calib-work-$_recalibrating'),
          captureEstimate: Duration(
            seconds: _isCalibration || _recalibrating ? 8 : 5,
          ),
        ),
      if (_tareError != null) ...[const SizedBox(height: 12), _tareNote()],
    ],
  );

  // ---------------- 結果 ----------------

  Widget _result(CalibrationRecord record) {
    final ok = record.ok;
    final color = ok ? AppColors.success : AppColors.error;
    final stats = _numericStats(record.result.stats);
    final id = record.result.calibrationId;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      ok ? Icons.check_circle_rounded : Icons.cancel_rounded,
                      color: color,
                      size: 60,
                    ),
                    const SizedBox(width: 12),
                    Text(
                      ok ? tr('合格') : tr('不合格'),
                      key: const Key('calib-result'),
                      style: AppText.size(48, color: color),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  _autoMessage ?? record.message,
                  key: const Key('calib-message'),
                  style: AppText.size(26, color: AppColors.navy),
                ),
                const SizedBox(height: 6),
                Text(
                  [
                    if (id.isNotEmpty) tr('編號 {id}', {'id': id}),
                    formatAppDateTime(
                      record.at.toLocal(),
                      chineseHyphens: true,
                    ),
                    if (record.attribution.isNotEmpty) record.attribution,
                  ].join(' · '),
                  key: const Key('calib-id'),
                  style: AppText.size(18, color: Colors.black54),
                ),
                if (stats.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final e in stats.entries)
                        _StatCell(
                          key: Key('calib-stat-${e.key}'),
                          label: e.key,
                          value: _number(e.value),
                        ),
                    ],
                  ),
                ],
                if (_tareError != null) ...[
                  const SizedBox(height: 10),
                  _tareNote(),
                ] else if (_tared) ...[
                  const SizedBox(height: 10),
                  Text(
                    tr('拍攝前秤已歸零'),
                    key: const Key('calib-tared'),
                    style: AppText.size(18, color: Colors.black54),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            if (ok)
              PrimaryButton(
                key: const Key('calib-done'),
                label: tr('完成'),
                width: 240,
                height: 84,
                fontSize: 34,
                onPressed: _leave,
              )
            else
              PrimaryButton(
                key: const Key('calib-retake'),
                label: tr('重拍'),
                width: 220,
                height: 84,
                fontSize: 34,
                onPressed: _start,
              ),
          ],
        ),
      ],
    );
  }

  // ---------------- 相機 / 網路錯誤 ----------------

  Widget _failed() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Expanded(
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.error_outline_rounded,
                    color: AppColors.orangeText,
                    size: 60,
                  ),
                  const SizedBox(width: 12),
                  Text(
                    tr('沒有完成'),
                    style: AppText.size(44, color: AppColors.orangeText),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                _error ?? '',
                key: const Key('calib-error'),
                style: AppText.size(26, color: AppColors.navy),
              ),
              const SizedBox(height: 8),
              Text(
                _isCalibration
                    ? tr('這次沒有結果,也不算做過空秤校正。')
                    : tr('這次沒有結果,也不算做過每日檢查。'),
                style: AppText.size(20, color: Colors.black87),
              ),
              if (_tareError != null) ...[
                const SizedBox(height: 10),
                _tareNote(),
              ],
            ],
          ),
        ),
      ),
      const SizedBox(height: 10),
      Align(
        alignment: Alignment.centerRight,
        child: PrimaryButton(
          key: const Key('calib-retry'),
          label: tr('重試'),
          width: 240,
          height: 84,
          fontSize: 34,
          onPressed: _start,
        ),
      ),
    ],
  );

  Widget _tareNote() => _Note(
    key: const Key('calib-tare-note'),
    text: tr('秤沒有歸零:{error}\n不影響這次拍攝;之後可到硬體設定按「歸零」。', {'error': _tareError}),
  );

  /// 無條件進位到分鐘 (剩 20 秒也說「約 1 分鐘」)。
  static int _minutes(Duration d) => (d.inSeconds / 60).ceil();

  /// server 給什麼數字就顯示什麼 (不寫死欄位)。
  static Map<String, num> _numericStats(Map<String, Object?> stats) => {
    for (final e in stats.entries)
      if (e.value case final num v when v.isFinite) e.key: v,
  };

  static String _number(num v) {
    if (v is int || v == v.roundToDouble() && v.abs() < 1e9) {
      return v.toStringAsFixed(0);
    }
    final text = v.toStringAsFixed(3);
    return text.replaceFirst(RegExp(r'0+$'), '');
  }
}

class _CheckItem extends StatelessWidget {
  const _CheckItem(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Icon(Icons.check_box_rounded, color: AppColors.navy, size: 34),
        const SizedBox(width: 10),
        Expanded(
          child: Text(text, style: AppText.size(26, color: AppColors.navy)),
        ),
      ],
    ),
  );
}

/// 橘色的提醒 (暖機不足、秤沒有歸零):看得到但不擋流程。
class _Note extends StatelessWidget {
  const _Note({super.key, required this.text});
  final String text;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.symmetric(vertical: 4),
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
            style: AppText.size(20, color: AppColors.orangeText),
          ),
        ),
      ],
    ),
  );
}

class _StatCell extends StatelessWidget {
  const _StatCell({super.key, required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(minWidth: 150, maxWidth: 440),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: AppColors.periwinkle),
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppText.size(16, color: Colors.black54),
        ),
        Text(value, style: AppText.size(24, color: AppColors.navy)),
      ],
    ),
  );
}
