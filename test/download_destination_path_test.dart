import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

const _root = '/storage/emulated/0';

void main() {
  group('下载目的地路径保存语义', () {
    test('空串保持空串（应用内默认目录）', () {
      expect(normalizeDownloadDestinationPath('', isAndroid: true), '');
    });

    test('挂载父目录归一为共享存储根', () {
      expect(
        normalizeDownloadDestinationPath('/storage/emulated', isAndroid: true),
        _root,
      );
    });

    test('合法共享存储子目录原样保存', () {
      expect(
        normalizeDownloadDestinationPath(
          '/storage/emulated/0/Download',
          isAndroid: true,
        ),
        '$_root/Download',
      );
    });

    test('非 Android 桌面路径不被 Android 规范化改写', () {
      expect(
        normalizeDownloadDestinationPath('D:/Downloads', isAndroid: false),
        'D:/Downloads',
      );
      expect(
        normalizeDownloadDestinationPath(
          r'C:\Users\tester\Downloads',
          isAndroid: false,
        ),
        r'C:\Users\tester\Downloads',
      );
    });
  });

  group('resolveDirectoryBrowsePermissionGate · 下载目的地', () {
    AndroidStorageAccessStatus legacy({
      required bool granted,
      required bool isLegacy,
      bool canRequest = true,
    }) {
      return AndroidStorageAccessStatus(
        sdkInt: 29,
        mode: AndroidStorageAccessMode.legacy,
        granted: granted,
        isLegacy: isLegacy,
        canRequest: canRequest,
        externalStorageRoot: _root,
      );
    }

    test('legacy 未生效即使已授权也 blocked', () {
      expect(
        resolveDirectoryBrowsePermissionGate(
          status: legacy(granted: true, isLegacy: false),
          purpose: DirectoryBrowserPurpose.downloadDestination,
          hasShizukuAccess: true,
          hasRootAccess: true,
        ),
        DirectoryBrowsePermissionGate.blockedLegacyNotActive,
      );
    });

    test('legacy 生效且已授权 → allowed', () {
      expect(
        resolveDirectoryBrowsePermissionGate(
          status: legacy(granted: true, isLegacy: true),
          purpose: DirectoryBrowserPurpose.downloadDestination,
          hasShizukuAccess: false,
          hasRootAccess: false,
        ),
        DirectoryBrowsePermissionGate.allowed,
      );
    });

    test('legacy 生效未授权 → needsLegacyPermission', () {
      expect(
        resolveDirectoryBrowsePermissionGate(
          status: legacy(granted: false, isLegacy: true),
          purpose: DirectoryBrowserPurpose.downloadDestination,
          hasShizukuAccess: false,
          hasRootAccess: false,
        ),
        DirectoryBrowsePermissionGate.needsLegacyPermission,
      );
    });
  });

  group('probeWritableDirectory', () {
    test('可写临时目录通过且探针文件被清理', () async {
      final dir = await Directory.systemTemp.createTemp('picakeep-probe-ok-');
      try {
        expect(await probeWritableDirectory(dir.path), isTrue);
        final leftovers = dir
            .listSync()
            .where((entity) => entity.path.contains('.picakeep_write_probe'))
            .toList(growable: false);
        expect(leftovers, isEmpty);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('普通文件路径当目录传入时不可写', () async {
      final dir = await Directory.systemTemp.createTemp('picakeep-probe-file-');
      try {
        final file =
            File('${dir.path}${Platform.pathSeparator}not_a_directory.txt');
        await file.writeAsString('x');
        expect(await probeWritableDirectory(file.path), isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('空路径不可写', () async {
      expect(await probeWritableDirectory('   '), isFalse);
    });
  });
}
