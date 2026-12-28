/// 049 复查 should：`LogFileService.readRange` 的自动化安全/边界测试。
///
/// 说明：父目录校验是白名单之后的第二道防御；公开 API 只能传白名单文件名
/// （不含分隔符/`..`/盘符），所以正常路径无法命中父目录分支。这里覆盖
/// 白名单拒绝、绝对路径、范围 clamp 与 4 MiB 单次读取上限。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log_file_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late LogFileService service;
  const name = 'picakeep-log-20260101_000000.txt';
  const content = '0123456789';

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pk_log_read_range_');
    App.dataPath = root.path;
    service = LogFileService.instance;
    await service.init();
    final logs = Directory('${root.path}${Platform.pathSeparator}logs');
    await File('${logs.path}${Platform.pathSeparator}$name')
        .writeAsString(content, flush: true);
  });

  tearDownAll(() async {
    await service.dispose();
    await root.delete(recursive: true);
  });

  test('合法 id 按字节范围读取', () async {
    final bytes = await service.readRange(name, 2, 5);
    expect(String.fromCharCodes(bytes), '234');
  });

  test('start/end 越界时 clamp，不抛异常', () async {
    final tail = await service.readRange(name, 8, 100);
    expect(String.fromCharCodes(tail), '89');

    final empty = await service.readRange(name, 100, 200);
    expect(empty, isEmpty);
  });

  test('白名单拒绝 ../、盘符绝对路径与非日志文件名', () async {
    for (final bad in [
      '../settings',
      r'..\settings',
      r'C:\Windows\win.ini',
      '/data/user/0/shiki.picakeep/files/settings',
      'picakeep-log-20260101_000000.txt.bak',
      'other-log-20260101_000000.txt',
    ]) {
      await expectLater(
        service.readRange(bad, 0, 1),
        throwsArgumentError,
        reason: 'fileId "$bad" 必须被拒绝',
      );
    }
  });

  test('单次读取超过 4 MiB 被拒绝', () async {
    await expectLater(
      service.readRange(name, 0, 4 * 1024 * 1024 + 1),
      throwsArgumentError,
    );
  });

  test('白名单正则本身拒绝分隔符/穿越', () {
    expect(isAllowedAppLogFileName(name), isTrue);
    expect(isAllowedAppLogFileName('../$name'), isFalse);
    expect(isAllowedAppLogFileName(r'..\' + name), isFalse);
    expect(isAllowedAppLogFileName('C:/logs/$name'), isFalse);
  });
}
