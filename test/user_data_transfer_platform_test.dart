/// 用户数据导出/导入的**平台分支**契约。
///
/// 单测跑在桌面上，`Platform.isAndroid` 恒为 false；如果导出/导入直接读
/// `App.isAndroid`，Android 分支就永远测不到。所以平台判断收在
/// [UserDataTransferPlatformOverride] + 两个纯函数里，这里直接断言分派结果。
///
/// 同时锁住“Android 不保留分享入口”这个产品决定：Android 只允许
/// internalDirectory + systemSaveDialog 两个入口，shareSheet 只能出现在
/// 非 Android 的兜底分支。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

void main() {
  setUp(UserDataTransferPlatformOverride.reset);
  tearDown(UserDataTransferPlatformOverride.reset);

  group('resolveUserDataExportModes', () {
    test('Android：应用内目录 + 系统保存，两个入口且不含分享', () {
      final modes = resolveUserDataExportModes(isAndroid: true, isDesktop: false);
      expect(modes, <UserDataExportMode>[
        UserDataExportMode.internalDirectory,
        UserDataExportMode.systemSaveDialog,
      ]);
      expect(
        modes.contains(UserDataExportMode.shareSheet),
        isFalse,
        reason: '用户明确要求 Android 上不保留分享入口',
      );
    });

    test('桌面：系统保存对话框', () {
      expect(
        resolveUserDataExportModes(isAndroid: false, isDesktop: true),
        <UserDataExportMode>[UserDataExportMode.desktopSaveDialog],
      );
    });

    test('其它平台（移动端非 Android）：分享兜底', () {
      expect(
        resolveUserDataExportModes(isAndroid: false, isDesktop: false),
        <UserDataExportMode>[UserDataExportMode.shareSheet],
      );
    });

    test('注入点优先于真实平台：桌面上也能进 Android 分支', () {
      expect(App.isAndroid, isFalse, reason: '单测宿主是桌面');
      UserDataTransferPlatformOverride.android = true;
      UserDataTransferPlatformOverride.desktop = false;
      expect(
        resolveUserDataExportModes(),
        <UserDataExportMode>[
          UserDataExportMode.internalDirectory,
          UserDataExportMode.systemSaveDialog,
        ],
      );
    });

    test('reset 后回到真实平台判断', () {
      UserDataTransferPlatformOverride.android = true;
      UserDataTransferPlatformOverride.reset();
      expect(
        resolveUserDataExportModes(),
        isNot(contains(UserDataExportMode.internalDirectory)),
      );
    });
  });

  group('resolveUserDataImportMode', () {
    test('Android 走应用内文件浏览器（只列 .picadata）', () {
      expect(
        resolveUserDataImportMode(isAndroid: true),
        UserDataImportMode.internalFileBrowser,
      );
    });

    test('非 Android 保留系统文件选择器', () {
      expect(
        resolveUserDataImportMode(isAndroid: false),
        UserDataImportMode.systemFilePicker,
      );
    });

    test('注入点优先于真实平台', () {
      UserDataTransferPlatformOverride.android = true;
      expect(
        resolveUserDataImportMode(),
        UserDataImportMode.internalFileBrowser,
      );
      UserDataTransferPlatformOverride.android = false;
      expect(
        resolveUserDataImportMode(),
        UserDataImportMode.systemFilePicker,
      );
    });
  });
}