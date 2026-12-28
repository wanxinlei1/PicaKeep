import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

const _root = '/storage/emulated/0';

AndroidStorageAccessStatus _status({
  required int sdkInt,
  required AndroidStorageAccessMode mode,
  required bool granted,
  required bool isLegacy,
  bool canRequest = false,
}) {
  return AndroidStorageAccessStatus(
    sdkInt: sdkInt,
    mode: mode,
    granted: granted,
    isLegacy: isLegacy,
    canRequest: canRequest,
    externalStorageRoot: _root,
  );
}

DirectoryBrowsePermissionGate _gate(
  AndroidStorageAccessStatus status, {
  DirectoryBrowserPurpose purpose = DirectoryBrowserPurpose.downloadDestination,
  bool hasShizukuAccess = false,
  bool hasRootAccess = false,
}) {
  return resolveDirectoryBrowsePermissionGate(
    status: status,
    purpose: purpose,
    hasShizukuAccess: hasShizukuAccess,
    hasRootAccess: hasRootAccess,
  );
}

void main() {
  group('AndroidStorageAccessStatus.available', () {
    test('unavailable 为 false，其余为 true', () {
      expect(AndroidStorageAccessStatus.unavailable.available, isFalse);
      expect(
        _status(
          sdkInt: 29,
          mode: AndroidStorageAccessMode.legacy,
          granted: false,
          isLegacy: true,
        ).available,
        isTrue,
      );
      expect(
        _status(
          sdkInt: 34,
          mode: AndroidStorageAccessMode.manageAllFiles,
          granted: true,
          isLegacy: false,
        ).available,
        isTrue,
      );
    });

    test('fromChannel 异常结果回退成 unavailable 且不可申请', () {
      final fromNull = AndroidStorageAccessStatus.fromChannel(null);
      expect(fromNull.mode, AndroidStorageAccessMode.unavailable);
      expect(fromNull.available, isFalse);
      expect(fromNull.canRequest, isFalse);
      expect(fromNull.granted, isFalse);
      expect(fromNull.isLegacy, isFalse);
      expect(fromNull.externalStorageRoot, _root);

      final fromWeird = AndroidStorageAccessStatus.fromChannel(<Object?, Object?>{
        'mode': 'unknown',
      });
      expect(fromWeird.mode, AndroidStorageAccessMode.unavailable);
      expect(fromWeird.canRequest, isFalse);
    });

    test('fromChannel 解析完整字段', () {
      final status = AndroidStorageAccessStatus.fromChannel(<Object?, Object?>{
        'sdkInt': 29,
        'mode': 'legacy',
        'granted': true,
        'isLegacy': true,
        'canRequest': true,
        'externalStorageRoot': '/storage/emulated/0',
      });
      expect(status.sdkInt, 29);
      expect(status.mode, AndroidStorageAccessMode.legacy);
      expect(status.granted, isTrue);
      expect(status.isLegacy, isTrue);
      expect(status.canRequest, isTrue);
      expect(status.externalStorageRoot, _root);
    });

    test('六字段缺任一或类型错误一律 unavailable', () {
      final base = <String, Object?>{
        'sdkInt': 29,
        'mode': 'legacy',
        'granted': false,
        'isLegacy': true,
        'canRequest': true,
        'externalStorageRoot': _root,
      };

      // 只有 mode：不能被拼成一个“合法 legacy 状态”，否则会被判成
      // blockedLegacyNotActive 而不是 blockedUnavailable。
      final onlyMode = AndroidStorageAccessStatus.fromChannel(
        <Object?, Object?>{'mode': 'legacy'},
      );
      expect(onlyMode.mode, AndroidStorageAccessMode.unavailable);
      expect(onlyMode.available, isFalse);

      for (final key in <String>[
        'sdkInt',
        'granted',
        'isLegacy',
        'canRequest',
        'externalStorageRoot',
      ]) {
        final map = Map<String, Object?>.from(base)..remove(key);
        expect(
          AndroidStorageAccessStatus.fromChannel(map).mode,
          AndroidStorageAccessMode.unavailable,
          reason: 'missing $key',
        );
      }

      expect(
        AndroidStorageAccessStatus.fromChannel(
          <String, Object?>{...base, 'sdkInt': '29'},
        ).mode,
        AndroidStorageAccessMode.unavailable,
      );
      expect(
        AndroidStorageAccessStatus.fromChannel(
          <String, Object?>{...base, 'granted': 'true'},
        ).mode,
        AndroidStorageAccessMode.unavailable,
      );
      expect(
        AndroidStorageAccessStatus.fromChannel(
          <String, Object?>{...base, 'externalStorageRoot': '  '},
        ).mode,
        AndroidStorageAccessMode.unavailable,
      );
    });
  });

  group('resolveDirectoryBrowsePermissionGate · legacy', () {
    test('未授权且可申请 → needsLegacyPermission', () {
      expect(
        _gate(
          _status(
            sdkInt: 29,
            mode: AndroidStorageAccessMode.legacy,
            granted: false,
            isLegacy: true,
            canRequest: true,
          ),
        ),
        DirectoryBrowsePermissionGate.needsLegacyPermission,
      );
    });

    test('已授权且 legacy 生效 → allowed', () {
      expect(
        _gate(
          _status(
            sdkInt: 29,
            mode: AndroidStorageAccessMode.legacy,
            granted: true,
            isLegacy: true,
          ),
        ),
        DirectoryBrowsePermissionGate.allowed,
      );
    });

    test('legacy 未生效时即使已授权也 blocked', () {
      expect(
        _gate(
          _status(
            sdkInt: 29,
            mode: AndroidStorageAccessMode.legacy,
            granted: true,
            isLegacy: false,
          ),
        ),
        DirectoryBrowsePermissionGate.blockedLegacyNotActive,
      );
      expect(
        _gate(
          _status(
            sdkInt: 29,
            mode: AndroidStorageAccessMode.legacy,
            granted: false,
            isLegacy: false,
            canRequest: true,
          ),
        ),
        DirectoryBrowsePermissionGate.blockedLegacyNotActive,
      );
    });
  });

  group('resolveDirectoryBrowsePermissionGate · manageAllFiles', () {
    test('未授权 → needsAllFilesPermission，已授权 → allowed', () {
      expect(
        _gate(
          _status(
            sdkInt: 34,
            mode: AndroidStorageAccessMode.manageAllFiles,
            granted: false,
            isLegacy: false,
          ),
        ),
        DirectoryBrowsePermissionGate.needsAllFilesPermission,
      );
      expect(
        _gate(
          _status(
            sdkInt: 34,
            mode: AndroidStorageAccessMode.manageAllFiles,
            granted: true,
            isLegacy: false,
          ),
        ),
        DirectoryBrowsePermissionGate.allowed,
      );
    });
  });

  group('resolveDirectoryBrowsePermissionGate · unavailable', () {
    test('下载目的地一律 blockedUnavailable', () {
      expect(
        _gate(AndroidStorageAccessStatus.unavailable),
        DirectoryBrowsePermissionGate.blockedUnavailable,
      );
    });

    test('只读来源 + Shizuku/Root 允许（特权通道先于 available 判断）', () {
      expect(
        _gate(
          AndroidStorageAccessStatus.unavailable,
          purpose: DirectoryBrowserPurpose.readOnlySource,
          hasShizukuAccess: true,
        ),
        DirectoryBrowsePermissionGate.allowed,
      );
      expect(
        _gate(
          AndroidStorageAccessStatus.unavailable,
          purpose: DirectoryBrowserPurpose.readOnlySource,
          hasRootAccess: true,
        ),
        DirectoryBrowsePermissionGate.allowed,
      );
    });

    test('只读来源无特权通道 → blockedUnavailable', () {
      expect(
        _gate(
          AndroidStorageAccessStatus.unavailable,
          purpose: DirectoryBrowserPurpose.readOnlySource,
        ),
        DirectoryBrowsePermissionGate.blockedUnavailable,
      );
    });
  });

  test('下载目的地不能由 Root/Shizuku 放行', () {
    expect(
      _gate(
        _status(
          sdkInt: 29,
          mode: AndroidStorageAccessMode.legacy,
          granted: false,
          isLegacy: false,
          canRequest: true,
        ),
        hasShizukuAccess: true,
        hasRootAccess: true,
      ),
      DirectoryBrowsePermissionGate.blockedLegacyNotActive,
    );
    expect(
      _gate(
        _status(
          sdkInt: 34,
          mode: AndroidStorageAccessMode.manageAllFiles,
          granted: false,
          isLegacy: false,
        ),
        hasShizukuAccess: true,
        hasRootAccess: true,
      ),
      DirectoryBrowsePermissionGate.needsAllFilesPermission,
    );
  });
}
