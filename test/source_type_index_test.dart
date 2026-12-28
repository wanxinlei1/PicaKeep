/// 「type 哈希 → 源标识」持久化索引（`lib/foundation/source_type_index.dart`）
/// 的契约测试。
///
/// 为什么这部分必须有测试：`type` 是哈希、不可逆，这张表是**源卸载后**
/// 唯一能反查回源 key/显示名的依据。它写坏或读坏不能把应用拖垮，也不能让
/// 已登记的数据消失。
///
/// 全部用例用 `setDirectoryForTesting` 指到临时目录，不依赖 `App.init`
/// 与全局 `App.dataPath`。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/source_type_index.dart';

void main() {
  late Directory root;

  File indexFile() => File(p.join(root.path, SourceTypeIndex.fileName));

  Map<String, dynamic> readIndexJson() =>
      jsonDecode(indexFile().readAsStringSync()) as Map<String, dynamic>;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pk_source_type_index_');
    SourceTypeIndex.setDirectoryForTesting(root.path);
  });

  tearDown(() {
    SourceTypeIndex.resetForTesting();
    try {
      if (root.existsSync()) root.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 偶发句柄延迟释放；残留交给系统临时目录清理。
    }
  });

  test('I1 空目录：加载成功但为空表，不创建文件', () async {
    await SourceTypeIndex.ensureLoaded();

    expect(SourceTypeIndex.isLoaded, isTrue);
    expect(SourceTypeIndex.lookup(123), isNull);
    expect(indexFile().existsSync(), isFalse);
  });

  test('I2 recordAll 写入内存与磁盘，格式为 {type: {key,name,builtIn}}', () async {
    const record = SourceTypeRecord(
      sourceKey: 'wnacg',
      displayName: '紳士漫畫',
    );
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      'custom_wnacg'.hashCode: record,
    });

    expect(
      SourceTypeIndex.lookup('custom_wnacg'.hashCode),
      record,
      reason: '写入后立即可查',
    );
    expect(indexFile().existsSync(), isTrue);
    final json = readIndexJson();
    expect(json.keys, <String>['${'custom_wnacg'.hashCode}']);
    final entry = json.values.single as Map<String, dynamic>;
    expect(entry['key'], 'wnacg');
    expect(entry['name'], '紳士漫畫');
    expect(entry['builtIn'], isFalse);
  });

  test('I3 重载：丢弃内存后从磁盘读回同一条', () async {
    const record = SourceTypeRecord(
      sourceKey: 'jm',
      displayName: '禁漫',
      isBuiltIn: true,
    );
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{42: record});

    // 传同一个目录 = 模拟应用重启（内存清空，下次重新读盘）。
    SourceTypeIndex.setDirectoryForTesting(root.path);
    expect(SourceTypeIndex.isLoaded, isFalse);

    await SourceTypeIndex.ensureLoaded();
    expect(SourceTypeIndex.lookup(42), record);
  });

  test('I4 同步懒加载：不 await ensureLoaded，lookup 也能读到', () async {
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      7: const SourceTypeRecord(sourceKey: 'copy_manga', displayName: '拷贝漫画'),
    });
    SourceTypeIndex.setDirectoryForTesting(root.path);

    // 渲染帧里就是这种调用方式（displayNameOf 同步调 lookup）。
    expect(SourceTypeIndex.isLoaded, isFalse);
    final record = SourceTypeIndex.lookup(7);
    expect(record?.sourceKey, 'copy_manga');
    expect(SourceTypeIndex.isLoaded, isTrue);
  });

  test('I5 JSON 损坏：按空表处理、记日志，不抛异常', () async {
    indexFile().writeAsStringSync('{not valid json');

    await expectLater(SourceTypeIndex.ensureLoaded(), completes);
    expect(SourceTypeIndex.isLoaded, isTrue);
    expect(SourceTypeIndex.lookup(1), isNull);

    // 损坏状态下的写入必须能覆盖坏文件（否则索引永久不可用）。
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      2: const SourceTypeRecord(sourceKey: 'jm', displayName: '禁漫'),
    });
    SourceTypeIndex.setDirectoryForTesting(root.path);
    await SourceTypeIndex.ensureLoaded();
    expect(SourceTypeIndex.lookup(2)?.sourceKey, 'jm');
  });

  test('I6 顶层不是对象：按空表处理', () async {
    indexFile().writeAsStringSync('[1, 2, 3]');

    await SourceTypeIndex.ensureLoaded();
    expect(SourceTypeIndex.isLoaded, isTrue);
    expect(SourceTypeIndex.lookup(0), isNull);
  });

  test('I7 单条坏记录被隔离，好记录保留', () async {
    indexFile().writeAsStringSync(jsonEncode(<String, Object?>{
      // 好记录。
      '100': <String, Object?>{
        'key': 'wnacg',
        'name': '紳士漫畫',
        'builtIn': false,
      },
      // 缺 key。
      '101': <String, Object?>{'name': '没有 key'},
      // key 空串。
      '102': <String, Object?>{'key': '   '},
      // 值不是对象。
      '103': 'just-a-string',
      // 键不是 int。
      'not-a-type': <String, Object?>{'key': 'x', 'name': 'x'},
    }));

    await SourceTypeIndex.ensureLoaded();
    expect(SourceTypeIndex.lookup(100)?.sourceKey, 'wnacg');
    expect(SourceTypeIndex.lookup(101), isNull);
    expect(SourceTypeIndex.lookup(102), isNull);
    expect(SourceTypeIndex.lookup(103), isNull);
  });

  test('I8 缺 name / builtIn 的记录：name 退化为 key，builtIn 为 false', () async {
    indexFile().writeAsStringSync(jsonEncode(<String, Object?>{
      '200': <String, Object?>{'key': 'hitomi'},
    }));

    await SourceTypeIndex.ensureLoaded();
    final record = SourceTypeIndex.lookup(200);
    expect(record?.sourceKey, 'hitomi');
    expect(record?.displayName, 'hitomi');
    expect(record?.isBuiltIn, isFalse);
  });

  test('I9 并发 recordAll 不互相覆盖：两批都落盘', () async {
    const first = SourceTypeRecord(sourceKey: 'wnacg', displayName: '紳士漫畫');
    const second = SourceTypeRecord(sourceKey: 'jm', displayName: '禁漫');
    await Future.wait(<Future<void>>[
      SourceTypeIndex.recordAll(<int, SourceTypeRecord>{1: first}),
      SourceTypeIndex.recordAll(<int, SourceTypeRecord>{2: second}),
    ]);

    expect(SourceTypeIndex.lookup(1), first);
    expect(SourceTypeIndex.lookup(2), second);

    SourceTypeIndex.setDirectoryForTesting(root.path);
    await SourceTypeIndex.ensureLoaded();
    expect(SourceTypeIndex.lookup(1), first);
    expect(SourceTypeIndex.lookup(2), second);
  });

  test('I10 recordAll 合并磁盘已有记录而不是覆盖整表', () async {
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      1: const SourceTypeRecord(sourceKey: 'wnacg', displayName: '紳士漫畫'),
    });
    // 模拟「另一个进程/上一次运行」写过的表：丢弃内存后重新写一条新的。
    SourceTypeIndex.setDirectoryForTesting(root.path);
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      2: const SourceTypeRecord(sourceKey: 'jm', displayName: '禁漫'),
    });

    expect(SourceTypeIndex.lookup(1)?.sourceKey, 'wnacg');
    expect(SourceTypeIndex.lookup(2)?.sourceKey, 'jm');
  });

  test('I11 clear：清空内存并删除文件，之后重载仍为空', () async {
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      3: const SourceTypeRecord(sourceKey: 'jm', displayName: '禁漫'),
    });
    expect(indexFile().existsSync(), isTrue);

    await SourceTypeIndex.clear();
    expect(SourceTypeIndex.lookup(3), isNull);
    expect(indexFile().existsSync(), isFalse);

    SourceTypeIndex.setDirectoryForTesting(root.path);
    await SourceTypeIndex.ensureLoaded();
    expect(SourceTypeIndex.lookup(3), isNull);
  });

  test('I12 内容版本号：加载 / 写入 / 清空都会自增（供注册表清缓存）', () async {
    final beforeLoad = SourceTypeIndex.revision;
    await SourceTypeIndex.ensureLoaded();
    final afterLoad = SourceTypeIndex.revision;
    expect(afterLoad, greaterThan(beforeLoad));

    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      4: const SourceTypeRecord(sourceKey: 'jm', displayName: '禁漫'),
    });
    final afterWrite = SourceTypeIndex.revision;
    expect(afterWrite, greaterThan(afterLoad));

    await SourceTypeIndex.clear();
    expect(SourceTypeIndex.revision, greaterThan(afterWrite));
  });

  test('I13 重复写入相同内容不产生新版本号（避免无意义落盘）', () async {
    const record = SourceTypeRecord(sourceKey: 'jm', displayName: '禁漫');
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{5: record});
    final revision = SourceTypeIndex.revision;

    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{5: record});
    expect(SourceTypeIndex.revision, revision);
  });
}
