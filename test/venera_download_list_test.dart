/// `venera_download_list.dart` 的契约测试。
///
/// 规则来源：`docs/计划/round-01/89-计划-venera导入改造与匹配队列.md` §3.1
/// 与任务书 §4.2 / §4.4。
///
/// **为什么不走真实 zip**：本文件测的是「按名字认领」这一层纯逻辑——比较规则、
/// 复合标识、判定表。`VeneraPackage` 的构造函数是公开的，直接造内存对象比
/// 拼 zip + 落临时目录快两个数量级，失败时也只会指向一处问题（解码层已有
/// `user_data_transfer_venera_test.dart` 覆盖）。真实包链路由
/// `venera_import_service_test.dart` 覆盖。
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:picakeep/foundation/user_data_transfer_venera.dart';
import 'package:picakeep/foundation/venera_download_list.dart';
import 'package:picakeep/foundation/venera_manual_download_list.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart'
    show veneraCoverageOriginFolder, veneraDirectoryName;
import 'package:picakeep/foundation/venera_import_service.dart';
import 'package:picakeep/foundation/venera_match_store.dart'
    show normalizeVeneraMatchRoot;
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

/// 造一个最小可用的 venera 包：只需要 [folders]，其余字段给空值。
///
/// [VeneraPackage.sourceKeys] 留空：认领本身不做类型映射，映射归匹配阶段。
VeneraPackage _packageWithFolders(List<VeneraFolder> folders) {
  return VeneraPackage(
    folders: folders,
    histories: const <VeneraHistoryRow>[],
    imageFavorites: const <VeneraImageFavoriteRow>[],
    cookieBytes: null,
    sourceData: const <String, Uint8List>{},
    sourceKeys: const <String>[],
    warnings: const <String>[],
  );
}

/// 造一个只关心名字的收藏夹。
VeneraFolder _folder(String name, {List<VeneraFavoriteItem>? items}) {
  return VeneraFolder(
    name: name,
    order: 0,
    items: items ?? const <VeneraFavoriteItem>[],
  );
}

/// 造一条收藏条目。
VeneraFavoriteItem _item({
  required String id,
  int type = 2,
  String name = '',
}) {
  return VeneraFavoriteItem(
    id: id,
    name: name,
    author: '',
    coverPath: '',
    type: type,
    tags: const <String>[],
  );
}

// ── 服务层接线用的真实包 ────────────────────────────────────────────────────

/// 测试期间创建的临时目录，`tearDownAll` 里统一兜底清理。
final List<Directory> _tempDirectories = <Directory>[];

/// 用真实 SQLite 写一个临时库，返回读完的字节。
Uint8List _buildSqliteDb(void Function(Database db) fill) {
  final dir = Directory.systemTemp.createTempSync('pk_venera_dl_db_');
  _tempDirectories.add(dir);
  final path = p.join(dir.path, 'x.db');
  final db = sqlite3.open(path);
  try {
    fill(db);
  } finally {
    db.dispose();
  }
  return File(path).readAsBytesSync();
}

/// 造一个只含 `local_favorite.db` 的 venera 包（其余生态留空）。
///
/// 这样 `_importCookies` / `_importAccounts` / `_importHistories` /
/// `_importImageFavorites` 都会提前 return，不会碰 `App.dataPath` 与历史库；
/// 只有收藏夹生态会尝试写库（未初始化时被它自己的 try/catch 吞成 warning），
/// 认领结果不受影响——正好隔离出「认领接线」这一层。
Uint8List _buildFavoriteOnlyZip({
  required List<String> folderNames,
  Map<String, List<VeneraFavoriteItem>>? itemsByFolder,
}) {
  final favoriteDb = _buildSqliteDb((db) {
    db.execute(
      'CREATE TABLE folder_order (folder_name TEXT, order_value INTEGER)',
    );
    db.execute(
      'CREATE TABLE folder_sync (folder_name TEXT, source_key TEXT, '
      'source_folder TEXT)',
    );
    for (var i = 0; i < folderNames.length; i++) {
      final name = folderNames[i];
      db.execute(
        'INSERT INTO folder_order (folder_name, order_value) VALUES (?, ?)',
        <Object?>[name, i],
      );
      // 表名即夹名，只能用双引号标识符；测试数据里没有引号，直接拼安全。
      db.execute(
        'CREATE TABLE "$name" (id TEXT, name TEXT, author TEXT, '
        'cover_path TEXT, type INTEGER, tags TEXT, display_order INTEGER)',
      );
      final items = itemsByFolder?[name] ?? const <VeneraFavoriteItem>[];
      for (var j = 0; j < items.length; j++) {
        db.execute(
          'INSERT INTO "$name" (id, name, author, cover_path, type, tags, '
          'display_order) VALUES (?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            items[j].id,
            items[j].name,
            items[j].author,
            items[j].coverPath,
            items[j].type,
            '[]',
            j,
          ],
        );
      }
    }
  });

  final archive = Archive();
  archive.addFile(
    ArchiveFile('local_favorite.db', favoriteDb.length, favoriteDb),
  );
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// 把包写到临时文件，返回路径。
String _writePackage(Uint8List bytes, String fileName) {
  final dir = Directory.systemTemp.createTempSync('pk_venera_dl_pkg_');
  _tempDirectories.add(dir);
  final file = File(p.join(dir.path, fileName));
  file.writeAsBytesSync(bytes, flush: true);
  return file.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('findVeneraDownloadListFolder', () {
    test('精确名字匹配', () {
      expect(
        findVeneraDownloadListFolder(<String>['PicaKeep-已下载']),
        'PicaKeep-已下载',
      );
    });

    test('大小写不敏感：全小写也能认出', () {
      expect(
        findVeneraDownloadListFolder(<String>['picakeep-已下载']),
        'picakeep-已下载',
      );
    });

    test('大小写不敏感：全大写也能认出', () {
      expect(
        findVeneraDownloadListFolder(<String>['PICAKEEP-已下载']),
        'PICAKEEP-已下载',
      );
    });

    test('首尾空白不影响匹配，且返回包内原名', () {
      expect(
        findVeneraDownloadListFolder(<String>[' PicaKeep-已下载 ']),
        ' PicaKeep-已下载 ',
      );
    });

    test('完全不匹配返回 null', () {
      expect(findVeneraDownloadListFolder(<String>['我的收藏']), isNull);
    });

    test('空列表返回 null', () {
      expect(findVeneraDownloadListFolder(const <String>[]), isNull);
    });

    test('多个收藏夹里挑出目标', () {
      final names = <String>[
        '默认收藏夹',
        'PicaKeep-已下载',
        '想看的',
      ];
      expect(findVeneraDownloadListFolder(names), 'PicaKeep-已下载');
    });

    test('近似但不匹配：少横杠返回 null', () {
      expect(
        findVeneraDownloadListFolder(<String>['PicaKeep已下载']),
        isNull,
      );
    });

    test('近似但不匹配：多后缀返回 null', () {
      expect(
        findVeneraDownloadListFolder(<String>['PicaKeep-已下载2']),
        isNull,
      );
    });

    test('空名字不匹配', () {
      expect(findVeneraDownloadListFolder(<String>['', '   ']), isNull);
    });
  });

  group('VeneraPackage.folderNames', () {
    test('按 folders 顺序给出原名', () {
      final pkg = _packageWithFolders(<VeneraFolder>[
        _folder('B'),
        _folder('A'),
      ]);
      expect(pkg.folderNames.toList(), <String>['B', 'A']);
    });
  });

  group('readVeneraDownloadListEntries', () {
    test('只读目标夹，条目保留 venera 原 type 与夹名', () {
      final pkg = _packageWithFolders(<VeneraFolder>[
        _folder('别的夹', items: <VeneraFavoriteItem>[
          _item(id: 'other-1', type: 99),
        ]),
        _folder('PicaKeep-已下载', items: <VeneraFavoriteItem>[
          _item(id: 'a', type: 2),
          _item(id: 'b', type: 3),
        ]),
      ]);

      final claim = readVeneraDownloadListEntries(pkg, 'PicaKeep-已下载');
      expect(claim, isNotNull);
      expect(claim!.folderName, 'PicaKeep-已下载');
      expect(claim.entryCount, 2);
      expect(claim.entries.map((e) => e.id).toList(), <String>['a', 'b']);
      expect(claim.entries.map((e) => e.type).toList(), <int>[2, 3]);
      expect(
        claim.entries.every((e) => e.folderName == 'PicaKeep-已下载'),
        isTrue,
      );
    });

    test('夹不存在返回 null', () {
      final pkg = _packageWithFolders(<VeneraFolder>[
        _folder('我的收藏'),
      ]);
      expect(readVeneraDownloadListEntries(pkg, 'PicaKeep-已下载'), isNull);
    });

    test('夹存在但为空：返回空清单，不是 null', () {
      final pkg = _packageWithFolders(<VeneraFolder>[
        _folder('PicaKeep-已下载'),
      ]);
      final claim = readVeneraDownloadListEntries(pkg, 'PicaKeep-已下载');
      expect(claim, isNotNull);
      expect(claim!.entries, isEmpty);
      expect(claim.entryCount, 0);
    });

    test('按原文取：名称大小写不一致时取不到（归一归 find）', () {
      final pkg = _packageWithFolders(<VeneraFolder>[
        _folder('picakeep-已下载', items: <VeneraFavoriteItem>[
          _item(id: 'a'),
        ]),
      ]);
      expect(readVeneraDownloadListEntries(pkg, 'PicaKeep-已下载'), isNull);
      expect(
        readVeneraDownloadListEntries(pkg, 'picakeep-已下载')?.entryCount,
        1,
      );
    });
  });

  group('VeneraFavoriteEntryRef 身份', () {
    test('(id, type) 相同即相等，与夹名无关', () {
      const a = VeneraFavoriteEntryRef(id: 'x', type: 2, folderName: '甲');
      const b = VeneraFavoriteEntryRef(id: 'x', type: 2, folderName: '乙');
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('同 id 不同 type 视为不同条目（venera 主键是复合的）', () {
      const a = VeneraFavoriteEntryRef(id: 'x', type: 2, folderName: '甲');
      const b = VeneraFavoriteEntryRef(id: 'x', type: 3, folderName: '甲');
      expect(a, isNot(b));
    });

    test('放进 Set 能按复合键去重', () {
      final set = <VeneraFavoriteEntryRef>{
        const VeneraFavoriteEntryRef(id: 'x', type: 2, folderName: '甲'),
        const VeneraFavoriteEntryRef(id: 'x', type: 2, folderName: '乙'),
        const VeneraFavoriteEntryRef(id: 'x', type: 3, folderName: '甲'),
      };
      expect(set.length, 2);
    });
  });

  group('decideVeneraDownloadListClaim：四种 outcome 的判定', () {
    test('引导选跳过 + 只要数据 → skipped（静默）', () {
      final d = decideVeneraDownloadListClaim(
        <String>['PicaKeep-已下载'],
        guideSaidHasDownloadList: false,
        modeProcessesDownloads: false,
      );
      expect(d.outcome, VeneraDownloadListOutcome.skipped);
      expect(d.folderName, isNull);
    });

    test('引导选跳过 + 文件也要 → 仍然 skipped（完全不管模式）', () {
      final d = decideVeneraDownloadListClaim(
        <String>['PicaKeep-已下载'],
        guideSaidHasDownloadList: false,
        modeProcessesDownloads: true,
      );
      expect(d.outcome, VeneraDownloadListOutcome.skipped);
    });

    test('我有下载 + 只要数据 → notApplicable（不检查）', () {
      // 即使夹不存在，也不该报 missing：没有文件要处理。
      final d = decideVeneraDownloadListClaim(
        <String>['我的收藏'],
        guideSaidHasDownloadList: true,
        modeProcessesDownloads: false,
      );
      expect(d.outcome, VeneraDownloadListOutcome.notApplicable);
    });

    test('我有下载 + 文件也要 + 找到 → matched，带回原名', () {
      final d = decideVeneraDownloadListClaim(
        <String>[' PicaKeep-已下载 '],
        guideSaidHasDownloadList: true,
        modeProcessesDownloads: true,
      );
      expect(d.outcome, VeneraDownloadListOutcome.matched);
      expect(d.folderName, ' PicaKeep-已下载 ');
    });

    test('我有下载 + 文件也要 + 没找到 → missing', () {
      final d = decideVeneraDownloadListClaim(
        <String>['我的收藏', 'PicaKeep已下载'],
        guideSaidHasDownloadList: true,
        modeProcessesDownloads: true,
      );
      expect(d.outcome, VeneraDownloadListOutcome.missing);
      expect(d.folderName, isNull);
    });

    test('我有下载 + 文件也要 + 空包 → missing', () {
      final d = decideVeneraDownloadListClaim(
        const <String>[],
        guideSaidHasDownloadList: true,
        modeProcessesDownloads: true,
      );
      expect(d.outcome, VeneraDownloadListOutcome.missing);
    });
  });

  // ── 服务层接线 ───────────────────────────────────────────────────────────
  //
  // 上面都是纯函数；这一组验证 `VeneraImportService.import` 真的把引导参数
  // 接进了认领判定、并把状态与条目数带回结果。用真实 zip + 真实 SQLite 解码，
  // 不复用 `_packageWithFolders` 的内存对象，避免「纯函数对、接线没接」这种漏洞。
  group('VeneraImportService.import 认领接线', () {
    setUpAll(() {
      // 生产代码与测试辅助函数都直接用 `package:sqlite3`；Windows 测试机必须
      // 把原生库指到仓库自带的 DLL，否则 `sqlite3.open` 抛 DynamicLibrary not found。
      if (Platform.isWindows) {
        sqlite_open.open.overrideFor(
          sqlite_open.OperatingSystem.windows,
          () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
          ),
        );
      }
    });

    tearDownAll(() {
      for (final directory in _tempDirectories) {
        try {
          if (directory.existsSync()) directory.deleteSync(recursive: true);
        } on FileSystemException {
          // 交给系统临时目录清理。
        }
      }
      _tempDirectories.clear();
    });

    test('引导跳过 → skipped，且包里有目标夹也不认', () async {
      final path = _writePackage(
        _buildFavoriteOnlyZip(folderNames: <String>['PicaKeep-已下载']),
        'skip.venera',
      );
      final outcome = await VeneraImportService.import(
        path,
        guideSaidHasDownloadList: false,
        modeProcessesDownloads: true,
      );
      expect(outcome.ok, isTrue, reason: outcome.message);
      expect(outcome.downloadListOutcome, VeneraDownloadListOutcome.skipped);
      expect(outcome.downloadListEntryCount, 0);
      expect(outcome.downloadList, isNull);
      // 静默：不许出现任何「已下载清单」相关提示。
      expect(outcome.details.any((d) => d.contains('已下载清单')), isFalse);
      expect(outcome.warnings.any((w) => w.contains('已下载清单')), isFalse);
    });

    test('我有下载 + 只要数据 → notApplicable', () async {
      final path = _writePackage(
        _buildFavoriteOnlyZip(folderNames: <String>['我的收藏']),
        'data_only.venera',
      );
      final outcome = await VeneraImportService.import(
        path,
        guideSaidHasDownloadList: true,
        modeProcessesDownloads: false,
      );
      expect(outcome.ok, isTrue, reason: outcome.message);
      expect(
        outcome.downloadListOutcome,
        VeneraDownloadListOutcome.notApplicable,
      );
      expect(outcome.downloadList, isNull);
    });

    test('我有下载 + 文件也要 + 大小写不同 → matched 并带回条目', () async {
      final path = _writePackage(
        _buildFavoriteOnlyZip(
          folderNames: <String>['picakeep-已下载'],
          itemsByFolder: <String, List<VeneraFavoriteItem>>{
            'picakeep-已下载': <VeneraFavoriteItem>[
              _item(id: 'a', type: 2),
              _item(id: 'b', type: 3),
              _item(id: 'c', type: 2),
            ],
          },
        ),
        'matched.venera',
      );
      final outcome = await VeneraImportService.import(
        path,
        guideSaidHasDownloadList: true,
        modeProcessesDownloads: true,
      );
      expect(outcome.ok, isTrue, reason: outcome.message);
      expect(outcome.downloadListOutcome, VeneraDownloadListOutcome.matched);
      expect(outcome.downloadListEntryCount, 3);
      expect(outcome.downloadList, isNotNull);
      expect(outcome.downloadList!.folderName, 'picakeep-已下载');
      expect(
        outcome.downloadList!.entries.map((e) => e.id).toList(),
        <String>['a', 'b', 'c'],
      );
      expect(
        outcome.details.any((d) => d.contains('已下载清单') && d.contains('3 条')),
        isTrue,
        reason: '${outcome.details}',
      );
    });

    test('我有下载 + 文件也要 + 名字不对 → missing，但导入不中断', () async {
      final path = _writePackage(
        _buildFavoriteOnlyZip(folderNames: <String>['PicaKeep已下载']),
        'missing.venera',
      );
      final outcome = await VeneraImportService.import(
        path,
        guideSaidHasDownloadList: true,
        modeProcessesDownloads: true,
      );
      expect(outcome.ok, isTrue, reason: '导入不应因缺夹而中断');
      expect(outcome.downloadListOutcome, VeneraDownloadListOutcome.missing);
      expect(outcome.downloadListEntryCount, 0);
      expect(outcome.downloadList, isNull);
      expect(
        outcome.details.any((d) => d.contains('未找到已下载清单收藏夹')),
        isTrue,
        reason: '${outcome.details}',
      );
    });

    test('夹存在但为空 → matched + 0 条，并给出「夹是空的」warning', () async {
      final path = _writePackage(
        _buildFavoriteOnlyZip(folderNames: <String>['PicaKeep-已下载']),
        'empty.venera',
      );
      final outcome = await VeneraImportService.import(
        path,
        guideSaidHasDownloadList: true,
        modeProcessesDownloads: true,
      );
      expect(outcome.ok, isTrue);
      expect(outcome.downloadListOutcome, VeneraDownloadListOutcome.matched);
      expect(outcome.downloadListEntryCount, 0);
      expect(
        outcome.warnings.any((w) => w.contains('是空的')),
        isTrue,
        reason: '${outcome.warnings}',
      );
    });
  });

  // ── 手动选择收藏夹（89 §14.14） ───────────────────────────────────────────
  group('手动选择收藏夹', () {
    test('VeneraManualDownloadListSelection 往返编码 + 容错', () {
      const selection = VeneraManualDownloadListSelection(
        rootPath: '/tmp/root',
        folderName: '我的下载',
        entryCount: 3,
        source: veneraManualDownloadListSourceLocal,
      );
      final parsed =
          VeneraManualDownloadListSelection.tryParse(selection.encode());
      expect(parsed, isNotNull);
      expect(parsed!.rootPath, '/tmp/root');
      expect(parsed.folderName, '我的下载');
      expect(parsed.entryCount, 3);
      expect(parsed.source, veneraManualDownloadListSourceLocal);
      expect(parsed.isFromLocalFavorites, isTrue);

      expect(VeneraManualDownloadListSelection.tryParse(null), isNull);
      expect(VeneraManualDownloadListSelection.tryParse(''), isNull);
      expect(VeneraManualDownloadListSelection.tryParse('not json'), isNull);
      expect(
        VeneraManualDownloadListSelection.tryParse('{"folderName":"  "}'),
        isNull,
      );
      final defaulted =
          VeneraManualDownloadListSelection.tryParse('{"folderName":"夹"}');
      expect(defaulted, isNotNull);
      expect(defaulted!.source, veneraManualDownloadListSourcePackage);
      expect(defaulted.entryCount, 0);
      expect(defaulted.rootPath, '');
      expect(defaulted.isFromLocalFavorites, isFalse);
    });

    test('save / load：按归一化根隔离；存的是归一后的 root', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      expect(await loadVeneraManualDownloadListSelection(), isNull);
      await saveVeneraManualDownloadListSelection(
        const VeneraManualDownloadListSelection(
          rootPath: '/tmp/venera-root/',
          folderName: '我的下载',
          entryCount: 3,
          source: veneraManualDownloadListSourceLocal,
        ),
      );
      final loaded = await loadVeneraManualDownloadListSelection(
        rootPath: '/tmp/venera-root',
      );
      expect(loaded, isNotNull);
      expect(loaded!.folderName, '我的下载');
      expect(loaded.entryCount, 3);
      expect(
        loaded.rootPath,
        normalizeVeneraMatchRoot('/tmp/venera-root'),
        reason: '存储层要归一 rootPath（与匹配库主键同口径）',
      );
      expect(
        await loadVeneraManualDownloadListSelection(rootPath: '/tmp/other'),
        isNull,
      );
      expect(await loadVeneraManualDownloadListSelection(), isNotNull);
    });

    test('buildVeneraManualFolderCoverageIndex：只填 favorite 线索、键按目录名归一、重名先到先得',
        () {
      final index = buildVeneraManualFolderCoverageIndex(
        folderName: '  我的下载 ',
        entries: const <VeneraManualFolderEntry>[
          VeneraManualFolderEntry(name: '作品标题', target: '301', typeKey: 2),
          VeneraManualFolderEntry(name: '作品标题', target: '999', typeKey: 2),
          VeneraManualFolderEntry(name: '   ', target: '302', typeKey: 2),
          VeneraManualFolderEntry(name: '空目标', target: '  ', typeKey: 2),
        ],
      );
      expect(index.keys.toList(), <String>[veneraDirectoryName('作品标题')]);
      final clue = index[veneraDirectoryName('作品标题')]!;
      expect(clue.favoriteFolder, '我的下载');
      expect(clue.favoriteTarget, '301');
      expect(clue.favoriteType, 2);
      expect(clue.hasFavoriteClue, isTrue);
      expect(clue.origin, veneraCoverageOriginFolder);
      expect(
        buildVeneraManualFolderCoverageIndex(
          folderName: '   ',
          entries: const <VeneraManualFolderEntry>[
            VeneraManualFolderEntry(name: 'x', target: '1', typeKey: 2),
          ],
        ),
        isEmpty,
      );
    });
  });
}
