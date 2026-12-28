import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _root = '/storage/emulated/0';
const _appPrivate = '/data/user/0/shiki.picakeep';

/// 目录浏览器响应式布局测试用的注入内容。
Future<List<DirectoryBrowserTestEntry>> _fakeListEntries(String path) async {
  return <DirectoryBrowserTestEntry>[
    (name: 'PicaKeep', path: '$path/PicaKeep', isDirectory: true),
    (name: 'comics', path: '$path/comics', isDirectory: true),
    (name: 'readme.txt', path: '$path/readme.txt', isDirectory: false),
  ];
}

Widget _buildBrowser() {
  return MaterialApp(
    home: buildInternalDirectoryBrowserPageForTest(
      title: '选择下载目录',
      initialPath: '$_root/Download',
      sharedStorageRoot: _root,
      // Android 10：显示 legacy 提示条，头部高度与真机一致。
      androidSdkInt: 29,
      listEntries: _fakeListEntries,
    ),
  );
}

/// 固定逻辑视口大小（dpr=1，避免 physical/logical 混淆）。
void _setSurface(
  WidgetTester tester,
  Size size, {
  FakeViewPadding padding = FakeViewPadding.zero,
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.padding = padding;
  addTearDown(tester.view.reset);
}

final Finder _headerFinder =
    find.byKey(const ValueKey<String>('internal-directory-browser-header'));

/// ActionChip 的墨迹命中区比 Text 大，点按钮时直接点 chip。
Finder _actionChip(String label) =>
    find.ancestor(of: find.text(label), matching: find.byType(ActionChip));

ScrollPosition _headerScrollPosition(WidgetTester tester) {
  final scrollable = find.descendant(
    of: _headerFinder,
    matching: find.byWidgetPredicate(
      (widget) =>
          widget is Scrollable && widget.axisDirection == AxisDirection.down,
    ),
  );
  expect(scrollable, findsOneWidget);
  return tester.state<ScrollableState>(scrollable).position;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('sanitizeDirectoryBrowserPath', () {
    test('空串与纯空白保持空串', () {
      expect(sanitizeDirectoryBrowserPath(''), '');
      expect(sanitizeDirectoryBrowserPath('   '), '');
      expect(sanitizeDirectoryBrowserPath('\t\n'), '');
    });

    test('挂载父目录不会被映射成共享存储根', () {
      expect(
        sanitizeDirectoryBrowserPath('/storage/emulated'),
        '/storage/emulated',
      );
      expect(sanitizeDirectoryBrowserPath('/storage'), '/storage');
      expect(sanitizeDirectoryBrowserPath('/'), '/');
    });

    test('补前导斜杠、去尾斜杠、反斜杠转正斜杠', () {
      expect(sanitizeDirectoryBrowserPath('storage/emulated/0/'),
          '/storage/emulated/0');
      expect(sanitizeDirectoryBrowserPath('\\storage\\emulated\\0'),
          '/storage/emulated/0');
    });

    test('折叠 . 与 ..', () {
      expect(
        sanitizeDirectoryBrowserPath('/storage/emulated/0/./Download/../PicaKeep'),
        '/storage/emulated/0/PicaKeep',
      );
      expect(sanitizeDirectoryBrowserPath('/storage/emulated/0/..'),
          '/storage/emulated');
    });
  });

  group('clampDirectoryBrowserPathForMode 普通模式', () {
    test('/storage/emulated 钳到共享存储根', () {
      expect(
        clampDirectoryBrowserPathForMode(
          '/storage/emulated',
          allowAboveSharedRoot: false,
        ),
        _root,
      );
    });

    test('挂载父目录与系统目录一律钳到根', () {
      for (final path in <String>[
        '/',
        '/storage',
        '/sdcard',
        '/mnt/sdcard',
        '/mnt/user/0/primary',
        '/data/user/0',
        '/system',
      ]) {
        expect(
          clampDirectoryBrowserPathForMode(
            path,
            allowAboveSharedRoot: false,
          ),
          _root,
          reason: 'path=$path',
        );
      }
    });

    test('共享存储根与常见子目录不被改写', () {
      for (final path in <String>[
        '/storage/emulated/0',
        '/storage/emulated/0/Download',
        '/storage/1234-ABCD',
      ]) {
        expect(
          clampDirectoryBrowserPathForMode(
            path,
            allowAboveSharedRoot: false,
          ),
          path,
          reason: 'path=$path',
        );
      }
    });

    test('二级卷子路径保留，不被主卷根覆盖', () {
      expect(
        clampDirectoryBrowserPathForMode(
          '/storage/1234-ABCD/comics',
          allowAboveSharedRoot: false,
        ),
        '/storage/1234-ABCD/comics',
      );
    });

    test('本应用私有目录例外，其余 /data 钳到根', () {
      expect(
        clampDirectoryBrowserPathForMode(
          '$_appPrivate/files',
          allowAboveSharedRoot: false,
          appPrivateRoot: _appPrivate,
        ),
        '$_appPrivate/files',
      );
      expect(
        clampDirectoryBrowserPathForMode(
          '/data/user/0/other.app',
          allowAboveSharedRoot: false,
          appPrivateRoot: _appPrivate,
        ),
        _root,
      );
    });

    test('Android/data 普通模式钳到根', () {
      expect(
        clampDirectoryBrowserPathForMode(
          '/storage/emulated/0/Android/data',
          allowAboveSharedRoot: false,
        ),
        _root,
      );
      expect(
        clampDirectoryBrowserPathForMode(
          '/storage/emulated/0/Android/data/com.foo',
          allowAboveSharedRoot: false,
        ),
        _root,
      );
    });

    test('先折叠 .. 再映射', () {
      expect(
        clampDirectoryBrowserPathForMode(
          '/storage/emulated/0/..',
          allowAboveSharedRoot: false,
        ),
        _root,
      );
      expect(
        clampDirectoryBrowserPathForMode(
          '/storage/1234-ABCD/..',
          allowAboveSharedRoot: false,
        ),
        _root,
      );
      expect(
        clampDirectoryBrowserPathForMode(
          '/storage/emulated/0/Download/../PicaKeep',
          allowAboveSharedRoot: false,
        ),
        '/storage/emulated/0/PicaKeep',
      );
    });
  });

  group('clampDirectoryBrowserPathForMode 特权模式', () {
    test('Root/Shizuku 只折叠，不映射', () {
      expect(
        clampDirectoryBrowserPathForMode(
          '/storage/emulated',
          allowAboveSharedRoot: true,
        ),
        '/storage/emulated',
      );
      expect(
        clampDirectoryBrowserPathForMode('/storage', allowAboveSharedRoot: true),
        '/storage',
      );
      expect(
        clampDirectoryBrowserPathForMode('/', allowAboveSharedRoot: true),
        '/',
      );
      expect(
        clampDirectoryBrowserPathForMode(
          '/data/user/0',
          allowAboveSharedRoot: true,
        ),
        '/data/user/0',
      );
      expect(
        clampDirectoryBrowserPathForMode('/system', allowAboveSharedRoot: true),
        '/system',
      );
      expect(
        clampDirectoryBrowserPathForMode(
          '/storage/emulated/0/..',
          allowAboveSharedRoot: true,
        ),
        '/storage/emulated',
      );
      expect(
        clampDirectoryBrowserPathForMode(
          '/storage/emulated/0/Android/data',
          allowAboveSharedRoot: true,
        ),
        '/storage/emulated/0/Android/data',
      );
    });
  });

  group('normalizeDownloadDestinationPath', () {
    test('空串保持空串', () {
      expect(normalizeDownloadDestinationPath('', isAndroid: true), '');
      expect(normalizeDownloadDestinationPath('   ', isAndroid: true), '');
    });

    test('挂载别名映射到共享存储根', () {
      expect(
        normalizeDownloadDestinationPath('/storage/emulated', isAndroid: true),
        _root,
      );
      expect(
        normalizeDownloadDestinationPath('/storage', isAndroid: true),
        _root,
      );
      expect(normalizeDownloadDestinationPath('/', isAndroid: true), _root);
      expect(
        normalizeDownloadDestinationPath('/sdcard/Download', isAndroid: true),
        '$_root/Download',
      );
      expect(
        normalizeDownloadDestinationPath(
          '/mnt/user/0/primary/Download',
          isAndroid: true,
        ),
        '$_root/Download',
      );
    });

    test('共享存储根与子目录保持不变', () {
      expect(
        normalizeDownloadDestinationPath(
          '/storage/emulated/0/Download',
          isAndroid: true,
        ),
        '$_root/Download',
      );
      expect(
        normalizeDownloadDestinationPath(
          '/storage/1234-ABCD',
          isAndroid: true,
        ),
        '/storage/1234-ABCD',
      );
    });

    test('先折叠 .. 再映射', () {
      expect(
        normalizeDownloadDestinationPath(
          '/storage/emulated/0/..',
          isAndroid: true,
        ),
        _root,
      );
      expect(
        normalizeDownloadDestinationPath(
          '/storage/1234-ABCD/..',
          isAndroid: true,
        ),
        _root,
      );
      expect(
        normalizeDownloadDestinationPath(
          '/storage/emulated/Download',
          isAndroid: true,
        ),
        '$_root/Download',
      );
      expect(
        normalizeDownloadDestinationPath(
          '/storage/emulated/0/Download/../PicaKeep',
          isAndroid: true,
        ),
        '$_root/PicaKeep',
      );
    });

    test('本应用私有目录保留', () {
      expect(
        normalizeDownloadDestinationPath(
          '$_appPrivate/download',
          isAndroid: true,
          appPrivateRoot: _appPrivate,
        ),
        '$_appPrivate/download',
      );
    });

    test('平台守卫：非 Android 只 trim，不映射不补斜杠', () {
      expect(normalizeDownloadDestinationPath('D:/Downloads', isAndroid: false),
          'D:/Downloads');
      expect(
        normalizeDownloadDestinationPath(
          r'C:\Users\x\Downloads',
          isAndroid: false,
        ),
        r'C:\Users\x\Downloads',
      );
      expect(
        normalizeDownloadDestinationPath('/sdcard/Download', isAndroid: false),
        '/sdcard/Download',
      );
      expect(
        normalizeDownloadDestinationPath('  D:/Downloads  ', isAndroid: false),
        'D:/Downloads',
      );
      // Windows 主机默认 App.isAndroid == false，同样不得改写。
      expect(
        normalizeDownloadDestinationPath(r'C:\Users\x\Downloads'),
        r'C:\Users\x\Downloads',
      );
      expect(normalizeDownloadDestinationPath('/sdcard/Download'),
          '/sdcard/Download');
    });
  });

  group('shouldHonorPreferredPrivilegedMode', () {
    test('普通共享卷不抢占 preferred 特权模式', () {
      expect(shouldHonorPreferredPrivilegedMode('/storage/emulated/0'), isFalse);
      expect(shouldHonorPreferredPrivilegedMode('/storage/1234-ABCD'), isFalse);
    });

    test('特权路径与挂载别名 honor preferred', () {
      for (final path in <String>[
        '/data/user/0',
        '/',
        '/storage',
        '/storage/emulated',
        '/storage/emulated/0/Android/data',
      ]) {
        expect(shouldHonorPreferredPrivilegedMode(path), isTrue,
            reason: 'path=$path');
      }
    });
  });

  group('shouldCheckSharedStorageOnResume', () {
    test('Root/Shizuku 模式不查共享存储', () {
      expect(
        shouldCheckSharedStorageOnResume(
          purpose: DirectoryBrowserPurpose.downloadDestination,
          currentPath: '/data/user/0',
          appPrivateRoot: null,
          allowAboveSharedRoot: true,
        ),
        isFalse,
      );
    });

    test('私有下载目的地 resume 不查共享存储（避免误报权限失效）', () {
      expect(
        shouldCheckSharedStorageOnResume(
          purpose: DirectoryBrowserPurpose.downloadDestination,
          currentPath: '$_appPrivate/files',
          appPrivateRoot: _appPrivate,
          allowAboveSharedRoot: false,
        ),
        isFalse,
      );
      expect(
        shouldCheckSharedStorageOnResume(
          purpose: DirectoryBrowserPurpose.downloadDestination,
          currentPath: _appPrivate,
          appPrivateRoot: _appPrivate,
          allowAboveSharedRoot: false,
        ),
        isFalse,
      );
    });

    test('私有路径之外、无私有根、只读来源仍要查', () {
      expect(
        shouldCheckSharedStorageOnResume(
          purpose: DirectoryBrowserPurpose.downloadDestination,
          currentPath: '/storage/emulated/0',
          appPrivateRoot: _appPrivate,
          allowAboveSharedRoot: false,
        ),
        isTrue,
      );
      expect(
        shouldCheckSharedStorageOnResume(
          purpose: DirectoryBrowserPurpose.downloadDestination,
          currentPath: '$_appPrivate/files',
          appPrivateRoot: null,
          allowAboveSharedRoot: false,
        ),
        isTrue,
      );
      expect(
        shouldCheckSharedStorageOnResume(
          purpose: DirectoryBrowserPurpose.readOnlySource,
          currentPath: '$_appPrivate/files',
          appPrivateRoot: _appPrivate,
          allowAboveSharedRoot: false,
        ),
        isTrue,
      );
    });
  });

  group('isSharedStorageVolumePath', () {
    test('主卷、子路径与二级卷为 true', () {
      expect(isSharedStorageVolumePath('/storage/emulated/0'), isTrue);
      expect(isSharedStorageVolumePath('/storage/emulated/0/Download'), isTrue);
      expect(isSharedStorageVolumePath('/storage/1234-ABCD'), isTrue);
    });

    test('挂载父目录与系统目录为 false', () {
      for (final path in <String>[
        '/',
        '/storage',
        '/storage/emulated',
        '/storage/self',
        '/sdcard',
        '/data/user/0',
        '/system',
      ]) {
        expect(isSharedStorageVolumePath(path), isFalse, reason: 'path=$path');
      }
    });
  });

  group('directoryBrowserParentFor', () {
    test('普通模式顶层不再往上', () {
      expect(
        directoryBrowserParentFor(_root, allowAboveSharedRoot: false),
        isNull,
      );
      expect(
        directoryBrowserParentFor('$_root/Download',
            allowAboveSharedRoot: false),
        _root,
      );
      expect(
        directoryBrowserParentFor('/storage/1234-ABCD',
            allowAboveSharedRoot: false),
        isNull,
      );
      expect(
        directoryBrowserParentFor('/storage/1234-ABCD/foo',
            allowAboveSharedRoot: false),
        '/storage/1234-ABCD',
      );
    });

    test('应用私有根不再往上，普通模式不允许退到 /data/user/0', () {
      expect(
        directoryBrowserParentFor(
          _appPrivate,
          allowAboveSharedRoot: false,
          appPrivateRoot: _appPrivate,
        ),
        isNull,
      );
    });

    test('特权模式可继续上到 /', () {
      expect(
        directoryBrowserParentFor('/storage', allowAboveSharedRoot: true),
        '/',
      );
      expect(
        directoryBrowserParentFor('/storage/emulated',
            allowAboveSharedRoot: true),
        '/storage',
      );
    });
  });

  group('目录浏览器响应式布局', () {
    testWidgets('800×400 A10 横屏（含系统栏）无 overflow，头部可滚动且列表可见', (tester) async {
      _setSurface(
        tester,
        const Size(800, 400),
        padding: const FakeViewPadding(top: 24, bottom: 48),
      );
      await tester.pumpWidget(_buildBrowser());
      // 等注入的目录列表完成首帧加载。
      await tester.pump();
      await tester.pump();

      expect(
        tester.takeException(),
        isNull,
        reason: 'A10 800×400 横屏打开目录浏览器不应出现 BOTTOM OVERFLOWED',
      );

      // 列表仍占剩余空间，至少能看到约两行目录项。
      final listRect = tester.getRect(find.byType(ListView));
      expect(listRect.height, greaterThanOrEqualTo(150));
      expect(find.text('PicaKeep').hitTestable(), findsOneWidget);
      expect(find.text('comics').hitTestable(), findsOneWidget);

      // 固定头部在高度不足时收缩成独立滚动区。
      final headerPosition = _headerScrollPosition(tester);
      expect(headerPosition.maxScrollExtent, greaterThan(0));

      // 滚到头部底部后，三个关键操作都落在可见的头部区域内。
      headerPosition.jumpTo(headerPosition.maxScrollExtent);
      await tester.pump();
      final headerRect = tester.getRect(_headerFinder);
      for (final label in <String>['预设路径', '新建', '选择文件夹']) {
        final rect = tester.getRect(find.text(label));
        expect(rect.top, greaterThanOrEqualTo(headerRect.top), reason: label);
        expect(rect.bottom, lessThanOrEqualTo(headerRect.bottom),
            reason: label);
      }
      expect(
        tester
            .widget<ActionChip>(find.ancestor(
              of: find.text('新建'),
              matching: find.byType(ActionChip),
            ))
            .onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<FilledButton>(find.ancestor(
              of: find.text('选择文件夹'),
              matching: find.byType(FilledButton),
            ))
            .onPressed,
        isNotNull,
      );

      // 展开预设路径后头部变高，仍只在其内部滚动，不产生 overflow。
      final collapsedExtent = _headerScrollPosition(tester).maxScrollExtent;
      await tester.tap(_actionChip('预设路径'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(
        _headerScrollPosition(tester).maxScrollExtent,
        greaterThan(collapsedExtent),
      );

      // “新建”按钮仍可点：能打开新建文件夹弹窗。
      final grownPosition = _headerScrollPosition(tester);
      grownPosition.jumpTo(grownPosition.maxScrollExtent);
      await tester.pump();
      await tester.tap(_actionChip('新建'));
      await tester.pumpAndSettle();
      expect(find.text('新建文件夹'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 目录列表自身仍可滚动。
      final listScrollable = find.descendant(
        of: find.byType(ListView),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Scrollable &&
              widget.axisDirection == AxisDirection.down,
        ),
      );
      final listPosition =
          tester.state<ScrollableState>(listScrollable).position;
      expect(listPosition.maxScrollExtent, greaterThan(0));
      // 桌面测试宿主会启用鼠标滚轮平滑策略，触摸拖拽不是稳定断言；
      // 这里直接驱动列表 position，证明列表仍有独立的滚动范围。
      listPosition.jumpTo(40);
      await tester.pump();
      expect(listPosition.pixels, 40);
    });

    testWidgets('1000×500 桌面短窗口无 overflow，列表与操作可达', (tester) async {
      _setSurface(tester, const Size(1000, 500));
      await tester.pumpWidget(_buildBrowser());
      await tester.pump();
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.byType(Scaffold)).height, 500);

      final listRect = tester.getRect(find.byType(ListView));
      expect(listRect.height, greaterThanOrEqualTo(150));
      expect(find.text('PicaKeep').hitTestable(), findsOneWidget);

      // 短窗口下头部（必要时）收缩；把操作行滚出来后按钮应可点。
      final headerPosition = _headerScrollPosition(tester);
      headerPosition.jumpTo(headerPosition.maxScrollExtent);
      await tester.pump();
      expect(find.text('选择文件夹').hitTestable(), findsOneWidget);
      expect(find.text('预设路径').hitTestable(), findsOneWidget);
    });

    testWidgets('400×800 竖屏头部保持自然高度，不引入内部滚动', (tester) async {
      _setSurface(tester, const Size(400, 800));
      await tester.pumpWidget(_buildBrowser());
      await tester.pump();
      await tester.pump();

      expect(tester.takeException(), isNull);

      final headerRect = tester.getRect(_headerFinder);
      final listRect = tester.getRect(find.byType(ListView));
      // 竖屏头部不被压缩：头部底边紧贴列表顶边，且内容没有超出可滚动范围。
      expect(headerRect.bottom, closeTo(listRect.top, 0.01));
      expect(headerRect.height, greaterThan(250));
      expect(_headerScrollPosition(tester).maxScrollExtent, 0);
      expect(listRect.height, greaterThan(300));

      // 常规高度下操作行默认就在首屏。
      expect(find.text('预设路径').hitTestable(), findsOneWidget);
      expect(find.text('选择文件夹').hitTestable(), findsOneWidget);
      expect(find.text('PicaKeep').hitTestable(), findsOneWidget);
    });
  });
}
