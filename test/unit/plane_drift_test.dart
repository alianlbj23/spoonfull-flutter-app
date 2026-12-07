import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/config/app_constants.dart';
import 'package:spoonfull_flutter_app/services/hardware/plane_drift.dart';

import '../helpers/bridge_fixture.dart';

List<PlaneMarker> _markers({
  double depthOffsetM = 0,
  double dx = 0,
  double dy = 0,
  Set<int> ids = const {0, 1, 2, 3},
  Set<int> noDepth = const {},
}) => [
  for (final (id, x, y, d) in const [
    (0, 387.0, 258.5, 0.41038),
    (1, 893.0, 257.0, 0.41051),
    (2, 895.5, 561.0, 0.41012),
    (3, 385.0, 563.5, 0.41020),
  ])
    if (ids.contains(id))
      PlaneMarker(
        id: id,
        x: x + dx,
        y: y + dy,
        depthM: noDepth.contains(id) ? null : d + depthOffsetM,
      ),
];

void main() {
  test('thresholds', () {
    expect(AppConstants.planeDriftMaxDepthMm, 5.0);
    expect(AppConstants.planeDriftMaxShiftPx, 12.0);
  });

  group('PlaneMarker.parseList', () {
    test('reads the bridge meta and round-trips through toJson', () {
      final parsed = PlaneMarker.parseList(bridgeMetaFixture()['markers'])!;
      expect(parsed.map((m) => m.id), [0, 1, 2, 3]);
      expect(parsed.first.x, 387.0);
      expect(parsed.first.y, 258.5);
      expect(parsed.first.depthM, 0.41038);
      expect(parsed.first.toJson(), {
        'id': 0,
        'center_px': [387.0, 258.5],
        'depth_m': 0.41038,
      });
      final again = PlaneMarker.parseList([for (final m in parsed) m.toJson()]);
      expect(again!.map((m) => m.depthM), parsed.map((m) => m.depthM));
    });

    test('null / absent / not a list → null', () {
      expect(PlaneMarker.parseList(null), isNull);
      expect(
        PlaneMarker.parseList(bridgeMetaFixture(markers: null)['markers']),
        isNull,
      );
      expect(PlaneMarker.parseList('x'), isNull);
      expect(PlaneMarker.parseList(const <Object?>[]), isEmpty);
    });

    test('null depth is kept as null; junk, other ids and duplicates are '
        'skipped', () {
      final parsed = PlaneMarker.parseList([
        {
          'id': 0,
          'center_px': [1, 2],
          'depth_m': null,
        },
        {
          'id': 7,
          'center_px': [1, 2],
          'depth_m': 0.4,
        },
        {'id': 1, 'center_px': 'x', 'depth_m': 0.4},
        {
          'id': 1,
          'center_px': [double.nan, 2],
          'depth_m': 0.4,
        },
        {
          'id': 0,
          'center_px': [9, 9],
          'depth_m': 0.4,
        },
        'junk',
        {
          'id': 2,
          'center_px': [3, 4],
          'depth_m': 0.4,
        },
      ])!;
      expect(parsed.map((m) => m.id), [0, 2]);
      expect(parsed.first.depthM, isNull);
      expect(parsed.first.x, 1.0);
    });
  });

  group('PlaneDrift.compare', () {
    test('identical → same', () {
      final d = PlaneDrift.compare(_markers(), _markers());
      expect(d.verdict, PlaneVerdict.same);
      expect(d.moved, isFalse);
      expect(d.compared, 4);
      expect(d.maxDepthDiffMm, 0);
      expect(d.maxShiftPx, 0);
    });

    test('measurement noise (0.1 mm, 0.1 px) → same', () {
      final d = PlaneDrift.compare(
        _markers(),
        _markers(depthOffsetM: 0.0001, dx: 0.1),
      );
      expect(d.verdict, PlaneVerdict.same);
      expect(d.maxDepthDiffMm, closeTo(0.1, 1e-6));
      expect(d.maxShiftPx, closeTo(0.1, 1e-6));
    });

    test('just under both thresholds → same', () {
      final d = PlaneDrift.compare(
        _markers(),
        _markers(depthOffsetM: 0.0049, dx: 11.9),
      );
      expect(d.verdict, PlaneVerdict.same);
    });

    test('exactly 5 mm and 12 px → same', () {
      final d = PlaneDrift.compare(
        const [PlaneMarker(id: 0, x: 0, y: 0, depthM: 0.400)],
        const [PlaneMarker(id: 0, x: 12, y: 0, depthM: 0.405)],
      );
      expect(d.verdict, PlaneVerdict.same);
    });

    test('plate raised 12.3 mm → moved (either direction)', () {
      final up = PlaneDrift.compare(
        _markers(),
        _markers(depthOffsetM: -0.0123),
      );
      expect(up.verdict, PlaneVerdict.moved);
      expect(up.moved, isTrue);
      expect(up.maxDepthDiffMm, closeTo(12.3, 1e-6));
      expect(up.summary, '深度差 12.3 mm');
      expect(
        PlaneDrift.compare(_markers(), _markers(depthOffsetM: 0.0123)).moved,
        isTrue,
      );
    });

    test('shifted sideways 20 px at the same depth → moved', () {
      final d = PlaneDrift.compare(_markers(), _markers(dx: 12, dy: 16));
      expect(d.verdict, PlaneVerdict.moved);
      expect(d.maxDepthDiffMm, 0);
      expect(d.maxShiftPx, closeTo(20, 1e-9));
      expect(d.summary, '位移 20 px');
    });

    test('both over → summary lists both', () {
      final d = PlaneDrift.compare(
        _markers(),
        _markers(depthOffsetM: 0.02, dx: 30),
      );
      expect(d.summary, '深度差 20.0 mm、位移 30 px');
    });

    test('missing data → unknown, never moved', () {
      for (final d in [
        PlaneDrift.compare(null, _markers(depthOffsetM: 0.05)),
        PlaneDrift.compare(_markers(), null),
        PlaneDrift.compare(null, null),
        PlaneDrift.compare(_markers(), const []),
        PlaneDrift.compare(const [], _markers()),
        // 沒有共同的標記
        PlaneDrift.compare(
          _markers(ids: {0, 1}),
          _markers(ids: {2, 3}, depthOffsetM: 0.05),
        ),
        // 共同的標記都沒有深度
        PlaneDrift.compare(_markers(noDepth: {0, 1, 2, 3}), _markers(dx: 100)),
      ]) {
        expect(d.verdict, PlaneVerdict.unknown);
        expect(d.moved, isFalse);
        expect(d.compared, 0);
      }
    });

    test('markers with a null depth on either side are ignored', () {
      // 0 在參考沒有深度、1 在這張沒有深度:它們就算位置差很多也不算。
      final reference = [
        ..._markers(ids: {0}, noDepth: {0}, dx: 500),
        ..._markers(ids: {1, 2, 3}),
      ];
      final current = [
        ..._markers(ids: {0, 2, 3}),
        ..._markers(ids: {1}, noDepth: {1}, dx: 500),
      ];
      final d = PlaneDrift.compare(reference, current);
      expect(d.verdict, PlaneVerdict.same);
      expect(d.compared, 2);
    });

    test('partial overlap: only the common markers are compared', () {
      final same = PlaneDrift.compare(_markers(), _markers(ids: {1, 3}));
      expect(same.verdict, PlaneVerdict.same);
      expect(same.compared, 2);

      final moved = PlaneDrift.compare(
        _markers(ids: {0, 1, 2}),
        _markers(ids: {2, 3}, depthOffsetM: 0.03),
      );
      expect(moved.verdict, PlaneVerdict.moved);
      expect(moved.compared, 1);
      expect(moved.maxDepthDiffMm, closeTo(30, 1e-6));
    });

    test('the worst marker decides', () {
      final current = [
        ..._markers(ids: {0, 1, 2}),
        ..._markers(ids: {3}, depthOffsetM: 0.008),
      ];
      final d = PlaneDrift.compare(_markers(), current);
      expect(d.moved, isTrue);
      expect(d.maxDepthDiffMm, closeTo(8, 1e-6));
    });
  });
}
