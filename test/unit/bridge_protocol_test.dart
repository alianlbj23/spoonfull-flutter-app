import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/services/hardware/bridge_protocol.dart';

void main() {
  List<BridgeMessage> parse(Iterable<List<int>> chunks) {
    final out = <BridgeMessage>[];
    final parser = BridgeMessageParser(out.add);
    for (final c in chunks) {
      parser.add(c);
    }
    return out;
  }

  List<int> msg(String kind, List<int> payload) => [
    ...utf8.encode('$kind ${payload.length}\n'),
    ...payload,
  ];

  test('splits messages that arrive in one chunk', () {
    final frame = List<int>.generate(300, (i) => i & 0xff);
    final got = parse([
      [...msg('ready', utf8.encode('{"a":1}')), ...msg('frame', frame)],
    ]);
    expect(got.map((m) => m.kind), ['ready', 'frame']);
    expect(utf8.decode(got[0].payload), '{"a":1}');
    expect(got[1].payload, frame);
  });

  test('reassembles a message split across chunks, header included', () {
    final frame = List<int>.generate(1000, (i) => (i * 7) & 0xff);
    final bytes = [
      ...msg('frame', frame),
      ...msg('captured', [1, 2, 3]),
    ];
    // 一次 1 byte、一次 17 bytes 兩種切法都要得到同樣的結果
    for (final size in [1, 17, 999]) {
      final chunks = <List<int>>[];
      for (var i = 0; i < bytes.length; i += size) {
        chunks.add(bytes.sublist(i, (i + size).clamp(0, bytes.length)));
      }
      final got = parse(chunks);
      expect(got.map((m) => m.kind), ['frame', 'captured'], reason: '$size');
      expect(got[0].payload, frame);
      expect(got[1].payload, [1, 2, 3]);
    }
  });

  test('empty payload and payload containing newlines are fine', () {
    final got = parse([msg('error', []), msg('error', utf8.encode('a\nb\n'))]);
    expect(got.length, 2);
    expect(got[0].payload, isEmpty);
    expect(utf8.decode(got[1].payload), 'a\nb\n');
  });

  test('bad header throws', () {
    expect(
      () => parse([utf8.encode('garbage\n')]),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => parse([utf8.encode('frame abc\n')]),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => parse([List.filled(200, 0x41)]),
      throwsA(isA<FormatException>()),
      reason: '沒有換行的垃圾不能無限累積',
    );
  });

  group('aruco message', () {
    ArucoMarkers? aruco(String json) =>
        ArucoMarkers.tryParse(utf8.encode(json));

    test('parses the bridge payload', () {
      // deploy/realsense_bridge.py:json.dumps({"ids": ids, "count": len(ids)})
      final all = aruco('{"ids": [0, 1, 2, 3], "count": 4}')!;
      expect(all.ids, [0, 1, 2, 3]);
      expect(all.allVisible, isTrue);
      expect(all.missing, isEmpty);

      final some = aruco('{"ids":[1,3],"count":2}')!;
      expect(some.visible, [1, 3]);
      expect(some.missing, [0, 2]);
      expect(some.allVisible, isFalse);

      final none = aruco('{"ids": [], "count": 0}')!;
      expect(none.visible, isEmpty);
      expect(none.missing, [0, 1, 2, 3]);
    });

    test('ids outside 0-3 do not count as required markers', () {
      final m = aruco('{"ids": [0, 2, 7, 49], "count": 4}')!;
      expect(m.ids, [0, 2, 7, 49]);
      expect(m.visible, [0, 2]);
      expect(m.missing, [1, 3]);
      expect(aruco('{"ids": [4, 5, 6, 7], "count": 4}')!.allVisible, isFalse);
    });

    test('ids are de-duplicated and sorted; count is not trusted', () {
      final m = aruco('{"ids": [3, 1, 3, 0], "count": 99}')!;
      expect(m.ids, [0, 1, 3]);
      expect(m.missing, [2]);
      expect(m, ArucoMarkers([0, 1, 3]));
      expect(m, isNot(ArucoMarkers([0, 1, 2])));
      // 沒有 count 也可以
      expect(aruco('{"ids": [0, 1, 2, 3]}')!.allVisible, isTrue);
    });

    test('malformed payloads give null', () {
      for (final bad in [
        '',
        'not json',
        '{"ids": [0, 1',
        '[0, 1, 2, 3]',
        '4',
        'null',
        '{"count": 4}',
        '{"ids": null, "count": 0}',
        '{"ids": "0,1,2,3", "count": 4}',
        '{"ids": [0, "1", 2], "count": 3}',
        '{"ids": [0, 1.5], "count": 2}',
        '{"ids": [0, null], "count": 2}',
      ]) {
        expect(aruco(bad), isNull, reason: bad);
      }
      expect(ArucoMarkers.tryParse([0xff, 0xfe, 0x7b]), isNull);
    });
  });
}
