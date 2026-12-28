/// Pixiv 下载内容迁移的**端到端**契约（36 号）。
///
/// ## 为什么必须真跑文件系统与 sqlite
///
/// 迁移要做三件事，且**缺一不可**：移动实体、在新根 db 写入记录、从旧根 db 删除记录。
/// 少任何一步的症状都是"文件在、但列表打不开"或者"列表指向不存在的路径"，
/// 而这三种做法在纯函数测试里长得一模一样。所以这里建真实的临时目录 +
/// 真实的 `download.db`（sqlite3），跑完整流程再逐项断言。
///
/// 覆盖的关键性质：
/// 1. **只搬 Pixiv**，其它来源的实体与记录一个都不动；
/// 2. 记录跟着实体走（新根有、旧根没有）；
/// 3. **可重入** —— 再跑一次不重复搬，也不报错；
/// 4. 目标已存在同名实体时**不覆盖**；
/// 5. 源实体已消失时记录照搬（否则旧 db 留下永远打不开的记录）。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart'
    show kDownloadMigrationPartialSuffix;
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

/// 一条 Pixiv 记录的 json（字段与真机取证一致：带 `sourceKey`）。
String _pixivJson(String id, {String name = '作品'}) => jsonEncode(<String, dynamic>{
      'id': id,
      'name': name,
      'subTitle': '作者',
      'tags': <String>['tag'],
      'sourceKey': 'pixiv',
      'sourceName': 'pixiv',
      'cover': '',
      'comicId': id.split('pixiv').last,
      'downloadedEps': <int>[1],
    });

/// 一条其它来源的 json。
String _otherJson(String id) => jsonEncode(<String, dynamic>{
      'id': id,
      'name': '别处的作品',
      'subTitle': '别的作者',
      'tags': <String>[],
      'sourceKey': 'nhentai',
      'sourceName': 'nhentai',
      'cover': '',
      'comicId': id,
      'downloadedEps': <int>[1],
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open(
      p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
    ),
  );

  late Directory workspace;
  late String fromRoot;
  late String toRoot;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_pixiv_mig_');
    fromRoot = p.join(workspace.path, 'download');
    toRoot = p.join(workspace.path, 'download_pixiv');
    await Directory(fromRoot).create(recursive: true);
  });

  tearDown(() async {
    debugRenameRetry = null;
    debugConflictClock = DateTime.now;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 sqlite 句柄可能还被缓存持着；删不掉就留在临时目录里。
    }
  });

  void writeRow(
    String root, {
    required String id,
    required String title,
    required String directory,
    required String json,
  }) {
    final db = sqlite3.open(p.join(root, 'download.db'));
    db.execute('''
      create table if not exists download (
        id text primary key,
        title text,
        subtitle text,
        time int,
        directory text,
        size int,
        json text
      )
    ''');
    db.execute(
      'insert or replace into download '
      '(id, title, subtitle, time, directory, size, json) values (?,?,?,?,?,?,?)',
      <Object?>[id, title, '', 0, directory, 0, json],
    );
    db.dispose();
  }

  List<String> idsIn(String root) {
    final file = File(p.join(root, kPixivMigrationDownloadDbName));
    if (!file.existsSync()) {
      return const <String>[];
    }
    final db = sqlite3.open(file.path);
    final rows = db.select('select id from download order by id');
    final ids = rows.map((row) => row['id'].toString()).toList();
    db.dispose();
    return ids;
  }

  String? directoryOf(String root, String id) {
    final file = File(p.join(root, kPixivMigrationDownloadDbName));
    if (!file.existsSync()) {
      return null;
    }
    final db = sqlite3.open(file.path);
    final rows = db.select('select directory from download where id = ?', [id]);
    final value = rows.isEmpty ? null : rows.first['directory']?.toString();
    db.dispose();
    return value;
  }

  /// 造一条"目录形态"的作品：`<root>/<name>/1.jpg`。
  Future<String> makeDirectoryEntry(String root, String name) async {
    final dir = Directory(p.join(root, name));
    await dir.create(recursive: true);
    await File(p.join(dir.path, '1.jpg')).writeAsString('x');
    return dir.path;
  }

  /// 造一条"单图/压缩包形态"的作品文件。
  Future<String> makeFileEntry(String root, String name) async {
    final file = File(p.join(root, name));
    await file.writeAsString('x');
    return file.path;
  }

  group('只搬 Pixiv，其余原样不动', () {
    test('目录形态 + 单文件形态都搬走，记录的 directory 指向新根', () async {
      final dirPath = await makeDirectoryEntry(fromRoot, 'Vodyanitsa');
      final filePath = await makeFileEntry(fromRoot, '稿件_148954915_p0.jpg');
      final otherPath = await makeDirectoryEntry(fromRoot, 'nhentai-123');
      writeRow(fromRoot,
          id: 'pixiv150034783',
          title: 'Vodyanitsa',
          directory: dirPath,
          json: _pixivJson('pixiv150034783'));
      writeRow(fromRoot,
          id: 'pixiv148954915',
          title: '稿件',
          directory: filePath,
          json: _pixivJson('pixiv148954915'));
      writeRow(fromRoot,
          id: 'nhentai123',
          title: '别处的作品',
          directory: otherPath,
          json: _otherJson('nhentai123'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.movedEntries, 2);
      expect(result.skippedEntries, 0);
      expect(result.failures, isEmpty);

      // 实体：Pixiv 的到了新根，旧的没了；别的来源原样留着。
      expect(Directory(p.join(toRoot, 'Vodyanitsa')).existsSync(), isTrue);
      expect(
        File(p.join(toRoot, '稿件_148954915_p0.jpg')).existsSync(),
        isTrue,
      );
      expect(Directory(dirPath).existsSync(), isFalse);
      expect(File(filePath).existsSync(), isFalse);
      expect(Directory(otherPath).existsSync(), isTrue);

      // 记录：旧根只剩 nhentai，新根拿到两条 Pixiv。
      expect(idsIn(fromRoot), <String>['nhentai123']);
      expect(idsIn(toRoot), <String>['pixiv148954915', 'pixiv150034783']);
      // 记录里的路径必须是**相对名**（与写入侧 `_upsertDownloadRecord` 同口径）：
      // db 存的是"根目录下的单段名"，绝对路径只由读取侧拼出来。
      // 写绝对路径会让记录在"换根 / 根被重定位"后立刻失效。
      expect(directoryOf(toRoot, 'pixiv150034783'), 'Vodyanitsa');
    });

    test('内容也跟着搬（不是只挪了个空目录）', () async {
      final dirPath = await makeDirectoryEntry(fromRoot, '完全で瀟洒な従者');
      writeRow(fromRoot,
          id: 'pixiv150033282',
          title: '完全で瀟洒な従者',
          directory: dirPath,
          json: _pixivJson('pixiv150033282'));

      await migratePixivDownloadEntries(fromRoot: fromRoot, toRoot: toRoot);

      expect(
        File(p.join(toRoot, '完全で瀟洒な従者', '1.jpg')).existsSync(),
        isTrue,
      );
    });

    test('没有可解析 json 的老式行：靠 id 前缀也能搬', () async {
      final dirPath = await makeDirectoryEntry(fromRoot, '老记录');
      writeRow(fromRoot,
          id: 'pixiv150000001',
          title: '老记录',
          directory: dirPath,
          json: '{}');

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.movedEntries, 1);
      expect(idsIn(toRoot), <String>['pixiv150000001']);
    });

    test('`directory` 是**相对名**（真机形态）→ 实体照样搬、记录仍写相对名',
        () async {
      // ⚠️ 这条是本迁移器最危险的一处，用真机数据形态钉死。
      //
      // 设备 `download.db` 里 `directory` 存的是**根目录下的单段名**
      // （实测：`是色兔子peko`、`墨心mc_稿件_149433791_p6.zip`），
      // 读取侧才 `p.join(root, directory)` 拼成绝对路径。
      //
      // 第一版迁移器直接把它当绝对路径用，后果是：
      // `_entityExists('是色兔子peko')` 恒为假（相对名当路径找）→ **实体一个都不搬**；
      // 而记录被写进新库并**从旧库删除** ⇒ 内容变成孤儿
      // （文件还在 `download/` 里，列表里再也看不到）。
      final dirPath = await makeDirectoryEntry(fromRoot, '是色兔子peko');
      writeRow(fromRoot,
          id: 'pixiv79837313',
          title: '是色兔子peko',
          directory: '是色兔子peko',
          json: _pixivJson('pixiv79837313'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.movedEntries, 1, reason: '相对名也要能定位到实体并搬走');
      expect(result.failures, isEmpty);
      expect(Directory(p.join(toRoot, '是色兔子peko')).existsSync(), isTrue);
      expect(Directory(dirPath).existsSync(), isFalse);
      // 记录里写的**仍是相对名** —— 与写入侧同口径，换根后天然跟着走。
      // 写绝对路径会让这条记录在根被重定位后立刻失效。
      expect(directoryOf(toRoot, 'pixiv79837313'), '是色兔子peko');
    });

    test('相对名指向的实体不存在 → 只搬记录，且记录仍指向相对名', () async {
      // 「文件被删了但记录还在」的现实情况：不能因为找不到实体就整条跳过，
      // 否则旧库里会永远留着一条打不开的记录。
      writeRow(fromRoot,
          id: 'pixiv9',
          title: '已删除的作品',
          directory: '早就没了',
          json: _pixivJson('pixiv9'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.movedEntries, 0);
      expect(result.skippedEntries, 1);
      expect(result.failures, isEmpty);
      expect(idsIn(fromRoot), isEmpty);
      expect(directoryOf(toRoot, 'pixiv9'), '早就没了');
    });
  });

  group('可重入与冲突处理', () {
    test('再跑一次：一条都不重复搬，也不报错', () async {
      final dirPath = await makeDirectoryEntry(fromRoot, 'A');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'A',
          directory: dirPath,
          json: _pixivJson('pixiv1'));

      final first = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );
      expect(first.movedEntries, 1);

      final second = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );
      expect(second.movedEntries, 0);
      expect(second.skippedEntries, 0,
          reason: '记录已经从旧 db 删掉了，旧根里没有可搬的东西');
      expect(second.failures, isEmpty);
      expect(idsIn(fromRoot), isEmpty);
    });

    test('目标已存在同名实体 → 跳过实体但记录照搬，绝不覆盖', () async {
      // 074 语义变更：判据从“同名即跳过”变成“同类型且内容匹配才跳过”
      //（文件比大小、目录比文件数+总字节）。
      //
      // 这条用例之所以仍绿，是因为 `旧` / `新` 都是 3 字节（UTF-8），
      // `_entityMatches` 判等 → skipped。**不能**把它当“行为未变”的证据：
      // 若目标大小不同，074 之后会先隔离再重搬（见下方 P0 组）。
      final dirPath = await makeDirectoryEntry(fromRoot, 'dup');
      await File(p.join(dirPath, '1.jpg')).writeAsString('旧');
      final existing = await makeDirectoryEntry(toRoot, 'dup');
      await File(p.join(existing, '1.jpg')).writeAsString('新');
      writeRow(fromRoot,
          id: 'pixiv2',
          title: 'dup',
          directory: dirPath,
          json: _pixivJson('pixiv2'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.movedEntries, 0);
      expect(result.skippedEntries, 1);
      // 新根的内容**没被覆盖**。
      expect(File(p.join(existing, '1.jpg')).readAsStringSync(), '新');
      // 旧根的实体还在（跳过不等于删除）。
      expect(Directory(dirPath).existsSync(), isTrue);
      // 记录仍然搬过去了，指向新根那个同名目录（相对名，见文件头说明）。
      expect(idsIn(toRoot), <String>['pixiv2']);
      expect(directoryOf(toRoot, 'pixiv2'), 'dup');
    });

    test('源实体已经不在了 → 只搬记录（旧 db 不留打不开的记录）', () async {
      writeRow(fromRoot,
          id: 'pixiv3',
          title: '已删除的作品',
          directory: p.join(fromRoot, '不存在的目录'),
          json: _pixivJson('pixiv3'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.movedEntries, 0);
      expect(result.skippedEntries, 1);
      expect(idsIn(toRoot), <String>['pixiv3']);
      expect(idsIn(fromRoot), isEmpty);
    });
  });

  group('不该干活的时候不干活', () {
    test('源与目标是同一个目录 → 直接空结果', () async {
      final dirPath = await makeDirectoryEntry(fromRoot, 'A');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'A',
          directory: dirPath,
          json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: fromRoot,
      );

      expect(result.movedEntries, 0);
      expect(result.skippedEntries, 0);
      expect(idsIn(fromRoot), <String>['pixiv1']);
    });

    test('源根没有 download.db → 空结果且不创建目标目录', () async {
      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.hasWork, isFalse);
      expect(Directory(toRoot).existsSync(), isFalse);
    });

    test('源里一条 Pixiv 记录都没有 → 空结果', () async {
      final otherPath = await makeDirectoryEntry(fromRoot, 'other');
      writeRow(fromRoot,
          id: 'nhentai1',
          title: 'x',
          directory: otherPath,
          json: _otherJson('nhentai1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.hasWork, isFalse);
      expect(idsIn(fromRoot), <String>['nhentai1']);
    });
  });

  group('countPixivEntriesInRoot（决定要不要显示迁移入口）', () {
    test('数得对，且不修改任何东西', () async {
      final a = await makeDirectoryEntry(fromRoot, 'A');
      final b = await makeDirectoryEntry(fromRoot, 'B');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: a, json: _pixivJson('pixiv1'));
      writeRow(fromRoot,
          id: 'pixiv2', title: 'B', directory: b, json: _pixivJson('pixiv2'));
      writeRow(fromRoot,
          id: 'nhentai1', title: 'C', directory: b, json: _otherJson('nhentai1'));

      expect(await countPixivEntriesInRoot(fromRoot), 2);
      expect(Directory(a).existsSync(), isTrue, reason: '只读，不搬东西');
      expect(idsIn(fromRoot), hasLength(3));
    });

    test('目录不存在 / 没有 db → 0（不抛）', () async {
      expect(await countPixivEntriesInRoot(p.join(workspace.path, 'nope')), 0);
      expect(await countPixivEntriesInRoot(''), 0);
    });
  });

  // 066 §4.4 / §4.5：M1「只重试失败项」。
  //
  // 安全性依据：失败时 `_upsertRow` 与 `delete` 都在 `try` 内且未执行，
  // 记录仍完整留在旧 db，所以按 id 重试不会重复搬、也不会丢记录。
  group('onlyEntryIds（只重试失败项）', () {
    test('只搬指定 id，其余原样留在旧根', () async {
      final a = await makeDirectoryEntry(fromRoot, 'A');
      final b = await makeDirectoryEntry(fromRoot, 'B');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: a, json: _pixivJson('pixiv1'));
      writeRow(fromRoot,
          id: 'pixiv2', title: 'B', directory: b, json: _pixivJson('pixiv2'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
        onlyEntryIds: <String>{'pixiv2'},
      );

      expect(result.movedEntries, 1, reason: 'movedEntries 是本次调用口径');
      expect(result.failedIds, isEmpty);
      expect(idsIn(toRoot), <String>['pixiv2']);
      expect(idsIn(fromRoot), <String>['pixiv1'], reason: '未指定的条目一个都不动');
      expect(Directory(a).existsSync(), isTrue);
      expect(Directory(b).existsSync(), isFalse);
    });

    test('onProgress 的 total 等于待重试条数，不是整批条数', () async {
      final a = await makeDirectoryEntry(fromRoot, 'A');
      final b = await makeDirectoryEntry(fromRoot, 'B');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: a, json: _pixivJson('pixiv1'));
      writeRow(fromRoot,
          id: 'pixiv2', title: 'B', directory: b, json: _pixivJson('pixiv2'));

      final totals = <int>[];
      await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
        onlyEntryIds: <String>{'pixiv2'},
        onProgress: (current, total, label) => totals.add(total),
      );

      expect(totals, <int>[1],
          reason: '过滤在循环之前，total 必须是待重试条数');
    });

    test('空集合直接返回 empty，且**不创建目标目录**', () async {
      final a = await makeDirectoryEntry(fromRoot, 'A');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: a, json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
        onlyEntryIds: const <String>{},
      );

      expect(result.hasWork, isFalse);
      expect(result.failures, isEmpty);
      expect(result.failedIds, isEmpty);
      expect(Directory(toRoot).existsSync(), isFalse,
          reason: '"重试 0 项"不能顺手建一个空目标目录（与"什么都没做"不符）');
      expect(idsIn(fromRoot), <String>['pixiv1']);
    });

    // should 项（066 复查）：**非空但 0 命中**的 onlyEntryIds。
    //
    // 这条与"空集合提前返回"同源，理由一样：过滤后一条都不剩同样等于"什么都
    // 没做"，若照旧 `Directory(target).create`，用户会在目标位置白得一个空目录。
    // 早先只挡了空集合，非空但 0 命中会漏过去 —— 这条测试就是补那个漏。
    test('非空但 0 命中：同样返回 empty 且不创建目标目录', () async {
      final a = await makeDirectoryEntry(fromRoot, 'A');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: a, json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
        // 集合本身非空，但源库里没有这些 id（例如失败项已被别人搬走了）。
        onlyEntryIds: const <String>{'pixiv404', 'pixiv405'},
      );

      expect(result.hasWork, isFalse);
      expect(result.failures, isEmpty,
          reason: '0 命中不是错误，只是没什么可搬');
      expect(result.failedIds, isEmpty);
      expect(Directory(toRoot).existsSync(), isFalse,
          reason: '0 命中不能顺手建空目录');
      expect(idsIn(fromRoot), <String>['pixiv1'], reason: '源库原样不动');
    });

    test('null 与旧行为等价（不传时逐字一致）', () async {
      final a = await makeDirectoryEntry(fromRoot, 'A');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: a, json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
        onlyEntryIds: null,
      );

      expect(result.movedEntries, 1);
      expect(result.failedIds, isEmpty);
      expect(idsIn(toRoot), <String>['pixiv1']);
    });

    test('失败条目的 id 会进 failedIds，重试成功后只剩成功项', () async {
      // 造一条"目录字段为空"的失败：baseName 为空的分支同样记 failedIds。
      writeRow(fromRoot,
          id: 'pixiv3', title: '坏记录', directory: '', json: _pixivJson('pixiv3'));
      final good = await makeDirectoryEntry(fromRoot, '好的');
      writeRow(fromRoot,
          id: 'pixiv4', title: '好的', directory: good, json: _pixivJson('pixiv4'));

      final first = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );
      expect(first.failures, hasLength(1));
      expect(first.failedIds, <String>['pixiv3'],
          reason: 'failedIds 用 download 表主键，与 onlyEntryIds 同口径');
      expect(first.movedEntries, 1);

      // 只重试那条失败项：仍然失败（目录字段还是空），但不会再碰已搬的。
      final retry = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
        onlyEntryIds: first.failedIds.toSet(),
      );
      expect(retry.movedEntries, 0);
      expect(retry.skippedEntries, 0);
      expect(retry.failedIds, <String>['pixiv3']);
    });
  });

  // 074 §4 P0：幂等判据从"存在"改成"存在且匹配"，目标冲突先隔离再重搬。
  //
  // 这一组的前两条是**红测试**（旧代码会失败）：
  // - 最终名是半写文件时，旧代码 `_entityExists(to)` 为真 → skipped，
  //   唯一完整的源永远不会被搬过去；
  // - 目标同名但大小不同时，旧代码同样 skipped，把目标那份当成"已搬好"。
  group('P0 幂等判据与冲突隔离', () {
    /// 目标目录下所有 `非 staging、非 conflict` 的顶层名。
    List<String> visibleNames(String root) {
      final directory = Directory(root);
      if (!directory.existsSync()) {
        return const <String>[];
      }
      return directory
          .listSync(followLinks: false)
          .map((e) => p.basename(e.path))
          .where((name) => !name.endsWith(kDownloadMigrationPartialSuffix))
          .toList()
        ..sort();
    }

    List<String> conflictNames(String root) => visibleNames(root)
        .where((name) => name.contains('.conflict_'))
        .toList();

    test('红测试：最终名是半写文件（长度 < 源）→ 隔离后重搬，skipped 为 0', () async {
      final sourcePath = await makeFileEntry(fromRoot, 'work.jpg');
      const full = '完整内容，比半写的那份长得多';
      await File(sourcePath).writeAsString(full);
      // 预置**最终名**的半写文件：旧代码 `_entityExists(to)` 为真 → skipped。
      await Directory(toRoot).create(recursive: true);
      await File(p.join(toRoot, 'work.jpg')).writeAsString('半');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'work',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.skippedEntries, 0,
          reason: '半写文件不是"已搬好"，不能 skipped 掉唯一完整副本');
      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty);
      expect(File(p.join(toRoot, 'work.jpg')).readAsStringSync(), full,
          reason: '新内容必须来自源');
      final conflicts = conflictNames(toRoot);
      expect(conflicts, hasLength(1), reason: '旧目标必须被隔离，不能被覆盖');
      expect(File(p.join(toRoot, conflicts.single)).readAsStringSync(), '半',
          reason: '旧内容原样留在 *.conflict_*，不许静默删');
      expect(File(sourcePath).existsSync(), isFalse);
    });

    test('非区分性用例：预置 staging 名半写文件 → 照常搬、skipped 为 0（旧代码同样通过）',
        () async {
      // 这条**不区分新旧代码**（旧代码 `_entityExists(to)` 为假），只作回归保护。
      final sourcePath = await makeFileEntry(fromRoot, 'staged.jpg');
      await File(sourcePath).writeAsString('新的完整内容');
      await Directory(toRoot).create(recursive: true);
      await File(p.join(toRoot, 'staged.jpg$kDownloadMigrationPartialSuffix'))
          .writeAsString('半');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'staged',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.skippedEntries, 0);
      expect(result.movedEntries, 1);
      expect(File(p.join(toRoot, 'staged.jpg')).readAsStringSync(), '新的完整内容');
      expect(
        File(p.join(toRoot, 'staged.jpg$kDownloadMigrationPartialSuffix'))
            .existsSync(),
        isFalse,
        reason: '入口清理必须删掉本批条目的 staging 残留',
      );
    });

    test('目标同名但大小不同 → 隔离（原内容不丢），新内容来自源，skipped 为 0', () async {
      final sourcePath = await makeFileEntry(fromRoot, 'same.jpg');
      await File(sourcePath).writeAsString('abc');
      await Directory(toRoot).create(recursive: true);
      await File(p.join(toRoot, 'same.jpg')).writeAsString('abcdef');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'same',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.skippedEntries, 0);
      expect(result.movedEntries, 1);
      expect(File(p.join(toRoot, 'same.jpg')).readAsStringSync(), 'abc');
      final conflicts = conflictNames(toRoot);
      expect(conflicts, hasLength(1));
      expect(File(p.join(toRoot, conflicts.single)).readAsStringSync(), 'abcdef');
    });

    test('类型不匹配（源文件 / 目标同名目录）→ 隔离、不抛、failures 为空', () async {
      final sourcePath = await makeFileEntry(fromRoot, 'clash');
      await File(sourcePath).writeAsString('file');
      await Directory(p.join(toRoot, 'clash')).create(recursive: true);
      await File(p.join(toRoot, 'clash', 'old.txt')).writeAsString('old');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'clash',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.failures, isEmpty,
          reason: '`lengthSync()` 抛异常被记成失败会让该 id 永久失败，必须改成隔离');
      expect(result.failedIds, isEmpty);
      expect(result.movedEntries, 1);
      expect(result.skippedEntries, 0);
      expect(File(p.join(toRoot, 'clash')).readAsStringSync(), 'file');
      final conflicts = conflictNames(toRoot);
      expect(conflicts, hasLength(1));
      expect(
        File(p.join(toRoot, conflicts.single, 'old.txt')).readAsStringSync(),
        'old',
      );
    });

    test('类型不匹配（源目录 / 目标同名文件）→ 隔离、不抛、内容正确', () async {
      final sourcePath = await makeDirectoryEntry(fromRoot, 'clash2');
      await File(p.join(sourcePath, '1.jpg')).writeAsString('来自源');
      await Directory(toRoot).create(recursive: true);
      await File(p.join(toRoot, 'clash2')).writeAsString('旧文件');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'clash2',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.failures, isEmpty);
      expect(result.movedEntries, 1);
      expect(File(p.join(toRoot, 'clash2', '1.jpg')).readAsStringSync(), '来自源');
      final conflicts = conflictNames(toRoot);
      expect(conflicts, hasLength(1));
      expect(File(p.join(toRoot, conflicts.single)).readAsStringSync(), '旧文件');
    });

    test('目录少一个文件 → 隔离后重搬，目标里不出现源目录没有的旧文件', () async {
      final sourcePath = await makeDirectoryEntry(fromRoot, 'dir');
      await File(p.join(sourcePath, '2.jpg')).writeAsString('two');
      await Directory(p.join(toRoot, 'dir')).create(recursive: true);
      await File(p.join(toRoot, 'dir', '1.jpg')).writeAsString('x');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'dir',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.skippedEntries, 0);
      expect(result.movedEntries, 1);
      expect(
        visibleNames(p.join(toRoot, 'dir')),
        <String>['1.jpg', '2.jpg'],
        reason: 'merge-copy 会让旧残留文件永远删不掉；必须整目录隔离后重搬',
      );
      expect(conflictNames(toRoot), hasLength(1));
    });

    test('目录总字节不同（文件数与名字都相同）→ 隔离后重搬', () async {
      final sourcePath = await makeDirectoryEntry(fromRoot, 'dir2');
      await File(p.join(sourcePath, '1.jpg')).writeAsString('longer content');
      await Directory(p.join(toRoot, 'dir2')).create(recursive: true);
      await File(p.join(toRoot, 'dir2', '1.jpg')).writeAsString('x');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'dir2',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.skippedEntries, 0);
      expect(result.movedEntries, 1);
      expect(
        File(p.join(toRoot, 'dir2', '1.jpg')).readAsStringSync(),
        'longer content',
      );
      expect(conflictNames(toRoot), hasLength(1));
    });

    test('同盘快路径不退化：只 rename 一次，且不产生任何 staging 产物', () async {
      var renameCalls = 0;
      debugRenameRetry = <T>(Future<T> Function() rename) {
        renameCalls++;
        return rename();
      };
      final sourcePath = await makeDirectoryEntry(fromRoot, 'fast');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'fast',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.movedEntries, 1);
      expect(renameCalls, 1,
          reason: '同盘必须先试 rename（O(1)）；一旦无条件先复制就退化成整份复制');
      final leftovers = <String>[
        for (final root in [fromRoot, toRoot, workspace.path])
          ...visibleNames(root),
      ].where((name) => name.endsWith(kDownloadMigrationPartialSuffix)).toList();
      expect(leftovers, isEmpty, reason: '同盘路径不应产生 staging 副本');
    });

    test('注入 EXDEV：rename 失败才走 staging 复制 + rename 发布，内容不丢', () async {
      // 单卷环境无法真的跨盘，用 seam 模拟"第一次 rename 抛 EXDEV"：
      // 这条专门守住"同盘 rename 快路径 + 跨盘 staging 退路"的分支关系。
      var calls = 0;
      debugRenameRetry = <T>(Future<T> Function() rename) async {
        calls++;
        if (calls == 1) {
          throw const FileSystemException(
              'Cross-device link', '', OSError('Cross-device link', 18));
        }
        return rename();
      };
      final sourcePath = await makeDirectoryEntry(fromRoot, 'cross');
      await File(p.join(sourcePath, '2.jpg')).writeAsString('two');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'cross',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty);
      expect(calls, 2, reason: '1 次失败的 rename + 1 次 staging→最终名发布');
      expect(File(p.join(toRoot, 'cross', '1.jpg')).existsSync(), isTrue);
      expect(File(p.join(toRoot, 'cross', '2.jpg')).readAsStringSync(), 'two');
      expect(Directory(sourcePath).existsSync(), isFalse, reason: '发布成功后才删源');
      final leftovers = <String>[
        for (final root in [fromRoot, toRoot])
          ...visibleNames(root),
      ].where((name) => name.endsWith(kDownloadMigrationPartialSuffix)).toList();
      expect(leftovers, isEmpty, reason: 'staging 必须被发布掉，不能留在磁盘上');
    });

    test('入口残留清理：预置目标根 staging 名 → 跑完后磁盘上不存在', () async {
      final sourcePath = await makeFileEntry(fromRoot, 'a.jpg');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'a',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));
      final leftover = Directory('$toRoot$kDownloadMigrationPartialSuffix');
      await leftover.create(recursive: true);
      await File(p.join(leftover.path, 'junk')).writeAsString('junk');

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.movedEntries, 1);
      expect(leftover.existsSync(), isFalse,
          reason: 'staging 残留必须是"删掉"而不是"留着"（074 §4 P0-4）');
    });
  });

  group('P0 判据 _entityMatches（纯判等，不搬东西）', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory(p.join(workspace.path, 'match')).create();
    });

    test('空文件互相匹配；大小不同不匹配；目标不存在不匹配', () async {
      final a = File(p.join(dir.path, 'a'))..writeAsStringSync('');
      final b = File(p.join(dir.path, 'b'))..writeAsStringSync('');
      expect(await debugEntityMatches(a.path, b.path), isTrue);
      b.writeAsStringSync('x');
      expect(await debugEntityMatches(a.path, b.path), isFalse);
      expect(await debugEntityMatches(a.path, p.join(dir.path, 'nope')), isFalse);
      expect(await debugEntityMatches('', b.path), isFalse);
    });

    test('目录：文件数不同 / 总字节不同都不匹配', () async {
      final a = await Directory(p.join(dir.path, 'a')).create();
      final b = await Directory(p.join(dir.path, 'b')).create();
      await File(p.join(a.path, '1')).writeAsString('x');
      await File(p.join(b.path, '1')).writeAsString('x');
      expect(await debugEntityMatches(a.path, b.path), isTrue);
      await File(p.join(b.path, '2')).writeAsString('y');
      expect(await debugEntityMatches(a.path, b.path), isFalse,
          reason: '目录多一个文件必须判不匹配（否则旧残留永远清不掉）');
      await File(p.join(b.path, '2')).delete();
      await File(p.join(b.path, '1')).writeAsString('longer');
      expect(await debugEntityMatches(a.path, b.path), isFalse,
          reason: '总字节不同必须判不匹配');
    });

    test('类型不匹配（文件 vs 目录）直接 false，不抛异常', () async {
      final file = File(p.join(dir.path, 'f'))..writeAsStringSync('x');
      final folder = await Directory(p.join(dir.path, 'd')).create();
      expect(await debugEntityMatches(file.path, folder.path), isFalse);
      expect(await debugEntityMatches(folder.path, file.path), isFalse);
    });

    test('目标名带 staging 后缀 → 一律不匹配', () async {
      final a = await Directory(p.join(dir.path, 'a')).create();
      final b = await Directory(p.join(dir.path, 'b')).create();
      await File(p.join(a.path, '1')).writeAsString('x');
      await File(p.join(b.path, '1')).writeAsString('x');
      expect(await debugEntityMatches(a.path, b.path), isTrue);
      expect(
        await debugEntityMatches(a.path, '${b.path}$kDownloadMigrationPartialSuffix'),
        isFalse,
      );
    });
  });

  // 074 §4 P2：M1 接入统一迁移进度（条数 + 失败集合）。
  group('P2：M1 上报统一进度', () {
    test('上报 stage=moving、总数/当前条数与失败集合', () async {
      final a = await makeDirectoryEntry(fromRoot, 'A');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: a, json: _pixivJson('pixiv1'));
      final controller = MigrationTaskController.instance;
      final stages = <String>[];
      final totals = <int>[];
      String? label;
      void listener() {
        final progress = controller.progress;
        if (progress == null) return;
        stages.add(progress.stage);
        totals.add(progress.total);
        if (progress.currentEntry.isNotEmpty) label = progress.currentEntry;
      }

      controller.addListener(listener);
      addTearDown(() => controller.removeListener(listener));
      await migratePixivDownloadEntries(fromRoot: fromRoot, toRoot: toRoot);

      expect(controller.isRunning, isFalse, reason: '任务结束后必须销账');
      expect(stages, contains('moving'));
      expect(totals, contains(1));
      expect(label, 'A');
    });
  });

  // 077 P1：M1 字节级进度（预扫 + 跨盘分块复制的累计）。
  group('077 P1：M1 字节进度', () {
    test('processedBytes/totalBytes 单调，最终 processed==total', () async {
      final sourcePath = await makeDirectoryEntry(fromRoot, 'bytes');
      await File(p.join(sourcePath, '2.jpg')).writeAsString('second');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'bytes',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final controller = MigrationTaskController.instance;
      final processed = <int>[];
      final totals = <int>[];
      final fractions = <double>[];
      final currentBytes = <int>[];
      void listener() {
        final progress = controller.progress;
        if (progress == null || progress.stage != 'moving') return;
        processed.add(progress.processedBytes);
        totals.add(progress.totalBytes);
        final fraction = progress.displayFraction;
        if (fraction != null) fractions.add(fraction);
        currentBytes.add(progress.currentEntryBytes);
      }

      controller.addListener(listener);
      addTearDown(() => controller.removeListener(listener));
      await migratePixivDownloadEntries(fromRoot: fromRoot, toRoot: toRoot);

      expect(processed, isNotEmpty);
      for (var i = 1; i < processed.length; i++) {
        expect(processed[i], greaterThanOrEqualTo(processed[i - 1]));
      }
      for (var i = 1; i < fractions.length; i++) {
        expect(fractions[i], greaterThanOrEqualTo(fractions[i - 1]));
      }
      expect(totals.last, greaterThan(0));
      expect(processed.last, totals.last,
          reason: 'moved/skipped 都推进，最终 processed 必须等于预扫 total');
      expect(currentBytes.any((value) => value > 0), isTrue);
      expect(controller.isRunning, isFalse);
    });

    test('全 skipped 的批次最终 processed==totalBytes', () async {
      final sourcePath = await makeDirectoryEntry(fromRoot, 'skip');
      await File(p.join(sourcePath, '2.jpg')).writeAsString('second');
      // 目标已存在且内容匹配 → 走 skipped 分支，但字节仍应推进。
      await Directory(p.join(toRoot, 'skip')).create(recursive: true);
      await File(p.join(toRoot, 'skip', '1.jpg')).writeAsString('x');
      await File(p.join(toRoot, 'skip', '2.jpg')).writeAsString('second');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'skip',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final controller = MigrationTaskController.instance;
      final processed = <int>[];
      final totals = <int>[];
      void listener() {
        final progress = controller.progress;
        if (progress == null || progress.stage != 'moving') return;
        processed.add(progress.processedBytes);
        totals.add(progress.totalBytes);
      }

      controller.addListener(listener);
      addTearDown(() => controller.removeListener(listener));
      final result =
          await migratePixivDownloadEntries(fromRoot: fromRoot, toRoot: toRoot);
      expect(result.skippedEntries, 1);
      expect(totals.last, greaterThan(0));
      expect(processed.last, totals.last);
    });

    test('注入 EXDEV 后 staging 分块复制：字节单调且最终等于条目大小', () async {
      var calls = 0;
      debugRenameRetry = <T>(Future<T> Function() rename) async {
        calls++;
        if (calls == 1) {
          throw const FileSystemException(
              'Cross-device link', '', OSError('Cross-device link', 18));
        }
        return rename();
      };
      final sourcePath = await makeDirectoryEntry(fromRoot, 'cross_bytes');
      await File(p.join(sourcePath, '2.jpg')).writeAsString('second');
      writeRow(fromRoot,
          id: 'pixiv1',
          title: 'cross_bytes',
          directory: sourcePath,
          json: _pixivJson('pixiv1'));

      final controller = MigrationTaskController.instance;
      final processed = <int>[];
      final totals = <int>[];
      void listener() {
        final progress = controller.progress;
        if (progress == null || progress.stage != 'moving') return;
        processed.add(progress.processedBytes);
        totals.add(progress.totalBytes);
      }

      controller.addListener(listener);
      addTearDown(() => controller.removeListener(listener));
      final result =
          await migratePixivDownloadEntries(fromRoot: fromRoot, toRoot: toRoot);

      expect(result.movedEntries, 1);
      expect(calls, 2, reason: '1 次 EXDEV + 1 次 staging→最终名发布');
      expect(processed, isNotEmpty);
      for (var i = 1; i < processed.length; i++) {
        expect(processed[i], greaterThanOrEqualTo(processed[i - 1]));
      }
      expect(processed.last, totals.last);
      expect(processed.last, greaterThan(0));
    });
  });

  // 用户明确要求：**绝对不允许"新建空库再往里填"**。
  //
  // 逐行 insert 只认得本文件写死的 7 个列，且中途失败会留下半填的库。这一组
  // 钉住"整文件复制"的两条硬性质：结构原样保留、失败时什么都不留。
  group('整库复制（不再建空库逐行填）', () {
    /// 用自定义结构建一个库，返回路径。
    ///
    /// 与 `writeRow` 的区别：这里可以多一列、多一个索引 —— 正是逐行 insert
    /// 会丢掉、而整文件复制必须保住的东西。
    String writeRawDb(
      String root, {
      required bool withExtraColumn,
      required bool withIndex,
    }) {
      final path = p.join(root, kPixivMigrationDownloadDbName);
      final db = sqlite3.open(path);
      db.execute('''
        create table if not exists download (
          id text primary key,
          title text,
          subtitle text,
          time int,
          directory text,
          size int,
          json text
          ${withExtraColumn ? ', extra_meta text' : ''}
        )
      ''');
      if (withIndex) {
        db.execute('create index if not exists idx_download_time on download(time)');
      }
      db.dispose();
      return path;
    }

    /// 库里所有 schema 对象（表/索引/触发器）的 `type:name`，排好序便于比对。
    List<String> schemaObjects(String dbPath) {
      final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
      final rows = db.select(
          "select type, name from sqlite_master "
          "where name not like 'sqlite_%' order by type, name");
      final values =
          rows.map((row) => '${row['type']}:${row['name']}').toList();
      db.dispose();
      return values;
    }

    test('目标无库 → 整文件复制：结构与索引一致，Pixiv 行数一致', () async {
      final dbPath = writeRawDb(fromRoot,
          withExtraColumn: true, withIndex: true);
      final dir = await makeDirectoryEntry(fromRoot, 'A');
      final file = await makeFileEntry(fromRoot, 'b.jpg');
      // 只迁移 Pixiv 行；库里本来就有一条别的来源（它不该跟过去）。
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: dir, json: _pixivJson('pixiv1'));
      writeRow(fromRoot,
          id: 'pixiv2', title: 'b', directory: file, json: _pixivJson('pixiv2'));
      final other = await makeDirectoryEntry(fromRoot, 'elsewhere');
      writeRow(fromRoot,
          id: 'nhentai7',
          title: 'other',
          directory: other,
          json: _otherJson('nhentai7'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );
      expect(result.movedEntries, 2);
      expect(result.failures, isEmpty);

      final targetDbPath = p.join(toRoot, kPixivMigrationDownloadDbName);
      expect(File(targetDbPath).existsSync(), isTrue);
      // 结构完整保留：逐行 insert 会丢掉 extra_meta 与 idx_download_time。
      expect(
        schemaObjects(targetDbPath),
        <String>['index:idx_download_time', 'table:download'],
        reason: '整文件复制必须保住索引等结构信息',
      );
      // 多出来的列也在（建表语句里看得见）。
      final probe = sqlite3.open(targetDbPath, mode: OpenMode.readOnly);
      final columns = probe
          .select('pragma table_info(download)')
          .map((row) => row['name'].toString())
          .toList();
      probe.dispose();
      expect(columns, contains('extra_meta'),
          reason: '本模块不认识的列也必须原样保留');
      // Pixiv 行数一致；别的来源不跟过来（它的相对路径只在源根成立）。
      expect(idsIn(toRoot), <String>['pixiv1', 'pixiv2']);
      expect(idsIn(fromRoot), <String>['nhentai7'],
          reason: '成功迁移的 Pixiv 记录必须从旧库删除，否则下次还会被当成待迁');
      // 源库本体不被改写。
      expect(schemaObjects(dbPath),
          <String>['index:idx_download_time', 'table:download']);
    });

    test('目标库已有非 Pixiv 行 → 合并后两边数据都在', () async {
      // 目标根此前已经有一份库（别的来源记录 / 上一轮迁移的 Pixiv 记录）。
      final dir = await makeDirectoryEntry(fromRoot, 'A');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: dir, json: _pixivJson('pixiv1'));
      await makeDirectoryEntry(toRoot, 'old-work');
      // 真机上这一列是**相对名**（见文件头说明），这里照真机形态写。
      writeRow(toRoot,
          id: 'nhentai9',
          title: '目标原有',
          directory: 'old-work',
          json: _otherJson('nhentai9'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.failures, isEmpty);
      expect(idsIn(toRoot), <String>['nhentai9', 'pixiv1'],
          reason: '合并不能让目标原有的记录消失（那会让它们的实体变成孤儿）');
      expect(directoryOf(toRoot, 'nhentai9'), 'old-work',
          reason: '目标原有行的 directory 不能被源版本覆盖');
      expect(directoryOf(toRoot, 'pixiv1'), 'A');
      // 旧目标库必须留档，不能静默删除。
      final backups = Directory(toRoot)
          .listSync(followLinks: false)
          .map((e) => p.basename(e.path))
          .where((name) => name.startsWith('$kPixivMigrationDownloadDbName.bak-'))
          .toList();
      expect(backups, hasLength(1), reason: '覆盖前必须把旧库改名留档');
    });

    test('.part 校验失败（坏库）→ ok=false、.part 被删、目标库不落地', () async {
      final dir = await makeDirectoryEntry(fromRoot, 'A');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: dir, json: _pixivJson('pixiv1'));
      // 复制完成后把 .part 写成一堆垃圾，模拟"复制到一半内容坏了"。
      debugDbCopyTransform = (partPath) async {
        await File(partPath).writeAsString('not a database', flush: true);
      };
      addTearDown(() => debugDbCopyTransform = null);

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.failures, isNotEmpty,
          reason: '库没复制成功必须让用户知道，不能静默');
      final leftovers = Directory(toRoot)
          .listSync(followLinks: false)
          .map((e) => p.basename(e.path))
          .where((name) =>
              name.contains(kDownloadMigrationPartialSuffix) ||
              name.startsWith('$kPixivMigrationDownloadDbName.bak-'))
          .toList();
      expect(leftovers, isEmpty, reason: '失败必须删掉 .part，也不该产生备份');
      expect(
        File(p.join(toRoot, kPixivMigrationDownloadDbName)).existsSync(),
        isFalse,
        reason: '校验没过的库绝不能发布',
      );
      // **记录一条都不能删**：源库保持原样，用户还能重试。
      expect(idsIn(fromRoot), <String>['pixiv1'],
          reason: '复制失败时删旧记录 = 永久丢记录');
    });

    test('rename 后目标字节不符 → failures 非空、源保留', () async {
      // 注入一个"rename 成功但目标内容少了"的 rename：模拟底层文件系统
      // 在半途截断（网络盘 / 大小写不敏感文件系统上确实会发生）。
      var calls = 0;
      debugRenameRetry = <T>(Future<T> Function() rename) async {
        calls++;
        final value = await rename();
        if (calls == 1) {
          // 只在实体 rename 之后动手脚；后续的库发布不受影响。
          // 把目标目录里的文件截断成 0 字节 → 文件数一样、总字节不同。
          for (final entity in Directory(toRoot).listSync(followLinks: false)) {
            if (entity is File) {
              await entity.writeAsString('', flush: true);
            } else if (entity is Directory) {
              for (final inner
                  in entity.listSync(recursive: true, followLinks: false)) {
                if (inner is File) await inner.writeAsString('', flush: true);
              }
            }
          }
        }
        return value;
      };
      final dirPath = await makeDirectoryEntry(fromRoot, 'A');
      await File(p.join(dirPath, '1.jpg')).writeAsString('内容');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: dirPath, json: _pixivJson('pixiv1'));

      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
      );

      expect(result.failures, isNotEmpty,
          reason: '目标字节与源不符必须记失败，不能报成功');
      expect(result.failedIds, <String>['pixiv1']);
      expect(Directory(p.join(fromRoot, 'A')).existsSync(), isTrue,
          reason: '复核不符时必须保留源，宁可这次没搬');
      expect(idsIn(fromRoot), <String>['pixiv1'],
          reason: '失败的条目记录留在旧库，下次可重试');
      expect(idsIn(toRoot), isEmpty);
    });

    test('shouldStop 在条目边界生效：前面的条目照常完成并写库', () async {
      final a = await makeDirectoryEntry(fromRoot, 'A');
      final b = await makeDirectoryEntry(fromRoot, 'B');
      final c = await makeDirectoryEntry(fromRoot, 'C');
      writeRow(fromRoot,
          id: 'pixiv1', title: 'A', directory: a, json: _pixivJson('pixiv1'));
      writeRow(fromRoot,
          id: 'pixiv2', title: 'B', directory: b, json: _pixivJson('pixiv2'));
      writeRow(fromRoot,
          id: 'pixiv3', title: 'C', directory: c, json: _pixivJson('pixiv3'));

      // 第 2 次检查时返回 true：第 1 条做完、第 2 条开始前停。
      var checks = 0;
      final result = await migratePixivDownloadEntries(
        fromRoot: fromRoot,
        toRoot: toRoot,
        shouldStop: () => ++checks >= 2,
      );

      expect(result.movedEntries, 1);
      expect(idsIn(toRoot), <String>['pixiv1']);
      expect(idsIn(fromRoot), <String>['pixiv2', 'pixiv3'],
          reason: '已完成的条目要写进新库并从旧库删除；没轮到的原样留着');
      expect(Directory(p.join(fromRoot, 'B')).existsSync(), isTrue);
      expect(Directory(p.join(fromRoot, 'C')).existsSync(), isTrue);
    });
  });
}
