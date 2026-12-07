import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:spoonfull_flutter_app/core/errors/app_exception.dart';
import 'package:spoonfull_flutter_app/data/api/api_client.dart';
import 'package:spoonfull_flutter_app/data/api/api_repository.dart';
import 'package:spoonfull_flutter_app/data/models/api_models.dart';
import 'package:spoonfull_flutter_app/services/hardware/capture_meta.dart';

import '../helpers/bridge_fixture.dart';

ApiClient _client(
  MockClientHandler handler, {
  void Function()? onUnauthorized,
}) => ApiClient(
  baseUrlProvider: () => 'http://server.local:8080/',
  httpClient: MockClient(handler),
  interceptors: [
    AuthInterceptor(() async => 'tok-123'),
    UnauthorizedInterceptor(onUnauthorized ?? () {}),
  ],
);

http.Response _json(Object body, int status) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

/// multipart 的一個檔案欄位。
class _FilePart {
  _FilePart(this.fileName, this.contentType, this.bytes);
  final String fileName;
  final String contentType;
  final List<int> bytes;
}

/// 把送出的 multipart/form-data 拆成文字欄位與檔案欄位。
class _Multipart {
  _Multipart(this.fields, this.files);

  final Map<String, String> fields;
  final Map<String, _FilePart> files;

  /// 所有欄位名稱 (文字 + 檔案)。
  Set<String> get names => {...fields.keys, ...files.keys};

  static _Multipart parse(http.Request req) {
    final type = req.headers['content-type']!;
    expect(type, startsWith('multipart/form-data'));
    final boundary = RegExp(r'boundary=(.+)$').firstMatch(type)!.group(1)!;
    // 檔案內容不是 UTF-8:用 latin1 一個 byte 對一個字元,切完再轉回來。
    final text = latin1.decode(req.bodyBytes);
    final fields = <String, String>{};
    final files = <String, _FilePart>{};
    for (final raw in text.split('--$boundary').skip(1)) {
      if (raw.startsWith('--')) break;
      final split = raw.indexOf('\r\n\r\n');
      final head = raw.substring(0, split).toLowerCase();
      // 內容後面跟著 \r\n (下一個 boundary 之前)。
      final content = raw.substring(split + 4, raw.length - 2);
      final rawHead = raw.substring(0, split);
      final name = RegExp(r'name="([^"]*)"').firstMatch(rawHead)!.group(1)!;
      final fileName = RegExp(r'filename="([^"]*)"').firstMatch(rawHead);
      expect(
        fields.containsKey(name) || files.containsKey(name),
        isFalse,
        reason: 'duplicate part $name',
      );
      if (fileName == null) {
        fields[name] = utf8.decode(latin1.encode(content));
      } else {
        final ct = RegExp(r'content-type: *([^\r\n;]+)').firstMatch(head);
        files[name] = _FilePart(
          fileName.group(1)!,
          ct?.group(1)?.trim() ?? '',
          latin1.encode(content),
        );
      }
    }
    return _Multipart(fields, files);
  }
}

void main() {
  test('adds bearer token and parses rooms', () async {
    late http.Request captured;
    final repo = HttpApiRepository(
      _client((req) async {
        captured = req;
        return _json({
          'success': true,
          'data': {
            'rooms': [
              {
                'place_id': 'A',
                'room_id': 'R1',
                'room_name': '101',
                'beds_count': 3,
                'updated_at': 100,
              },
            ],
            'timestamp': 200,
          },
        }, 200);
      }),
    );

    final res = await repo.fetchRooms(placeId: 'A', lastUpdated: 50);

    expect(captured.headers['Authorization'], 'Bearer tok-123');
    expect(captured.url.path, '/api/machine/rooms/');
    expect(captured.url.queryParameters, {
      'place_id': 'A',
      'last_updated': '50',
    });
    expect(res.rooms.single.roomName, '101');
    expect(res.timestamp, 200);
  });

  group('meal record upload', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('spoonfull_up'));
    tearDown(() => tmp.deleteSync(recursive: true));

    MealRecordUpload upload({
      String image = 'a.jpg',
      String? mealId = 'M1',
      String phase = 'before',
      String? depth,
      String? meta,
      Map<String, Object?>? edgeResult,
    }) => MealRecordUpload(
      imagePath: '${tmp.path}/$image',
      bedId: 'B1',
      patientId: 'P1',
      mealId: mealId,
      mealTimeSlot: 'T1',
      beforeAfter: phase,
      captureTime: 1,
      deviceId: 'D',
      clientRecordId: 'c1',
      depthPath: depth,
      depthMetaPath: meta,
      edgeResult: edgeResult,
    );

    http.Response ok(http.Request req) => _json({
      'success': true,
      'data': {'record_id': '7', 'ai_status': 'pending'},
    }, 200);

    /// 送出一筆,回傳拆開的 multipart。
    Future<_Multipart> send(MealRecordUpload u) async {
      late http.Request captured;
      final repo = HttpApiRepository(
        _client((req) async {
          captured = req;
          return ok(req);
        }),
      );
      final result = await repo.uploadMealRecord(u);
      expect(result.recordId, '7');
      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/machine/records/');
      return _Multipart.parse(captured);
    }

    test(
      'fallback and restored queue uploads leave meal_id out entirely',
      () async {
        File('${tmp.path}/a.jpg').writeAsBytesSync([0xFF, 0xD8, 1, 2]);
        for (final phase in ['before', 'after']) {
          final queued = upload(phase: phase, mealId: null).toJson();
          expect(queued.containsKey('meal_id'), isFalse);
          final body = await send(MealRecordUpload.fromJson(queued));
          expect(body.fields.containsKey('meal_id'), isFalse);
          expect(body.fields['before_after'], phase);
          expect(body.fields['client_record_id'], 'c1');
          expect(body.files.containsKey('image'), isTrue);
        }
        expect((await send(upload())).fields['meal_id'], 'M1');
      },
    );

    test(
      'adds the optional response fields without changing pending success',
      () {
        final result = MealRecordResult.fromJson({
          'record_id': 72,
          'meal_id': null,
          'menu_status': 'pending',
          'before_record_id': 71,
          'depth_status': 'ok',
          'duplicate': true,
        });
        expect(result.recordId, '72');
        expect(result.mealId, isNull);
        expect(result.menuStatus, 'pending');
        expect(result.beforeRecordId, '71');
        expect(result.depthStatus, 'ok');
        expect(result.duplicate, isTrue);
      },
    );

    test('sends depth file and capture_meta text field with the PNG', () async {
      const colorBytes = [0x89, 0x50, 0x4E, 0x47, 1, 2, 0xFF, 0x00];
      const depthBytes = [0x89, 0x50, 0x4E, 0x47, 3, 4, 0x0D, 0x0A, 0xFE];
      final metaText = jsonEncode(
        CaptureMeta.fromBridge(
          bridgeMetaFixture(),
          appVersion: '1.0.7',
          scale: const {'stable': true, 'samples': 5, 'std_g': 0.3},
        ),
      );
      File('${tmp.path}/a.png').writeAsBytesSync(colorBytes);
      File('${tmp.path}/a_depth.png').writeAsBytesSync(depthBytes);
      File('${tmp.path}/a_depth.json').writeAsStringSync(metaText);

      final body = await send(
        upload(
          image: 'a.png',
          depth: '${tmp.path}/a_depth.png',
          meta: '${tmp.path}/a_depth.json',
          edgeResult: const {'weight_source': 'scale', 'depth_attached': true},
        ),
      );

      // 檔案欄位只有 image 與 depth,都是 PNG 原檔。
      expect(body.files.keys.toSet(), {'image', 'depth'});
      final image = body.files['image']!;
      expect(image.fileName, 'a.png');
      expect(image.contentType, 'image/png');
      expect(image.bytes, colorBytes);
      final depth = body.files['depth']!;
      expect(depth.fileName, 'a_depth.png');
      expect(depth.contentType, 'image/png');
      expect(depth.bytes, depthBytes);

      // capture_meta 是文字欄位 (不是檔案),內容就是 meta 檔原文。
      expect(body.fields['capture_meta'], metaText);
      expect(
        (jsonDecode(body.fields['capture_meta']!) as Map)['schema_version'],
        '1.0',
      );
      // 舊欄位 depth_meta 不再送。
      expect(body.names, isNot(contains('depth_meta')));
      expect(body.fields.keys.toSet(), {
        'bed_id',
        'patient_id',
        'meal_id',
        'meal_time_slot',
        'before_after',
        'capture_time',
        'device_id',
        'client_record_id',
        'edge_result',
        'capture_meta',
      });
      expect(body.fields['client_record_id'], 'c1');
      expect(jsonDecode(body.fields['edge_result']!), {
        'weight_source': 'scale',
        'depth_attached': true,
      });
    });

    test('uploadProgress rises to 1 while sending and resets after', () async {
      final seen = <double?>[];
      void record() => seen.add(uploadProgress.value);
      uploadProgress.addListener(record);
      addTearDown(() => uploadProgress.removeListener(record));
      // 比一個分塊 (16 KB) 大,進度才會分好幾次回報。
      File('${tmp.path}/a.jpg').writeAsBytesSync(List.filled(50000, 7));
      await send(upload());
      expect(seen.first, 0);
      expect(seen.last, isNull);
      final sent = seen.whereType<double>().toList();
      expect(sent.last, 1);
      expect(sent.length, greaterThan(3));
      for (var i = 1; i < sent.length; i++) {
        expect(sent[i], greaterThanOrEqualTo(sent[i - 1]));
      }
      expect(uploadProgress.value, isNull);
    });

    test('JPEG photo keeps its own content type', () async {
      File('${tmp.path}/a.jpg').writeAsBytesSync([0xFF, 0xD8, 1, 2]);
      final body = await send(upload());
      expect(body.files['image']!.contentType, 'image/jpeg');
      expect(body.files['image']!.fileName, 'a.jpg');
    });

    /// 只送 RGB:沒有 depth 檔案欄位,也沒有 capture_meta / depth_meta。
    void expectRgbOnly(_Multipart body) {
      expect(body.files.keys.toSet(), {'image'});
      expect(body.names, isNot(contains('depth')));
      expect(body.names, isNot(contains('capture_meta')));
      expect(body.names, isNot(contains('depth_meta')));
    }

    Future<void> expectRefused(MealRecordUpload u) async {
      var sent = false;
      final repo = HttpApiRepository(
        _client((req) async {
          sent = true;
          return ok(req);
        }),
      );
      await expectLater(
        repo.uploadMealRecord(u),
        throwsA(
          isA<AppException>()
              .having((e) => e.code, 'code', 'DEPTH_MISSING')
              .having((e) => e.type, 'type', AppErrorType.localValidation),
        ),
      );
      expect(sent, isFalse, reason: '沒有深度的照片不送出');
    }

    test('uploads RGB only when the record never had depth', () async {
      File('${tmp.path}/a.jpg').writeAsBytesSync([0xFF, 0xD8, 1, 2]);
      expectRgbOnly(await send(upload()));
    });

    test('a record whose depth is unusable is not uploaded', () async {
      File('${tmp.path}/a.jpg').writeAsBytesSync([0xFF, 0xD8, 1, 2]);
      final depthPath = '${tmp.path}/a_depth.png';
      final metaPath = '${tmp.path}/a_depth.json';
      // 深度檔不見了
      await expectRefused(
        upload(
          depth: '${tmp.path}/missing.png',
          meta: '${tmp.path}/missing.json',
        ),
      );
      File(depthPath).writeAsBytesSync([0x89, 0x50, 3, 4]);
      // meta 檔不見
      await expectRefused(upload(depth: depthPath, meta: metaPath));
      // 沒給 meta 路徑
      await expectRefused(upload(depth: depthPath));
      // meta 壞掉
      File(metaPath).writeAsStringSync('{"schema_version": ');
      await expectRefused(upload(depth: depthPath, meta: metaPath));
      // 不是物件 / schema_version 不是字串
      File(metaPath).writeAsStringSync('[1, 2]');
      await expectRefused(upload(depth: depthPath, meta: metaPath));
      File(metaPath).writeAsStringSync('{"schema_version": 1}');
      await expectRefused(upload(depth: depthPath, meta: metaPath));
    });

    test(
      'queued upload with an old-format meta file is not uploaded',
      () async {
        // 舊版 App 留在離線佇列裡的項目:深度已對齊到彩色、單位 mm,meta 沒有
        // schema_version。不能當成原始深度送出,整筆不送、要重拍。
        File('${tmp.path}/a.jpg').writeAsBytesSync([0xFF, 0xD8, 1, 2]);
        File('${tmp.path}/a_depth.png').writeAsBytesSync([0x89, 0x50, 3, 4]);
        File('${tmp.path}/a_depth.json').writeAsStringSync(
          jsonEncode({
            'serial': '123456789012',
            'width': 1280,
            'height': 720,
            'depth_unit_m': 0.001,
            'aligned_to': 'color',
            'fx': 908.3,
            'stats': {'center_median_mm': 575},
          }),
        );
        final queued = MealRecordUpload.fromJson({
          'bed_id': 'B1',
          'patient_id': 'P1',
          'meal_id': 'M1',
          'meal_time_slot': 'T1',
          'before_after': 'after',
          'capture_time': 5,
          'device_id': 'D',
          'local_id': 'old-1',
          'weight_g': 388.4,
          'edge_result': {'weight_source': 'scale', 'depth_attached': true},
          'image_path': '${tmp.path}/a.jpg',
          'depth_path': '${tmp.path}/a_depth.png',
          'depth_meta_path': '${tmp.path}/a_depth.json',
        });
        await expectRefused(queued);
      },
    );

    test('missing photo is a non-retryable local error', () async {
      final repo = HttpApiRepository(_client((req) async => ok(req)));
      await expectLater(
        repo.uploadMealRecord(upload()),
        throwsA(
          isA<AppException>().having((e) => e.code, 'code', 'IMAGE_MISSING'),
        ),
      );
    });
  });

  group('calibration upload', () {
    late Directory tmp;
    late String metaText;
    const colorBytes = [0x89, 0x50, 0x4E, 0x47, 9, 8, 7];
    const depthBytes = [0x89, 0x50, 0x4E, 0x47, 6, 5, 0xFF, 0x00, 4];

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('spoonfull_cal');
      metaText = jsonEncode(
        CaptureMeta.fromBridge(
          bridgeMetaFixture(frames: 30),
          appVersion: '1.0.7',
        ),
      );
      File('${tmp.path}/c.png').writeAsBytesSync(colorBytes);
      File('${tmp.path}/c_depth.png').writeAsBytesSync(depthBytes);
      File('${tmp.path}/c_depth.json').writeAsStringSync(metaText);
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    CalibrationUpload upload({
      CalibrationKind kind = CalibrationKind.calibration,
    }) => CalibrationUpload(
      kind: kind,
      imagePath: '${tmp.path}/c.png',
      depthPath: '${tmp.path}/c_depth.png',
      captureMetaPath: '${tmp.path}/c_depth.json',
      deviceId: 'DEV-9',
      captureTime: 1794794531,
      clientRecordId: 'cal-uuid-1',
    );

    test('posts kind, ids, capture_meta, image and depth', () async {
      late http.Request captured;
      final repo = HttpApiRepository(
        _client((req) async {
          captured = req;
          return _json({
            'success': true,
            'data': {
              'calibration_id': 31,
              'status': 'ok',
              'reason': null,
              'stats': {'inlier_ratio': 0.97, 'rms_mm': 0.6, 'tilt_deg': 1.8},
            },
          }, 200);
        }),
      );
      final result = await repo.uploadCalibration(upload());

      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/machine/calibrations/');
      expect(captured.headers['Authorization'], 'Bearer tok-123');
      final body = _Multipart.parse(captured);
      expect(body.fields, {
        'kind': 'calibration',
        'device_id': 'DEV-9',
        'capture_time': '1794794531',
        'client_record_id': 'cal-uuid-1',
        'capture_meta': metaText,
      });
      expect(body.files.keys.toSet(), {'image', 'depth'});
      expect(body.files['image']!.fileName, 'c.png');
      expect(body.files['image']!.contentType, 'image/png');
      expect(body.files['image']!.bytes, colorBytes);
      expect(body.files['depth']!.fileName, 'c_depth.png');
      expect(body.files['depth']!.contentType, 'image/png');
      expect(body.files['depth']!.bytes, depthBytes);
      // 沒有住民、沒有菜。
      for (final f in ['bed_id', 'patient_id', 'meal_id', 'weight_g']) {
        expect(body.names, isNot(contains(f)), reason: f);
      }

      expect(result.ok, isTrue);
      expect(result.status, 'ok');
      expect(result.calibrationId, '31');
      expect(result.reason, isNull);
      expect(result.stats, {
        'inlier_ratio': 0.97,
        'rms_mm': 0.6,
        'tilt_deg': 1.8,
      });
    });

    test('daily_check kind and a failed result with reason / stats', () async {
      late http.Request captured;
      final repo = HttpApiRepository(
        _client((req) async {
          captured = req;
          return _json({
            'success': true,
            'data': {
              'calibration_id': 'CAL-32',
              'status': 'failed',
              'reason': 'marker_shift',
              'stats': {'marker_shift_mm': 4.2, 'plate_height_median_mm': 0.3},
            },
          }, 200);
        }),
      );
      final result = await repo.uploadCalibration(
        upload(kind: CalibrationKind.dailyCheck),
      );
      expect(_Multipart.parse(captured).fields['kind'], 'daily_check');
      // 不合格是結果,不是例外。
      expect(result.ok, isFalse);
      expect(result.status, 'failed');
      expect(result.calibrationId, 'CAL-32');
      expect(result.reason, 'marker_shift');
      expect(result.stats['marker_shift_mm'], 4.2);
    });

    test('result parsing tolerates missing fields', () {
      final empty = CalibrationResult.fromJson(const {});
      expect(empty.ok, isFalse, reason: '沒有 status 不能當成合格');
      expect(empty.status, 'failed');
      expect(empty.calibrationId, '');
      expect(empty.reason, isNull);
      expect(empty.stats, isEmpty);

      final blank = CalibrationResult.fromJson(const {
        'status': 'ok',
        'reason': '',
        'stats': 'n/a',
      });
      expect(blank.ok, isTrue);
      expect(blank.reason, isNull);
      expect(blank.stats, isEmpty);

      const failed = CalibrationResult(
        calibrationId: '5',
        status: 'failed',
        reason: 'plate_not_empty',
        stats: {'plate_height_median_mm': 12.5},
      );
      final back = CalibrationResult.fromJson(failed.toJson());
      expect(back.calibrationId, '5');
      expect(back.status, 'failed');
      expect(back.reason, 'plate_not_empty');
      expect(back.stats, failed.stats);

      expect(CalibrationKind.parse('daily_check'), CalibrationKind.dailyCheck);
      expect(CalibrationKind.parse('calibration'), CalibrationKind.calibration);
      expect(CalibrationKind.calibration.wire, 'calibration');
      expect(CalibrationKind.dailyCheck.wire, 'daily_check');
    });

    test('server errors are thrown as usual', () async {
      final repo = HttpApiRepository(
        _client(
          (req) async => _json({
            'success': false,
            'error': {'code': 'INVALID_KIND', 'message': 'bad kind'},
          }, 400),
        ),
      );
      await expectLater(
        repo.uploadCalibration(upload()),
        throwsA(isA<AppException>().having((e) => e.statusCode, 'status', 400)),
      );
    });

    test('missing or unusable files fail locally without a request', () async {
      var requests = 0;
      final repo = HttpApiRepository(
        _client((req) async {
          requests++;
          return _json({
            'success': true,
            'data': {'calibration_id': '1', 'status': 'ok'},
          }, 200);
        }),
      );
      Future<void> expectIncomplete(String reason) => expectLater(
        repo.uploadCalibration(upload()),
        throwsA(
          isA<AppException>()
              .having((e) => e.type, 'type', AppErrorType.localValidation)
              .having((e) => e.code, 'code', 'IMAGE_MISSING'),
        ),
        reason: reason,
      );

      final image = File('${tmp.path}/c.png');
      final depth = File('${tmp.path}/c_depth.png');
      final meta = File('${tmp.path}/c_depth.json');

      image.deleteSync();
      await expectIncomplete('no image');
      image.writeAsBytesSync(colorBytes);

      depth.deleteSync();
      await expectIncomplete('no depth');
      depth.writeAsBytesSync(depthBytes);

      meta.deleteSync();
      await expectIncomplete('no meta');
      // bridge 的原始 meta (還沒組成 capture_meta) 不能直接上傳
      meta.writeAsStringSync(jsonEncode(bridgeMetaFixture()));
      await expectIncomplete('bridge meta, not capture_meta');
      meta.writeAsStringSync('not json');
      await expectIncomplete('bad json');

      expect(requests, 0);
      meta.writeAsStringSync(metaText);
      expect((await repo.uploadCalibration(upload())).ok, isTrue);
      expect(requests, 1);
    });
  });

  group('device authorization flow', () {
    test('pair/start is sent without Authorization header', () async {
      late http.Request captured;
      final repo = HttpApiRepository(
        _client((req) async {
          captured = req;
          return _json({
            'success': true,
            'data': {
              'device_code': 'c' * 64,
              'pairing_code': 'K7QM42XP',
              'expires_in': 600,
              'interval': 5,
            },
          }, 200);
        }),
      );
      final r = await repo.startPairing(hardwareId: 'hw-1', appVersion: 'dev');
      expect(captured.url.path, '/api/machine/pair/start/');
      expect(captured.headers.containsKey('Authorization'), isFalse);
      expect(captured.headers.containsKey(ApiClient.skipAuthHeader), isFalse);
      expect(jsonDecode(captured.body), {
        'hardware_id': 'hw-1',
        'app_version': 'dev',
      });
      expect(r.deviceCode, 'c' * 64);
      expect(r.pairingCode, 'K7QM42XP');
      expect(r.expiresIn, 600);
      expect(r.interval, 5);
    });

    test('pair/start fills in defaults and rejects a missing code', () {
      final r = PairingStart.fromJson({
        'device_code': 'x',
        'pairing_code': 'y',
      });
      expect(r.expiresIn, 600);
      expect(r.interval, 5);
      expect(
        () => PairingStart.fromJson({'pairing_code': 'y'}),
        throwsA(isA<AppException>()),
      );
    });

    test('pair/poll parses pending and approved', () async {
      final responses = [
        {'status': 'pending'},
        {
          'status': 'approved',
          'device_token': 'spf_secret',
          'device_id': 12,
          'device_name': 'A棟2樓',
        },
      ];
      late http.Request captured;
      final repo = HttpApiRepository(
        _client((req) async {
          captured = req;
          return _json({'success': true, 'data': responses.removeAt(0)}, 200);
        }),
      );
      final pending = await repo.pollPairing('c' * 64);
      expect(captured.url.path, '/api/machine/pair/poll/');
      expect(captured.headers.containsKey('Authorization'), isFalse);
      expect(jsonDecode(captured.body), {'device_code': 'c' * 64});
      expect(pending.approved, isFalse);

      final approved = await repo.pollPairing('c' * 64);
      expect(approved.approved, isTrue);
      expect(approved.deviceToken, 'spf_secret');
      expect(approved.serverDeviceId, 12);
      expect(approved.deviceName, 'A棟2樓');
    });

    test('approved without a token is a parse error', () {
      expect(
        () => PairingPoll.fromJson({'status': 'approved', 'device_id': 1}),
        throwsA(
          isA<AppException>().having((e) => e.type, 'type', AppErrorType.parse),
        ),
      );
      expect(
        () => PairingPoll.fromJson({'status': 'weird'}),
        throwsA(isA<AppException>()),
      );
    });

    test('me is sent with the bearer token', () async {
      late http.Request captured;
      final repo = HttpApiRepository(
        _client((req) async {
          captured = req;
          return _json({
            'success': true,
            'data': {'device_id': 12, 'device_name': 'A棟2樓', 'location': 'A'},
          }, 200);
        }),
      );
      final me = await repo.fetchMe();
      expect(captured.url.path, '/api/machine/me/');
      expect(captured.headers['Authorization'], 'Bearer tok-123');
      expect(me.serverDeviceId, 12);
      expect(me.deviceName, 'A棟2樓');
      expect(me.location, 'A');
    });
  });

  group('error mapping (spec 6.1)', () {
    Future<AppException> errorFor(int status, [Object? body]) async {
      final client = _client((_) async => _json(body ?? {}, status));
      try {
        await client.get('x');
      } on AppException catch (e) {
        return e;
      }
      fail('expected exception');
    }

    test('401 → unauthorized and notifies', () async {
      var notified = false;
      final client = _client(
        (_) async => _json({}, 401),
        onUnauthorized: () => notified = true,
      );
      await expectLater(
        client.get('x'),
        throwsA(
          isA<AppException>().having(
            (e) => e.type,
            'type',
            AppErrorType.unauthorized,
          ),
        ),
      );
      expect(notified, isTrue);
    });

    test('TOKEN_EXPIRED code → unauthorized', () async {
      final e = await errorFor(400, {
        'success': false,
        'error': {'code': 'TOKEN_EXPIRED', 'message': 'expired'},
      });
      expect(e.type, AppErrorType.unauthorized);
    });

    test('403 envelope → forbidden, not retryable', () async {
      final e = await errorFor(403, {
        'success': false,
        'error': {'code': 'FORBIDDEN', 'message': '無權限'},
      });
      expect(e.type, AppErrorType.forbidden);
      expect(e.isRetryable, isFalse);
    });

    test('422 → validation', () async {
      expect((await errorFor(422)).type, AppErrorType.validation);
    });

    test('400 carries server code/message', () async {
      final e = await errorFor(400, {
        'success': false,
        'error': {'code': 'INVALID_BED_ID', 'message': '床位ID無效'},
      });
      expect(e.type, AppErrorType.client);
      expect(e.code, 'INVALID_BED_ID');
      expect(e.message, '床位ID無效');
    });

    test('500 → server, retryable', () async {
      final e = await errorFor(503);
      expect(e.type, AppErrorType.server);
      expect(e.isRetryable, isTrue);
    });

    test('connection failure → network, retryable', () async {
      final client = _client((_) async => throw http.ClientException('down'));
      await expectLater(
        client.get('x'),
        throwsA(
          isA<AppException>()
              .having((e) => e.type, 'type', AppErrorType.network)
              .having((e) => e.isRetryable, 'retryable', isTrue),
        ),
      );
    });
  });

  group('retry semantics', () {
    Future<AppException> errorFrom(http.Response response) async {
      final client = _client((_) async => response);
      try {
        await client.get('x');
      } on AppException catch (e) {
        return e;
      }
      fail('expected exception');
    }

    http.Response html(int status) => http.Response(
      '<html><body>Cloudflare</body></html>',
      status,
      headers: {'content-type': 'text/html'},
    );

    Map<String, Object?> envelope(String code, [bool? retryable]) => {
      'success': false,
      'error': {'code': code, 'message': 'm', 'retryable': ?retryable},
    };

    test('server retryable flag wins over the status code', () async {
      final e1 = await errorFrom(_json(envelope('X', true), 422));
      expect(e1.isRetryable, isTrue);
      final e2 = await errorFrom(_json(envelope('X', false), 503));
      expect(e2.isRetryable, isFalse);
    });

    test('older server: 4xx envelope is final, 408/429/5xx retry', () async {
      expect(
        (await errorFrom(_json(envelope('BAD'), 400))).isRetryable,
        isFalse,
      );
      expect((await errorFrom(_json(envelope('V'), 422))).isRetryable, isFalse);
      expect((await errorFrom(_json(envelope('T'), 408))).isRetryable, isTrue);
      expect(
        (await errorFrom(_json(envelope('THROTTLED'), 429))).isRetryable,
        isTrue,
      );
      expect((await errorFrom(_json(envelope('E'), 500))).isRetryable, isTrue);
    });

    test('HTML from a proxy is always retryable and never unpairs', () async {
      var notified = false;
      for (final status in [200, 302, 401, 403, 404, 502, 530]) {
        final client = _client(
          (_) async => html(status),
          onUnauthorized: () => notified = true,
        );
        try {
          await client.get('x');
          fail('expected exception');
        } on AppException catch (e) {
          expect(e.isRetryable, isTrue, reason: 'HTTP $status');
          expect(e.type, isNot(AppErrorType.unauthorized));
          expect(e.statusCode, status);
        }
      }
      expect(notified, isFalse);
    });

    test('JSON body without envelope on 4xx is retryable', () async {
      expect(
        (await errorFrom(_json({'detail': 'x'}, 400))).isRetryable,
        isTrue,
      );
    });

    test('Retry-After seconds are carried on the exception', () async {
      final e = await errorFrom(
        http.Response(
          jsonEncode(envelope('THROTTLED', true)),
          429,
          headers: {'content-type': 'application/json', 'retry-after': '42'},
        ),
      );
      expect(e.code, 'THROTTLED');
      expect(e.retryAfter, const Duration(seconds: 42));
    });

    test('parseRetryAfter accepts seconds and HTTP dates', () {
      expect(ApiClient.parseRetryAfter('7'), const Duration(seconds: 7));
      expect(ApiClient.parseRetryAfter(null), isNull);
      expect(ApiClient.parseRetryAfter('soon'), isNull);
      final now = DateTime.utc(2026, 10, 14, 12);
      expect(
        ApiClient.parseRetryAfter('Wed, 14 Oct 2026 12:01:00 GMT', now: now),
        const Duration(minutes: 1),
      );
    });

    test('socket and TLS errors are retryable network errors', () async {
      for (final error in <IOException>[
        const SocketException('refused'),
        const HandshakeException('bad cert'),
      ]) {
        final client = _client((_) async => throw error);
        await expectLater(
          client.get('x'),
          throwsA(
            isA<AppException>()
                .having((e) => e.type, 'type', AppErrorType.network)
                .having((e) => e.isRetryable, 'retryable', isTrue),
          ),
        );
      }
    });
  });

  group('health check', () {
    test(
      'uses api/machine/health/ without auth and reads server_time',
      () async {
        late http.Request captured;
        final serverTime = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 600;
        final client = _client((req) async {
          captured = req;
          return _json({
            'success': true,
            'data': {
              'status': 'ok',
              'server_time': serverTime,
              'api_version': 1,
            },
          }, 200);
        });
        final health = await client.checkHealth();
        expect(captured.url.path, '/api/machine/health/');
        expect(captured.headers.containsKey('Authorization'), isFalse);
        expect(health.reachable, isTrue);
        expect(health.legacy, isFalse);
        expect(health.apiVersion, 1);
        expect(health.hasClockSkew, isTrue, reason: '機台快了 10 分鐘');
        expect(health.clockSkewWarning, contains('快'));
        expect(await client.ping(), isTrue);
      },
    );

    test('small clock difference gives no warning', () async {
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final client = _client(
        (_) async => _json({
          'success': true,
          'data': {'status': 'ok', 'server_time': now - 30},
        }, 200),
      );
      final health = await client.checkHealth();
      expect(health.hasClockSkew, isFalse);
      expect(health.clockSkewWarning, isNull);
    });

    test('404 falls back to the old any-response ping', () async {
      final paths = <String>[];
      final client = _client((req) async {
        paths.add(req.url.path);
        return req.url.path.endsWith('health/')
            ? http.Response('<h1>Not Found</h1>', 404)
            : http.Response('hello', 200);
      });
      final health = await client.checkHealth();
      expect(health.legacy, isTrue);
      expect(health.reachable, isTrue);
      expect(paths, ['/api/machine/health/', '/']);
    });

    test('502 from the proxy is unreachable (no fallback)', () async {
      final client = _client(
        (_) async => http.Response('<html>502 Bad Gateway</html>', 502),
      );
      final health = await client.checkHealth();
      expect(health.reachable, isFalse);
      expect(health.legacy, isFalse);
    });
  });

  test('record response flags and meal hints are parsed', () async {
    final repo = HttpApiRepository(
      _client(
        (_) async => _json({
          'success': true,
          'data': {
            'current_slot': 'lunch',
            'time_slots': [
              {
                'time_slot_id': 'lunch',
                'start_time': '11:00',
                'end_time': '13:30',
              },
            ],
            'meals': [
              {
                'meal_id': '7',
                'meal_name': '軟食',
                'meal_type': 'lunch',
                'meal_time_slot': 'lunch',
                'assigned_patient_ids': ['12', 13],
              },
            ],
            'timestamp': 5,
          },
        }, 200),
      ),
    );
    final res = await repo.fetchMeals();
    expect(res.currentSlot, 'lunch');
    expect(res.meals.single.mealTimeSlot, 'lunch');
    expect(res.meals.single.assignedPatientIds, ['12', '13']);
    expect(res.meals.single.isAssignedTo('13'), isTrue);

    final result = MealRecordResult.fromJson({
      'record_id': '9',
      'duplicate': true,
      'assignment_mismatch': false,
      'bed_mismatch': true,
    });
    expect(result.duplicate, isTrue);
    expect(result.assignmentMismatch, isFalse);
    expect(result.bedMismatch, isTrue);
    expect(MealRecordResult.fromJson({'record_id': '1'}).bedMismatch, isFalse);
  });
}
