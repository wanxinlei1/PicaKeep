/// 下载根解析的单一来源与跨平台兜底（计划 35 / P0+P1）。
///
/// 本文件先锁行为（Windows 上 `settings[22]` 为 Android POSIX 路径时
/// `DownloadManager` 必须落默认下载根，不得在 `D:\storage\...` 建目录/建库），
/// 再补纯函数用例。真实文件 IO 通过 `IOOverrides` 拦截 POSIX 路径的建目录，
/// 避免测试自己在本机盘根造出 `storage` 目录。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final Directory root;

  Future<String> _dir(String name) async => p.join(root.path, name);

  @override
  Future<String?> getApplicationCachePath() => _dir('cache');

  @override
  Future<String?> getApplicationSupportPath() => _dir('support');
}

/// 拦截以 `/storage` 开头的目录创建，记录旧代码是否真的尝试过。
final class _BlockPosixRootIo extends IOOverrides {
  bool attempted = false;

  @override
  Directory createDirectory(String path) {
    final normalized = path.replaceAll('\\', '/');
    if (normalized.startsWith('/storage/')) {
      attempted = true;
      return _BlockedDirectory();
    }
    return super.createDirectory(path);
  }
}

class _BlockedDirectory implements Directory {
  @override
  String get path => '/blocked';

  @override
  Future<bool> exists() async => false;

  @override
  Future<Directory> create({bool recursive = false}) async {
    throw StateError('blocked_posix_directory_create');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
  }

  late Directory workspace;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk_download_root_');
    PathProviderPlatform.instance = _Paths(workspace);
    await App.init(
      dataPathOverride: p.join(workspace.path, 'app'),
      cachePathOverride: p.join(workspace.path, 'cache'),
    );
  });

  tearDownAll(() async {
    // Windows 上 sqlite 句柄释放可能滞后，删不掉临时目录不影响测试结论。
    try {
      if (workspace.existsSync()) {
        await workspace.delete(recursive: true);
      }
    } catch (_) {}
  });

  test('Windows：settings[22] 为 Android POSIX 路径时落默认下载根，不建 storage 目录',
      () async {
    if (!Platform.isWindows) {
      // 本行为只在 Windows 存在（Linux/macOS 的 `/storage/...` 是合法路径）。
      return;
    }
    final saved = appdata.settings[22];
    final manager = DownloadManager();
    final guard = _BlockPosixRootIo();
    Object? failure;
    try {
      appdata.settings[22] = '/storage/emulated/0/1/pica/maga';
      await IOOverrides.runZoned(() async {
        try {
          await manager.init();
        } catch (error) {
          failure = error;
        }
      }, createDirectory: guard.createDirectory);

      // 旧实现会尝试在 Windows 盘根下建 `storage` 目录（red 证据）；
      // 新实现不得触碰 POSIX 路径，path 解析为 `<AppSupport>/download`。
      expect(guard.attempted, isFalse,
          reason: 'Windows 上不得尝试创建 Android POSIX 下载目录');
      expect(failure, isNull, reason: 'init 不应因 POSIX 配置失败：$failure');
      expect(manager.path, p.join(workspace.path, 'support', 'download'));
    } finally {
      manager.dispose();
      appdata.settings[22] = saved;
    }
  });

  group('defaultDownloadRoot · 默认根单一来源', () {
    test('返回 <AppSupport>/download（用 p.join 断言跨平台分隔符）', () async {
      expect(
        await defaultDownloadRoot(),
        p.join(workspace.path, 'support', 'download'),
      );
    });
  });

  group('isWindowsPosixDownloadPath · Windows POSIX 守卫', () {
    test('Windows 上 /storage、/data 开头为 POSIX 风格', () {
      expect(
        isWindowsPosixDownloadPath('/storage/emulated/0/1/pica/maga',
            isWindows: true),
        isTrue,
      );
      expect(
        isWindowsPosixDownloadPath('/data/user/0/picakeep', isWindows: true),
        isTrue,
      );
      expect(
        isWindowsPosixDownloadPath('  /storage/emulated/0  ', isWindows: true),
        isTrue,
        reason: '首尾空白不应影响判定',
      );
    });

    test('Windows 盘符、UNC、空串不误判', () {
      for (final path in <String>[
        'D:/Downloads',
        r'C:\Users\x\Downloads',
        r'\\server\share\download',
        '',
        '   ',
      ]) {
        expect(isWindowsPosixDownloadPath(path, isWindows: true), isFalse,
            reason: path);
      }
    });

    test('非 Windows 平台不启用该守卫', () {
      expect(
        isWindowsPosixDownloadPath('/Users/me/Downloads', isWindows: false),
        isFalse,
      );
      expect(
        isWindowsPosixDownloadPath('/storage/emulated/0', isWindows: false),
        isFalse,
      );
    });
  });

  group('effectiveConfiguredDownloadRoot · 生效配置根', () {
    test('Windows POSIX → 空串（运行期兜底默认根）', () {
      expect(
        effectiveConfiguredDownloadRoot('/storage/emulated/0/1/pica/maga',
            isWindows: true),
        '',
      );
    });

    test('正常盘符原样保留（trim 后）', () {
      expect(effectiveConfiguredDownloadRoot('D:/Downloads', isWindows: true),
          'D:/Downloads');
      expect(effectiveConfiguredDownloadRoot('  D:/Downloads  ', isWindows: true),
          'D:/Downloads');
    });

    test('空串/空白 → 空串；非 Windows 的 POSIX 路径原样保留', () {
      expect(effectiveConfiguredDownloadRoot('', isWindows: true), '');
      expect(effectiveConfiguredDownloadRoot('   ', isWindows: true), '');
      expect(
        effectiveConfiguredDownloadRoot('/Users/me/Downloads', isWindows: false),
        '/Users/me/Downloads',
      );
    });
  });

  group('resolvedDownloadRoot · 实际生效根', () {
    test('Windows POSIX → 默认根', () async {
      expect(
        await resolvedDownloadRoot(
          configured: '/storage/emulated/0/1/pica/maga',
          isWindows: true,
        ),
        p.join(workspace.path, 'support', 'download'),
      );
    });

    test('正常盘符 → 原值，不碰默认根', () async {
      expect(
        await resolvedDownloadRoot(configured: 'D:/Downloads', isWindows: true),
        'D:/Downloads',
      );
    });

    test('空值/空白 → 默认根', () async {
      final expected = p.join(workspace.path, 'support', 'download');
      expect(await resolvedDownloadRoot(configured: '', isWindows: true),
          expected);
      expect(await resolvedDownloadRoot(configured: '   ', isWindows: true),
          expected);
    });
  });

  group('resolveDownloadDirTileView · 设置页三分支', () {
    const def = r'C:\AppData\download';

    test('Android 空值：保持「未设置 (应用内)」语义', () {
      final view = resolveDownloadDirTileView(
        configuredPath: '',
        defaultRoot: def,
        isDesktop: false,
        isWindows: false,
      );
      expect(view.display, '未设置 (应用内)');
      expect(view.subtitle, '将使用应用私有目录 (文件管理器不可见)');
      expect(view.warning, isFalse);
    });

    test('Android 非空：显示原路径，无副标题', () {
      final view = resolveDownloadDirTileView(
        configuredPath: '/storage/emulated/0/Download',
        defaultRoot: def,
        isDesktop: false,
        isWindows: false,
      );
      expect(view.display, '/storage/emulated/0/Download');
      expect(view.subtitle, '');
      expect(view.warning, isFalse);
    });

    test('桌面空值：显示「默认位置」与实际默认路径', () {
      final view = resolveDownloadDirTileView(
        configuredPath: '',
        defaultRoot: def,
        isDesktop: true,
        isWindows: true,
      );
      expect(view.display, '默认位置');
      expect(view.subtitle, 'App 数据目录：$def');
      expect(view.warning, isFalse);
    });

    test('Windows POSIX：warning 且说明实际使用默认位置', () {
      final view = resolveDownloadDirTileView(
        configuredPath: '/storage/emulated/0/1/pica/maga',
        defaultRoot: def,
        isDesktop: true,
        isWindows: true,
      );
      expect(view.display, '/storage/emulated/0/1/pica/maga');
      expect(view.warning, isTrue);
      expect(view.subtitle, contains('Android 路径在 Windows 不可用'));
      expect(view.subtitle, contains(def));
    });

    test('macOS/Linux 的 POSIX 路径不误判 warning', () {
      final view = resolveDownloadDirTileView(
        configuredPath: '/Users/me/Downloads',
        defaultRoot: '/Users/me/Library/download',
        isDesktop: true,
        isWindows: false,
      );
      expect(view.display, '/Users/me/Downloads');
      expect(view.warning, isFalse);
      expect(view.subtitle, '');
    });
  });
}
