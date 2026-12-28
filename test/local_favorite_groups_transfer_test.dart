/// 收藏分组的便携包格式、稳定映射与 durable 导入输入。
///
/// 这里测的都是**纯逻辑 + 真实文件**：
///
/// - 便携 JSON 的编码/解码与严格预校验（未知高版本、默认组缺失/多个、ID 重复、
///   名称 NOCASE 重复、token 悬空/与表名不一致）。
/// - 映射决策的五条规则（默认组固定、已有映射复用、同 ID 保本机名序、
///   异 ID 同名 `（导入）`、否则直接建组）。
/// - durable 输入仓库：同输入幂等、异输入冲突、原始字节与摘要、discard 清理、
///   以及"清单最后写"这条不变量。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/local_favorite_groups_transfer.dart';

FavoriteGroupPortableEntry _group(
  String id,
  String name,
  int order, {
  bool isDefault = false,
}) =>
    FavoriteGroupPortableEntry(
      groupId: id,
      displayName: name,
      groupOrder: order,
      isDefault: isDefault,
    );

FavoriteFolderPortableEntry _folder(
  String name,
  String groupId,
  int order,
) =>
    FavoriteFolderPortableEntry(
      folderName: name,
      entryToken: name,
      groupId: groupId,
      folderOrder: order,
    );

FavoriteGroupsPortableSnapshot _snapshot({
  List<FavoriteGroupPortableEntry>? groups,
  List<FavoriteFolderPortableEntry>? folders,
  String originId = 'origin-a',
  String? producedAt,
}) {
  return FavoriteGroupsPortableSnapshot(
    originId: originId,
    producedAt: producedAt,
    groups: groups ??
        <FavoriteGroupPortableEntry>[
          _group('g-default', '默认组', 0, isDefault: true),
        ],
    folders: folders ?? const <FavoriteFolderPortableEntry>[],
  );
}

FavoriteGroupLocalEntry _local(
  String id,
  String name,
  int order, {
  bool isDefault = false,
}) =>
    FavoriteGroupLocalEntry(
      groupId: id,
      displayName: name,
      groupOrder: order,
      isDefault: isDefault,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('便携格式 · 编解码往返', () {
    test('含空组、组序、夹序逐值往返', () {
      final original = _snapshot(
        groups: <FavoriteGroupPortableEntry>[
          _group('g-default', '默认组', 0, isDefault: true),
          _group('g-empty', '空组', 1),
          _group('g-second', '第二个组', 7),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _folder('百合', 'g-default', 0),
          _folder('短篇', 'g-default', 3),
          _folder('长篇', 'g-second', 0),
        ],
      );
      final decoded = FavoriteGroupsPortableSnapshot.decode(
        original.encode(),
        knownLegacyFolderNames: const <String>{'百合', '短篇', '长篇'},
      );
      expect(decoded.originId, 'origin-a');
      expect(decoded.formatVersion, kFavoriteGroupsPortableFormatVersion);
      expect(decoded.groups.map((g) => g.groupId).toList(),
          <String>['g-default', 'g-empty', 'g-second']);
      expect(decoded.groups.map((g) => g.groupOrder).toList(), <int>[0, 1, 7]);
      expect(decoded.groups.firstWhere((g) => g.isDefault).displayName, '默认组');
      expect(
          decoded.folders.map((f) => f.folderOrder).toList(), <int>[0, 3, 0]);
      expect(decoded.folders.map((f) => f.groupId).toList(),
          <String>['g-default', 'g-default', 'g-second']);
      // 再序列化一次应逐字节相同：往返不引入漂移。
      expect(decoded.encode(), original.encode());
    });

    test('组序必须是 int，不接受字符串', () {
      final json = _snapshot().toJson();
      (json['groups'] as List).first['group_order'] = '0';
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(
            Uint8List.fromList(utf8.encode(jsonEncode(json)))),
        throwsA(isA<FavoriteGroupsPortableException>()),
      );
    });

    test('默认组缺失、多个都拒绝', () {
      final missing = _snapshot(
        groups: <FavoriteGroupPortableEntry>[_group('g1', '组一', 0)],
      );
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(missing.encode()),
        throwsA(isA<FavoriteGroupsPortableException>()),
      );
      final two = _snapshot(
        groups: <FavoriteGroupPortableEntry>[
          _group('g1', '组一', 0, isDefault: true),
          _group('g2', '组二', 1, isDefault: true),
        ],
      );
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(two.encode()),
        throwsA(isA<FavoriteGroupsPortableException>()),
      );
    });

    test('未知高版本明确失败，不尽力猜字段', () {
      final json = _snapshot().toJson();
      json['format_version'] = kFavoriteGroupsPortableFormatVersion + 1;
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(
            Uint8List.fromList(utf8.encode(jsonEncode(json)))),
        throwsA(isA<FavoriteGroupsPortableException>()
            .having((e) => e.message, 'message', contains('高于'))),
      );
    });

    test('组 ID 重复、显示名 NOCASE 重复都拒绝', () {
      final dupId = _snapshot(
        groups: <FavoriteGroupPortableEntry>[
          _group('g1', '组一', 0, isDefault: true),
          _group('g1', '组二', 1),
        ],
      );
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(dupId.encode()),
        throwsA(isA<FavoriteGroupsPortableException>()),
      );
      final dupName = _snapshot(
        groups: <FavoriteGroupPortableEntry>[
          _group('g1', 'Default', 0, isDefault: true),
          _group('g2', 'default', 1),
        ],
      );
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(dupName.encode()),
        throwsA(isA<FavoriteGroupsPortableException>()),
      );
    });

    test('组名按 trim 加 ASCII NOCASE 校验，Ä 与 ä 互不冲突', () {
      final whitespaceDuplicate =
          _snapshot(groups: <FavoriteGroupPortableEntry>[
        _group('g-default', 'A', 0, isDefault: true),
        _group('g-other', ' A ', 1),
      ]);
      expect(
        () =>
            FavoriteGroupsPortableSnapshot.decode(whitespaceDuplicate.encode()),
        throwsA(isA<FavoriteGroupsPortableException>()),
      );
      final unicodeDistinct = _snapshot(groups: <FavoriteGroupPortableEntry>[
        _group('g-default', 'Ä', 0, isDefault: true),
        _group('g-other', 'ä', 1),
      ]);
      final parsed =
          FavoriteGroupsPortableSnapshot.decode(unicodeDistinct.encode());
      expect(
          parsed.groups.map((group) => group.displayName), <String>['Ä', 'ä']);
    });

    test('夹引用不存在的组、token 与表名不一致、token 悬空都拒绝', () {
      final badGroup = _snapshot(
        folders: <FavoriteFolderPortableEntry>[_folder('百合', 'g-missing', 0)],
      );
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(badGroup.encode(),
            knownLegacyFolderNames: const <String>{'百合'}),
        throwsA(isA<FavoriteGroupsPortableException>()),
      );

      final tokenMismatch = _snapshot(
        folders: const <FavoriteFolderPortableEntry>[
          FavoriteFolderPortableEntry(
            folderName: '百合',
            entryToken: '百合_v2',
            groupId: 'g-default',
            folderOrder: 0,
          ),
        ],
      );
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(tokenMismatch.encode(),
            knownLegacyFolderNames: const <String>{'百合'}),
        throwsA(isA<FavoriteGroupsPortableException>()),
      );

      final dangling = _snapshot(
        folders: <FavoriteFolderPortableEntry>[_folder('百合', 'g-default', 0)],
      );
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(dangling.encode(),
            knownLegacyFolderNames: const <String>{'短篇'}),
        throwsA(isA<FavoriteGroupsPortableException>()
            .having((e) => e.message, 'message', contains('source token 悬空'))),
      );
    });

    test('损坏 JSON 与超上限都明确失败', () {
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(
            Uint8List.fromList(utf8.encode('{not json'))),
        throwsA(isA<FavoriteGroupsPortableException>()),
      );
      final huge = Uint8List(kFavoriteGroupsPortableMaxBytes + 1);
      expect(
        () => FavoriteGroupsPortableSnapshot.decode(huge),
        throwsA(isA<FavoriteGroupsPortableException>()
            .having((e) => e.message, 'message', contains('超过上限'))),
      );
    });

    test('包内不含绝对路径与 journal 字段', () {
      final json = _snapshot().toJson();
      expect(json.keys, isNot(contains('journal')));
      expect(json.keys, isNot(contains('root')));
      expect(jsonEncode(json).contains(':\\'), isFalse);
      expect(jsonEncode(json).contains('/home/'), isFalse);
    });
  });

  group('映射决策', () {
    test('默认组永远映射到本机默认组，即使包内 ID 不同', () {
      final plan = planFavoriteGroupMappings(
        snapshot: _snapshot(
          groups: <FavoriteGroupPortableEntry>[
            _group('pkg-default', '我的默认', 0, isDefault: true),
          ],
        ),
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
        ],
        localDefaultGroupId: 'default',
      );
      expect(plan.defaultGroupId, 'default');
      final mapping = plan.mappingFor('pkg-default')!;
      expect(mapping.targetGroupId, 'default');
      expect(mapping.targetDisplayName, '默认组');
      expect(mapping.created, isFalse);
      expect(plan.adoptPackageDefaultNameOrder, isFalse);
    });

    test('全新空目标才采用包内默认名与序', () {
      final plan = planFavoriteGroupMappings(
        snapshot: _snapshot(
          groups: <FavoriteGroupPortableEntry>[
            _group('pkg-default', '我的默认', 5, isDefault: true),
          ],
        ),
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
        ],
        localDefaultGroupId: 'default',
        targetIsFreshEmpty: true,
      );
      final mapping = plan.mappingFor('pkg-default')!;
      expect(mapping.targetDisplayName, '我的默认');
      expect(mapping.targetGroupOrder, 5);
      expect(mapping.adoptedPackageNameOrder, isTrue);
      expect(plan.adoptPackageDefaultNameOrder, isTrue);
    });

    test(
        'fresh-empty roundtrip preserves package order around the default group',
        () {
      final snapshot = _snapshot(
        groups: <FavoriteGroupPortableEntry>[
          _group('g-first', '首组', 0),
          _group('g-default', '包内默认', 5, isDefault: true),
          _group('g-empty', '空组', 7),
          _group('g-last', '末组', 9),
        ],
      );
      final plan = planFavoriteGroupMappings(
        snapshot: snapshot,
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
        ],
        localDefaultGroupId: 'default',
        targetIsFreshEmpty: true,
      );

      expect(plan.mappingFor('g-default')!.targetGroupOrder, 5);
      expect(plan.mappingFor('g-first')!.targetGroupOrder, 0);
      expect(plan.mappingFor('g-empty')!.targetGroupOrder, 7);
      expect(plan.mappingFor('g-last')!.targetGroupOrder, 9);
      expect(
        plan.mappings.map((mapping) => mapping.targetGroupOrder).toList(),
        <int>[5, 0, 7, 9],
        reason:
            'fresh target must use package order values, not append after default',
      );
    });

    test('同 ID 视同一组，保本机名与序并记录名称差异', () {
      final plan = planFavoriteGroupMappings(
        snapshot: _snapshot(
          groups: <FavoriteGroupPortableEntry>[
            _group('g-default', '默认组', 0, isDefault: true),
            _group('g-x', '包内名', 9),
          ],
        ),
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
          _local('g-x', '本机名', 3),
        ],
        localDefaultGroupId: 'default',
      );
      final mapping = plan.mappingFor('g-x')!;
      expect(mapping.targetGroupId, 'g-x');
      expect(mapping.targetDisplayName, '本机名');
      expect(mapping.targetGroupOrder, 3);
      expect(mapping.created, isFalse);
      expect(plan.anomalies.single, contains('保留本机名称'));
    });

    test('不同 ID 同名生成唯一「导入」名与一次性 ID，且不撞已有编号', () {
      final generated = <String>['grp-i-0001', 'grp-i-0002'];
      var index = 0;
      final plan = planFavoriteGroupMappings(
        snapshot: _snapshot(
          groups: <FavoriteGroupPortableEntry>[
            _group('g-default', '默认组', 0, isDefault: true),
            _group('pkg-1', '百合', 1),
            _group('pkg-2', '百合', 2),
          ],
        ),
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
          _local('local-1', '百合', 1),
          _local('local-2', '百合（导入）', 2),
        ],
        localDefaultGroupId: 'default',
        idGenerator: () => generated[index++],
      );
      final first = plan.mappingFor('pkg-1')!;
      final second = plan.mappingFor('pkg-2')!;
      expect(first.targetDisplayName, '百合（导入2）');
      expect(second.targetDisplayName, '百合（导入3）');
      expect(first.targetGroupId, 'grp-i-0001');
      expect(second.targetGroupId, 'grp-i-0002');
      expect(first.created, isTrue);
      // 夹名全局唯一：两个组名不能被压成同一个。
      expect(
        <String>{first.targetDisplayName, second.targetDisplayName}.length,
        2,
      );
    });

    test('已有映射优先复用，不因包内改名认成新身份', () {
      final plan = planFavoriteGroupMappings(
        snapshot: _snapshot(
          groups: <FavoriteGroupPortableEntry>[
            _group('g-default', '默认组', 0, isDefault: true),
            _group('pkg-1', '包内新名', 1),
          ],
        ),
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
          _local('local-9', '本机旧名', 4),
        ],
        localDefaultGroupId: 'default',
        existingMappings: const <String, String>{'pkg-1': 'local-9'},
      );
      final mapping = plan.mappingFor('pkg-1')!;
      expect(mapping.targetGroupId, 'local-9');
      expect(mapping.targetDisplayName, '本机旧名');
      expect(mapping.targetGroupOrder, 4);
      expect(mapping.reusedExistingMapping, isTrue);
      expect(mapping.created, isFalse);
      expect(plan.anomalies, isEmpty);
    });

    test('无冲突的新组直接沿用包内 ID/名/序，追加而非插队', () {
      final plan = planFavoriteGroupMappings(
        snapshot: _snapshot(
          groups: <FavoriteGroupPortableEntry>[
            _group('g-default', '默认组', 0, isDefault: true),
            _group('pkg-1', '新组', 40),
          ],
        ),
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
          _local('local-1', '已有组', 6),
        ],
        localDefaultGroupId: 'default',
      );
      final mapping = plan.mappingFor('pkg-1')!;
      expect(mapping.targetGroupId, 'pkg-1');
      expect(mapping.targetDisplayName, '新组');
      // 追加在本机最大值之后，保持现有组的相对序不变。
      expect(mapping.targetGroupOrder, 7);
      expect(mapping.created, isTrue);
    });

    test('重名判定对大小写与全角空白不敏感的那一侧与本机一致', () {
      final generated = <String>['grp-i-0001'];
      var index = 0;
      final plan = planFavoriteGroupMappings(
        snapshot: _snapshot(
          groups: <FavoriteGroupPortableEntry>[
            _group('g-default', '默认组', 0, isDefault: true),
            _group('pkg-1', 'ABC', 1),
          ],
        ),
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
          _local('local-1', 'abc', 1),
        ],
        localDefaultGroupId: 'default',
        idGenerator: () => generated[index++],
      );
      final mapping = plan.mappingFor('pkg-1')!;
      expect(mapping.targetDisplayName, 'ABC（导入）');
    });

    test('导入别名按本机 trim 加 ASCII NOCASE，Unicode 名保持不同', () {
      final plan = planFavoriteGroupMappings(
        snapshot: _snapshot(groups: <FavoriteGroupPortableEntry>[
          _group('g-default', '默认组', 0, isDefault: true),
          _group('pkg-a', ' A ', 1),
          _group('pkg-unicode', 'ä', 2),
        ]),
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
          _local('local-a', 'a', 1),
          _local('local-unicode', 'Ä', 2),
        ],
        localDefaultGroupId: 'default',
        idGenerator: () => 'imported-a',
      );
      expect(plan.mappingFor('pkg-a')!.targetDisplayName, 'A（导入）');
      expect(plan.mappingFor('pkg-unicode')!.targetDisplayName, 'ä');
      expect(plan.mappingFor('pkg-unicode')!.targetGroupId, 'pkg-unicode');
    });

    test('source_group_id 缺失时（包内默认组）也能取到映射', () {
      final plan = planFavoriteGroupMappings(
        snapshot: _snapshot(),
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
        ],
        localDefaultGroupId: 'default',
      );
      expect(plan.mappings.length, 1);
      expect(plan.mappingFor('g-default'), isNotNull);
    });
  });

  group('durable 导入输入', () {
    late Directory workspace;
    late FavoriteGroupsImportInputStore store;

    setUp(() async {
      workspace = await Directory.systemTemp.createTemp('pk_groups_inputs_');
      store = FavoriteGroupsImportInputStore(
          p.join(workspace.path, 'user_data_import'));
    });

    tearDown(() async {
      try {
        await workspace.delete(recursive: true);
      } catch (_) {}
    });

    FavoriteGroupsImportInputs inputs({
      String opId = 'op-1',
      FavoriteGroupsPortableSnapshot? snapshot,
    }) =>
        FavoriteGroupsImportInputs(
          opId: opId,
          targetRootPath: p.join(workspace.path, 'data'),
          targetLegacyDatabasePath:
              p.join(workspace.path, 'data', 'local_favorite.db'),
          snapshot: snapshot ??
              _snapshot(
                groups: <FavoriteGroupPortableEntry>[
                  _group('g-default', '默认组', 0, isDefault: true),
                  _group('g-empty', '空组', 1),
                ],
                folders: <FavoriteFolderPortableEntry>[
                  _folder('百合', 'g-default', 0),
                ],
              ),
          createdAtIso: '2026-11-11T00:00:00.000',
        );

    for (final failurePoint in <(String, String)>[
      ('groups.json', 'afterOpen'),
      ('manifest', 'beforePublish'),
      ('legacy.db', 'beforeFlush'),
    ]) {
      test('prepare ${failurePoint.$1}/${failurePoint.$2} 失败只清理本次新 op',
          () async {
        await store.prepare(inputs(opId: 'op-existing'),
            legacyDatabaseBytes: Uint8List.fromList(<int>[8, 9]));
        final existingManifest =
            await File(store.inputPath('op-existing')).readAsBytes();
        var faultReached = false;
        final faultyStore = FavoriteGroupsImportInputStore(
          store.directoryPath,
          debugIoHook: (path, point) async {
            final name = p.basename(path);
            final isTarget = failurePoint.$1 == 'manifest'
                ? name == 'op-1.json'
                : name == 'op-1.${failurePoint.$1}';
            if (isTarget && point == failurePoint.$2) {
              faultReached = true;
              if (failurePoint.$1 != 'legacy.db') {
                expect(File(store.legacyCopyPath('op-1')).existsSync(), isTrue,
                    reason: '故障必须发生在首副本已实际写入之后');
              }
              throw FileSystemException('injected ${failurePoint.$2}', path);
            }
          },
        );
        await expectLater(
          faultyStore.prepare(inputs(),
              legacyDatabaseBytes: Uint8List.fromList(<int>[1, 2, 3])),
          throwsA(isA<FileSystemException>()),
        );
        expect(faultReached, isTrue);
        expect(await File(store.inputPath('op-existing')).readAsBytes(),
            existingManifest);
        expect(
            (await store.read('op-existing'))!.packageLegacyBytes, <int>[8, 9]);
        expect(
            Directory(store.directoryPath)
                .listSync()
                .map((entity) => p.basename(entity.path))
                .where((name) => name.startsWith('op-1.')),
            isEmpty);
      });
    }

    test('未发布输入清理失败持久留证，之后只清理即可收敛', () async {
      var injectFailures = true;
      final faultyStore = FavoriteGroupsImportInputStore(
        store.directoryPath,
        debugIoHook: (path, point) async {
          if (!injectFailures) return;
          if (path == store.groupsCopyPath('op-1') && point == 'afterOpen') {
            throw FileSystemException('second copy failed', path);
          }
          if (path == store.legacyCopyPath('op-1') && point == 'beforeDelete') {
            throw FileSystemException('cleanup blocked', path);
          }
        },
      );
      await expectLater(
        faultyStore.prepare(inputs(),
            legacyDatabaseBytes: Uint8List.fromList(<int>[1, 2, 3])),
        throwsA(isA<FavoriteGroupsImportException>()),
      );
      expect(File(store.inputPath('op-1')).existsSync(), isFalse);
      final evidence = File(store.unpublishedCleanupPath('op-1'));
      expect(evidence.existsSync(), isTrue);
      expect(await store.listInputs(), isEmpty,
          reason: '资源清理证据不应被当成可重放导入 manifest');
      await expectLater(
          store.read('op-1'), throwsA(isA<FavoriteGroupsImportException>()));
      injectFailures = false;
      await faultyStore.discard('op-1');
      expect(Directory(store.directoryPath).listSync(), isEmpty);
    });

    test('writePlan flush 失败保留已发布 manifest 与所有输入', () async {
      await store.prepare(inputs(),
          legacyDatabaseBytes: Uint8List.fromList(<int>[5]));
      final before = await File(store.inputPath('op-1')).readAsBytes();
      final faultyStore = FavoriteGroupsImportInputStore(store.directoryPath,
          debugIoHook: (path, point) async {
        if (path == store.inputPath('op-1') && point == 'beforeFlush') {
          throw FileSystemException('manifest flush failed', path);
        }
      });
      final plan = planFavoriteGroupMappings(
        snapshot: inputs().snapshot,
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
        ],
        localDefaultGroupId: 'default',
      );
      await expectLater(faultyStore.writePlan('op-1', plan),
          throwsA(isA<FileSystemException>()));
      expect(await File(store.inputPath('op-1')).readAsBytes(), before);
      expect((await store.read('op-1'))!.packageLegacyBytes, <int>[5]);
      expect(File('${store.inputPath('op-1')}.staging').existsSync(), isFalse);
    });

    test('写入后可逐字节读回原始输入并验证摘要', () async {
      final legacyBytes = Uint8List.fromList(List<int>.generate(64, (i) => i));
      final groupsBytes = Uint8List.fromList(
          utf8.encode('  ${jsonEncode(inputs().snapshot.toJson())}\n'));
      await store.prepare(
        inputs(),
        legacyDatabaseBytes: legacyBytes,
        portableGroupsBytes: groupsBytes,
      );

      final read = await store.read('op-1');
      expect(read, isNotNull);
      expect(read!.packageLegacyBytes, legacyBytes);
      expect(read.portableGroupsBytes, groupsBytes);
      expect(read.legacyDatabaseSha256, sha256.convert(legacyBytes).toString());
      expect(read.groupsSnapshotSha256, sha256.convert(groupsBytes).toString());
      expect(read.snapshot.groups.length, 2);
      expect(read.snapshot.folders.single.folderOrder, 0);
      expect(read.targetRootPath,
          p.normalize(p.absolute(inputs().targetRootPath)));
      expect(
          await File(store.groupsCopyPath('op-1')).readAsBytes(), groupsBytes);
    });

    test('旧无摘要 pending 与缺失或篡改副本均不可验证', () async {
      await store.prepare(
        inputs(),
        legacyDatabaseBytes: Uint8List.fromList(<int>[1, 2, 3]),
      );
      final manifest = File(store.inputPath('op-1'));
      final json = jsonDecode(await manifest.readAsString()) as Map;
      json.remove('legacy_sha256');
      json.remove('groups_sha256');
      await manifest.writeAsString(jsonEncode(json));
      await expectLater(
        store.read('op-1'),
        throwsA(isA<FavoriteGroupsImportException>()),
        reason: '旧 pending 缺少内容证据时不能伪造可验证摘要',
      );

      await store.discard('op-1');
      await store.prepare(
        inputs(),
        legacyDatabaseBytes: Uint8List.fromList(<int>[1, 2, 3]),
      );
      await File(store.groupsCopyPath('op-1')).writeAsBytes(<int>[9, 9]);
      await expectLater(
        store.read('op-1'),
        throwsA(isA<FavoriteGroupsImportException>()),
      );
      await File(store.groupsCopyPath('op-1')).delete();
      await expectLater(
        store.read('op-1'),
        throwsA(isA<FavoriteGroupsImportException>()),
        reason: '清单存在但组快照副本缺失不能视为成功',
      );
    });

    test('writePlan 不改变不可变输入摘要与副本', () async {
      final legacyBytes = Uint8List.fromList(<int>[7, 8]);
      final candidate = inputs(
          snapshot: _snapshot(
        producedAt: '2026-11-11T14:00:00+08:00',
      ));
      final groupsBytes = candidate.snapshot.encode();
      await store.prepare(
        candidate,
        legacyDatabaseBytes: legacyBytes,
        portableGroupsBytes: groupsBytes,
      );
      final before = await store.read('op-1');
      final plan = planFavoriteGroupMappings(
        snapshot: inputs().snapshot,
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
        ],
        localDefaultGroupId: 'default',
      );
      await store.writePlan('op-1', plan);
      final after = await store.read('op-1');
      expect(after!.legacyDatabaseSha256, before!.legacyDatabaseSha256);
      expect(after.groupsSnapshotSha256, before.groupsSnapshotSha256);
      expect(after.packageLegacyBytes, legacyBytes);
      expect(after.portableGroupsBytes, groupsBytes);
      expect(after.snapshot.producedAt, candidate.snapshot.producedAt);
      expect(after.plan, isNotNull);
    });

    test('清单最后写：只有清单在，两份副本必然已在', () async {
      final bytes = Uint8List.fromList(<int>[1, 2, 3]);
      await store.prepare(inputs(), legacyDatabaseBytes: bytes);

      expect(File(store.inputPath('op-1')).existsSync(), isTrue);
      expect(File(store.legacyCopyPath('op-1')).existsSync(), isTrue);
      expect(File(store.groupsCopyPath('op-1')).existsSync(), isTrue);

      // 删掉清单后 listInputs 不应再报这个 op（副本残留不算"输入完整"）。
      File(store.inputPath('op-1')).deleteSync();
      expect(await store.listInputs(), isEmpty);
    });

    test('同一 op 完全相同的输入幂等，异字节明确冲突且不覆盖', () async {
      final original = Uint8List.fromList(<int>[1]);
      await store.prepare(inputs(), legacyDatabaseBytes: original);
      await store.prepare(inputs(),
          legacyDatabaseBytes: Uint8List.fromList(<int>[1]));

      await expectLater(
        store.prepare(inputs(),
            legacyDatabaseBytes: Uint8List.fromList(<int>[2, 3])),
        throwsA(isA<FavoriteGroupsImportException>()),
      );
      final read = await store.read('op-1');
      expect(read!.packageLegacyBytes, original);
      expect(await File(store.legacyCopyPath('op-1')).readAsBytes(), original);
      final files = Directory(p.join(workspace.path, 'user_data_import'))
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .toList();
      expect(files.where((f) => f.endsWith('.staging')), isEmpty);
      expect(files.length, 3);
    });

    test('同一 op 目标冲突不触碰既有副本', () async {
      final original = Uint8List.fromList(<int>[4, 5]);
      await store.prepare(inputs(), legacyDatabaseBytes: original);
      final alternateRoot = p.join(workspace.path, 'other-data');
      final conflicting = FavoriteGroupsImportInputs(
        opId: 'op-1',
        targetRootPath: alternateRoot,
        targetLegacyDatabasePath: p.join(alternateRoot, 'local_favorite.db'),
        snapshot: inputs().snapshot,
        createdAtIso: inputs().createdAtIso,
      );

      await expectLater(
        store.prepare(conflicting, legacyDatabaseBytes: original),
        throwsA(isA<FavoriteGroupsImportException>()),
      );
      expect(await File(store.legacyCopyPath('op-1')).readAsBytes(), original);
      expect((await store.read('op-1'))!.targetRootPath,
          p.normalize(p.absolute(inputs().targetRootPath)));
    });

    test('同一 op 更换 snapshot 明确冲突并保留原副本', () async {
      final bytes = Uint8List.fromList(<int>[3]);
      await store.prepare(inputs(), legacyDatabaseBytes: bytes);
      final before = await File(store.groupsCopyPath('op-1')).readAsBytes();
      final changed = inputs(snapshot: _snapshot(originId: 'different-origin'));
      await expectLater(
        store.prepare(changed, legacyDatabaseBytes: bytes),
        throwsA(isA<FavoriteGroupsImportException>()),
      );
      expect(await File(store.groupsCopyPath('op-1')).readAsBytes(), before);
    });

    test('manifest op 与目标必须匹配请求及固定库归属', () async {
      await store.prepare(inputs(),
          legacyDatabaseBytes: Uint8List.fromList(<int>[3]));
      final manifest = File(store.inputPath('op-1'));
      final original = jsonDecode(await manifest.readAsString()) as Map;
      for (final patch in <Map<String, Object?>>[
        <String, Object?>{'op_id': 'another-op'},
        <String, Object?>{
          'target_legacy_db': p.join(workspace.path, 'other.db')
        },
        <String, Object?>{'origin_id': 'changed-without-changing-copy'},
      ]) {
        await manifest.writeAsString(jsonEncode(<Object?, Object?>{
          ...original,
          ...patch,
        }));
        await expectLater(
          store.read('op-1'),
          throwsA(isA<FavoriteGroupsImportException>()),
        );
      }
      await manifest.writeAsString(jsonEncode(original));
      await expectLater(
        store.read('op-1',
            expectedTargetRootPath: p.join(workspace.path, 'other')),
        throwsA(isA<FavoriteGroupsImportException>()),
      );
    });

    test('删除故障留下的自有残留：同一 op 解除故障后可继续 prepare', () async {
      var blockCleanup = true;
      final faultyStore = FavoriteGroupsImportInputStore(
        store.directoryPath,
        debugIoHook: (path, point) async {
          if (!blockCleanup) return;
          if (path == store.groupsCopyPath('op-1') && point == 'afterOpen') {
            throw FileSystemException('second copy failed', path);
          }
          if (path == store.legacyCopyPath('op-1') && point == 'beforeDelete') {
            throw FileSystemException('cleanup blocked', path);
          }
        },
      );
      await expectLater(
        faultyStore.prepare(inputs(),
            legacyDatabaseBytes: Uint8List.fromList(<int>[1, 2, 3])),
        throwsA(isA<FavoriteGroupsImportException>()),
      );
      expect(File(store.unpublishedCleanupPath('op-1')).existsSync(), isTrue);
      expect(File(store.legacyCopyPath('op-1')).existsSync(), isTrue,
          reason: '删除失败必须真的留下文件，凭据才有意义');

      // 故障解除后同一 op 重试：凭据列出的自有残留先被回收，随后正常 prepare。
      blockCleanup = false;
      final prepared = await store.prepare(inputs(),
          legacyDatabaseBytes: Uint8List.fromList(<int>[1, 2, 3]));
      expect(prepared.opId, 'op-1');
      expect(File(store.unpublishedCleanupPath('op-1')).existsSync(), isFalse);
      expect(File(store.inputPath('op-1')).existsSync(), isTrue);
      expect((await store.read('op-1'))!.packageLegacyBytes, <int>[1, 2, 3]);
      expect(
        Directory(store.directoryPath)
            .listSync()
            .map((entity) => p.basename(entity.path))
            .where((name) => name.endsWith('.staging')),
        isEmpty,
      );
    });

    test('清理凭据含外来文件名时拒绝并保持文件原样', () async {
      final evidence = File(store.unpublishedCleanupPath('op-1'));
      await Directory(store.directoryPath).create(recursive: true);
      await evidence.writeAsString(jsonEncode(<String, Object?>{
        'kind': 'unpublished_favorite_group_inputs',
        'op_id': 'op-1',
        'paths': <String>['someone-else.db'],
      }));
      final foreign = File(p.join(store.directoryPath, 'someone-else.db'));
      await foreign.writeAsBytes(<int>[9, 9, 9]);

      await expectLater(
        store.prepare(inputs(),
            legacyDatabaseBytes: Uint8List.fromList(<int>[1, 2, 3])),
        throwsA(isA<FavoriteGroupsImportException>()),
      );
      expect(await foreign.readAsBytes(), <int>[9, 9, 9],
          reason: '凭据只证明本 op 的文件，未列出的外来文件不得被删');
      expect(File(store.unpublishedCleanupPath('op-1')).existsSync(), isTrue,
          reason: '非法凭据不能被静默吞掉');
      await expectLater(
        store.read('op-1'),
        throwsA(isA<FavoriteGroupsImportException>()),
      );
    });

    test('manifest 已删只剩清理凭据时 discard 仍可收尾', () async {
      await Directory(store.directoryPath).create(recursive: true);
      final legacy = File(store.legacyCopyPath('op-1'));
      await legacy.writeAsBytes(<int>[1, 2]);
      await File(store.unpublishedCleanupPath('op-1')).writeAsString(
        jsonEncode(<String, Object?>{
          'kind': 'unpublished_favorite_group_inputs',
          'op_id': 'op-1',
          'paths': <String>[
            p.basename(store.legacyCopyPath('op-1')),
            '${p.basename(store.legacyCopyPath('op-1'))}.staging',
          ],
        }),
      );
      await expectLater(
        store.read('op-1'),
        throwsA(isA<FavoriteGroupsImportException>()),
        reason: '只剩清理凭据时不能当"没有这个 op"静默返回',
      );
      await store.discard('op-1');
      expect(Directory(store.directoryPath).listSync(), isEmpty);
      // 收尾可重复调用。
      await store.discard('op-1');
      expect(await store.read('op-1'), isNull);
    });

    test('只留清理凭据时 read 明确指路而不是当成可重放输入', () async {
      await store.prepare(inputs(),
          legacyDatabaseBytes: Uint8List.fromList(<int>[4]));
      final manifest = File(store.inputPath('op-1'));
      await manifest.delete();
      await File(store.unpublishedCleanupPath('op-1')).writeAsString(
        jsonEncode(<String, Object?>{
          'kind': 'unpublished_favorite_group_inputs',
          'op_id': 'op-1',
          'paths': <String>[],
        }),
      );
      await expectLater(
        store.read('op-1'),
        throwsA(isA<FavoriteGroupsImportException>()
            .having((error) => error.message, 'message', contains('discard'))),
      );
      await store.discard('op-1');
      expect(Directory(store.directoryPath).listSync(), isEmpty);
    });

    test('discard 失败抛错并保留 manifest，修复后可重试清理', () async {
      await store.prepare(inputs(),
          legacyDatabaseBytes: Uint8List.fromList(<int>[3]));
      final blockedPath = store.legacyCopyPath('op-1');
      await File(blockedPath).delete();
      await Directory(blockedPath).create();
      await expectLater(
          store.discard('op-1'), throwsA(isA<FileSystemException>()));
      expect(File(store.inputPath('op-1')).existsSync(), isTrue,
          reason: '删除失败不得先丢 manifest，调用方还需保索引重试');
      await Directory(blockedPath).delete();
      await store.discard('op-1');
      expect(File(store.inputPath('op-1')).existsSync(), isFalse);
    });

    test('回写 plan 后重放读到的映射与首次一致', () async {
      await store.prepare(inputs(),
          legacyDatabaseBytes: Uint8List.fromList(<int>[9]));
      final plan = planFavoriteGroupMappings(
        snapshot: inputs().snapshot,
        localGroups: <FavoriteGroupLocalEntry>[
          _local('default', '默认组', 0, isDefault: true),
        ],
        localDefaultGroupId: 'default',
        idGenerator: () => 'grp-i-0001',
      );
      await store.writePlan('op-1', plan);

      final read = await store.read('op-1');
      expect(read!.plan, isNotNull);
      expect(read.plan!.mappings.length, plan.mappings.length);
      expect(read.plan!.mappingFor('g-empty')!.targetGroupId,
          plan.mappingFor('g-empty')!.targetGroupId);
      expect(read.plan!.mappingFor('g-empty')!.targetDisplayName,
          plan.mappingFor('g-empty')!.targetDisplayName);
      // 未被决策的输入读回来 plan 为 null，不伪造。
      await store.prepare(inputs(opId: 'op-2'),
          legacyDatabaseBytes: Uint8List.fromList(<int>[1]));
      expect((await store.read('op-2'))!.plan, isNull);
    });

    test('discard 清掉清单与副本', () async {
      await store.prepare(inputs(),
          legacyDatabaseBytes: Uint8List.fromList(<int>[1]));
      await store.discard('op-1');
      expect(File(store.inputPath('op-1')).existsSync(), isFalse);
      expect(File(store.legacyCopyPath('op-1')).existsSync(), isFalse);
      expect(File(store.groupsCopyPath('op-1')).existsSync(), isFalse);
      expect(await store.read('op-1'), isNull);
    });

    test('listInputs 按创建时间排序且跳过组快照副本', () async {
      await store.prepare(
        FavoriteGroupsImportInputs(
          opId: 'op-b',
          targetRootPath: '/data',
          targetLegacyDatabasePath: '/data/local_favorite.db',
          snapshot: _snapshot(),
          createdAtIso: '2026-11-11T00:00:02.000',
        ),
        legacyDatabaseBytes: Uint8List.fromList(<int>[1]),
      );
      await store.prepare(
        FavoriteGroupsImportInputs(
          opId: 'op-a',
          targetRootPath: '/data',
          targetLegacyDatabasePath: '/data/local_favorite.db',
          snapshot: _snapshot(),
          createdAtIso: '2026-11-11T00:00:01.000',
        ),
        legacyDatabaseBytes: Uint8List.fromList(<int>[1]),
      );
      final list = await store.listInputs();
      expect(list.map((e) => e.opId).toList(), <String>['op-a', 'op-b']);
    });

    test('清单损坏时 read 与 listInputs 均明确失败', () async {
      await store.prepare(inputs(),
          legacyDatabaseBytes: Uint8List.fromList(<int>[1]));
      await File(store.inputPath('op-1')).writeAsString('{broken');
      await expectLater(
        store.read('op-1'),
        throwsA(isA<FavoriteGroupsImportException>()),
      );
      await expectLater(
        store.listInputs(),
        throwsA(isA<FavoriteGroupsImportException>()),
        reason: '不可验证输入不能被整体查询静默省略',
      );
    });
  });
}
