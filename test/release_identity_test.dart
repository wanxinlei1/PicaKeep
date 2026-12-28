import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/android_application_id.dart';

import 'support/release_identity.dart';

/// 发正式版前的对外身份「真实值」断言。
///
/// Android 包名以构建配置为准（[AndroidApplicationId] 运行时解析的也是它，Dart
/// 侧刻意不写死 applicationId）。测试夹具必须引用同一个真实值
/// [kAndroidPackageName]：过去夹具写的是现实中不存在的假包名，与生产不一致时
/// 测试仍然全绿。
void main() {
  test('测试夹具的 Android 包名与构建配置一致', () {
    final gradle = _repoFile('android/app/build.gradle.kts');
    final applicationId =
        _capture(gradle, RegExp(r'applicationId\s*=\s*"([^"]+)"'));
    final namespace = _capture(gradle, RegExp(r'namespace\s*=\s*"([^"]+)"'));

    // 生产侧真实值：发版安装包实际使用的 applicationId / namespace。
    expect(applicationId, 'shiki.picakeep');
    expect(namespace, 'shiki.picakeep');

    // 夹具引用的必须就是这个真实值，否则测试覆盖的是不存在的应用身份。
    expect(kAndroidPackageName, applicationId);

    final manifest = _repoFile('android/app/src/main/AndroidManifest.xml');
    expect(
      _capture(manifest, RegExp(r'<manifest[^>]*\spackage="([^"]+)"')),
      applicationId,
    );
  });

  test('Dart 侧通道前缀跟随真实包名', () {
    // 通道前缀刻意跟随包名（见 android_application_id.dart 文档），
    // 换包名时这里与 Android 构建配置必须一起改。
    expect(kStorageAccessChannelName, '$kAndroidPackageName/storage_access');
  });
}

String _repoFile(String relativePath) {
  final file = File(relativePath);
  expect(
    file.existsSync(),
    isTrue,
    reason: '找不到 $relativePath；该测试需从仓库根目录运行（flutter test 默认如此）',
  );
  return file.readAsStringSync();
}

String? _capture(String source, RegExp pattern) =>
    pattern.firstMatch(source)?.group(1);