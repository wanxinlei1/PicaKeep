/// 计划 35 §13「启动路径校验（对齐原项目 checkDownloadPath）」的单元与写回集成测试。
///
/// 纯函数用参数注入平台/迁移状态，不依赖真实环境；写回集成用
/// `checkDownloadPathOnStartup` 的 debug 注入参数模拟 Linux 桌面，验证
/// `settings[22]` 被置空并真正落盘（`updateSettings` 生效）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_path_check.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final Directory root;

  Future<String> _dir(String name) async => p.join(root.path, name);

  @override
  Future<String?> getApplicationCachePath() => _dir('cache');

  @override
  Future<String?> getApplicationSupportPath() => _dir('support');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('shouldResetDownloadPathOnStartup', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('picakeep_path_check_');
    });

    tearDown(() async {
      try {
        await temp.delete(recursive: true);
      } catch (_) {}
    });

    bool decide({
      required String configuredPath,
      bool isDesktop = true,
      bool isWindows = false,
      bool migrationRunning = false,
      bool migrationPending = false,
    }) =>
        shouldResetDownloadPathOnStartup(
          configuredPath: configuredPath,
          isDesktop: isDesktop,
          isWindows: isWindows,
          migrationRunning: migrationRunning,
          migrationPending: migrationPending,
        );

    test('桌面非 Windows 且配置路径不存在 → true', () {
      expect(
        decide(configuredPath: p.join(temp.path, 'missing-download-root')),
        isTrue,
      );
    });

    test('桌面非 Windows 且配置路径存在（临时目录）→ false', () {
      expect(decide(configuredPath: temp.path), isFalse);
    });

    test('配置为空（含纯空白）→ false', () {
      expect(decide(configuredPath: ''), isFalse);
      expect(decide(configuredPath: '   '), isFalse);
    });

    test('Windows → false（由 §4 P1 提示 + 手动还原负责）', () {
      expect(
        decide(
          configuredPath: p.join(temp.path, 'missing-download-root'),
          isWindows: true,
        ),
        isFalse,
      );
    });

    test('非桌面（Android/iOS）→ false', () {
      expect(
        decide(
          configuredPath: p.join(temp.path, 'missing-download-root'),
          isDesktop: false,
        ),
        isFalse,
      );
    });

    test('迁移进行中或存在待续任务 → false', () {
      final missing = p.join(temp.path, 'missing-download-root');
      expect(decide(configuredPath: missing, migrationRunning: true), isFalse);
      expect(decide(configuredPath: missing, migrationPending: true), isFalse);
    });
  });

  group('checkDownloadPathOnStartup 写回', () {
    late Directory workspace;
    late PathProviderPlatform savedPaths;
    late List<String> savedSettings;

    setUpAll(() async {
      savedPaths = PathProviderPlatform.instance;
      savedSettings = List.of(appdata.settings);
      workspace =
          await Directory.systemTemp.createTemp('picakeep_path_check_app_');
      PathProviderPlatform.instance = _Paths(workspace);
      SharedPreferences.setMockInitialValues({});
      await App.init(
        dataPathOverride: p.join(workspace.path, 'data'),
        cachePathOverride: p.join(workspace.path, 'cache'),
      );
    });

    tearDownAll(() async {
      appdata.settings
        ..clear()
        ..addAll(savedSettings);
      PathProviderPlatform.instance = savedPaths;
      try {
        await workspace.delete(recursive: true);
      } catch (_) {}
    });

    setUp(() {
      appdata.settings[22] = '';
      // 模拟已完成冷读：live 的版本章与接下来写出的盘面一致。
      appdata.settings[kSettingsLayoutVersionSlot] =
          kCurrentSettingsLayoutVersion;
    });

    List<dynamic> readDisk() =>
        jsonDecode(File('${App.dataPath}/settings').readAsStringSync())
            as List<dynamic>;

    test('Linux 桌面 + 配置路径不存在：settings[22] 置空并落盘，warning 带原值', () async {
      final missing = p.join(workspace.path, 'missing-download-root');
      appdata.settings[22] = missing;

      await checkDownloadPathOnStartup(
        debugIsDesktop: true,
        debugIsWindows: false,
        debugMigrationRunning: false,
      );

      expect(appdata.settings[22], '');
      expect(readDisk()[22], '');
      expect(
        LogManager.logs.any((log) =>
            log.level == LogLevel.warning &&
            log.content.contains('Download path not found; reset to default') &&
            log.content.contains(missing)),
        isTrue,
        reason: '启动校验命中时必须留下含原值的 warning 日志',
      );
    });

    test('Windows 模拟：不静默清空 settings[22]', () async {
      final missing = p.join(workspace.path, 'missing-download-root-win');
      appdata.settings[22] = missing;

      await checkDownloadPathOnStartup(
        debugIsDesktop: true,
        debugIsWindows: true,
        debugMigrationRunning: false,
      );

      expect(appdata.settings[22], missing);
    });

    test('配置路径存在时不清空（真实入口读取环境）', () async {
      appdata.settings[22] = workspace.path;

      await checkDownloadPathOnStartup();

      expect(appdata.settings[22], workspace.path);
    });
  });
}
