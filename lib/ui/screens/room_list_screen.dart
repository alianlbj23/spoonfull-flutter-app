import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../data/models/api_models.dart';
import '../../data/models/room_data.dart';
import '../../l10n/l10n.dart';
import '../../state/hardware_state.dart';
import '../../state/record_state.dart';
import '../../state/sync_state.dart';
import '../widgets/app_assets.dart';
import '../widgets/buttons.dart';
import '../widgets/page_background.dart';
import '../widgets/speech_bubble.dart';
import 'bed_list_screen.dart';
import 'calibration_check_screen.dart';

/// 病房列表。藍色 = 拍攝首頁,橘色 = 膳食攝影紀錄。
class RoomListScreen extends StatelessWidget {
  const RoomListScreen({super.key, required this.color});

  final TileColor color;

  bool get _isCapture => color == TileColor.blue;

  void _openRoom(BuildContext context, RoomData room) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => BedListScreen(room: room, color: color),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<RecordState>();
    final sync = context.watch<SyncState>();
    final rooms = state.rooms;
    // 每日檢查只是提醒 (PDF 每天開機檢查):顯示在拍攝首頁,不擋用餐紀錄。
    // 這個畫面每次重建都會重算,所以隔天 (換日) 也會再出現。
    final dailyCheckDue =
        _isCapture &&
        context.select<HardwareState, bool>((s) => s.dailyCheckDue);
    // 拍攝時發現相機或秤盤被移動過:比每日檢查的提醒優先,一直顯示到重做空秤校正合格。
    final recalibrationNeeded =
        _isCapture &&
        context.select<HardwareState, bool>((s) => s.recalibrationNeeded);

    return PageBackground(
      child: Column(
        children: [
          if (recalibrationNeeded)
            _CalibrationBanner(
              bannerKey: const Key('recalibration-banner'),
              buttonKey: const Key('recalibration-start'),
              text: tr('相機或秤盤被移動過,請清空秤盤重新校正'),
              button: tr('重新校正'),
              buttonWidth: 190,
              kind: CalibrationKind.calibration,
            )
          else if (dailyCheckDue)
            _CalibrationBanner(
              bannerKey: const Key('daily-check-banner'),
              buttonKey: const Key('daily-check-start'),
              text: tr('今天還沒做每日檢查'),
              button: tr('開始每日檢查'),
              buttonWidth: 250,
              kind: CalibrationKind.dailyCheck,
            )
          else
            const SizedBox(height: 40),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Image.asset(color.cheerMascot, width: 128),
              const SizedBox(width: 14),
              SpeechBubble(
                text: _isCapture ? tr('在這裡開始進行拍照記錄!') : tr('在這裡可以查看攝影紀錄!'),
                color: color.text,
                width: 560,
                height: 88,
              ),
            ],
          ),
          const SizedBox(height: 28),
          Expanded(
            child: rooms.isEmpty
                ? _EmptyRooms(
                    loading: state.loading || sync.isSyncing,
                    onRefresh: sync.refreshNow,
                  )
                : RefreshIndicator(
                    onRefresh: sync.refreshNow,
                    child: GridView.builder(
                      padding: const EdgeInsets.fromLTRB(90, 0, 90, 24),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 3,
                            mainAxisSpacing: 10,
                            crossAxisSpacing: 31,
                            mainAxisExtent: 96,
                          ),
                      itemCount: rooms.length,
                      itemBuilder: (context, i) => GradientTile(
                        key: Key('room-${rooms[i].roomId}'),
                        label: rooms[i].roomName,
                        color: color,
                        onTap: () => _openRoom(context, rooms[i]),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

/// 拍攝首頁上方的提醒條,不擋操作:
/// 「今天還沒做每日檢查」一直顯示到今天有一次合格的檢查;
/// 「相機或秤盤被移動過」一直顯示到空秤校正合格,按鈕直接開空秤校正的拍攝前確認。
class _CalibrationBanner extends StatelessWidget {
  const _CalibrationBanner({
    required this.bannerKey,
    required this.buttonKey,
    required this.text,
    required this.button,
    required this.buttonWidth,
    required this.kind,
  });

  final Key bannerKey;
  final Key buttonKey;
  final String text;
  final String button;
  final double buttonWidth;
  final CalibrationKind kind;

  @override
  Widget build(BuildContext context) => Container(
    key: bannerKey,
    height: 72,
    margin: const EdgeInsets.fromLTRB(40, 8, 40, 6),
    padding: const EdgeInsets.only(left: 16, right: 8),
    decoration: BoxDecoration(
      color: const Color(0xFFFFF1EA),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: AppColors.orangeText, width: 2),
    ),
    child: Row(
      children: [
        const Icon(
          Icons.warning_amber_rounded,
          color: AppColors.orangeText,
          size: 36,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              text,
              style: AppText.size(30, color: AppColors.orangeText),
            ),
          ),
        ),
        const SizedBox(width: 10),
        PrimaryButton(
          key: buttonKey,
          label: button,
          width: buttonWidth,
          height: 54,
          fontSize: 28,
          background: AppColors.orangeText,
          onPressed: () => CalibrationCheckScreen.open(context, kind),
        ),
      ],
    ),
  );
}

class _EmptyRooms extends StatelessWidget {
  const _EmptyRooms({required this.loading, required this.onRefresh});

  final bool loading;
  final Future<void> Function() onRefresh;

  @override
  Widget build(BuildContext context) {
    if (loading) {
      return const Center(
        child: CircularProgressIndicator(color: AppColors.periwinkle),
      );
    }
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Image.asset(AppAssets.mascotPixelWorried, width: 170),
        const SizedBox(height: 16),
        Text(
          tr('尚無病房資料,請確認網路後重新整理'),
          style: AppText.size(28, color: AppColors.periwinkle),
        ),
        const SizedBox(height: 20),
        PrimaryButton(
          label: tr('重新整理'),
          width: 240,
          height: 70,
          fontSize: 32,
          onPressed: onRefresh,
        ),
        const SizedBox(height: 40),
      ],
    );
  }
}
