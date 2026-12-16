import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spoonfull_flutter_app/config/app_constants.dart';

void main() {
  // App 要的相機元件版本與 CI 發佈的版本 (deploy/camera-runtime/VERSION) 必須一致,
  // 否則 App 會去下載一個不存在的 Release。
  test(
    'camera runtime VERSION file matches AppConstants.cameraRuntimeVersion',
    () {
      final v = int.parse(
        File('deploy/camera-runtime/VERSION').readAsStringSync().trim(),
      );
      expect(v, AppConstants.cameraRuntimeVersion);
    },
  );
}
