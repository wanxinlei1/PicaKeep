/// `ComicSourceTypeRegistry` 接入持久化索引（`SourceTypeIndex`）后的四级反查
/// 契约测试。
///
/// 覆盖用户提的两个真问题里「源卸载后仍能显示源名 / 反查回 key」这一条：
/// `type` 是 `key.hashCode`、不可逆；已装源反查只在源安装时有效，索引是卸载后
/// 唯一的依据。
///
/// 全部用例用 `SourceTypeIndex.setDirectoryForTesting` 指到临时目录，
/// 不依赖 `App.dataPath`；`JsSources.installedSourceNames` 在测试里天然为空，
/// 正好模拟「源已卸载」。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/source_type_index.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pk_registry_index_');
    SourceTypeIndex.setDirectoryForTesting(root.path);
    ComicSourceTypeRegistry.invalidateCaches();
  });

  tearDown(() {
    SourceTypeIndex.resetForTesting();
    ComicSourceTypeRegistry.invalidateCaches();
    try {
      if (root.existsSync()) root.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 偶发句柄延迟释放；残留交给系统临时目录清理。
    }
  });

  test('R1 源未安装：sourceKeyOf 经索引拿到裸 key，displayNameOf 拿到真名', () async {
    final type = 'custom_wnacg'.hashCode;
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      type: const SourceTypeRecord(sourceKey: 'wnacg', displayName: '紳士漫畫'),
    });

    expect(
      ComicSourceTypeRegistry.sourceKeyOf(SourceTypeDomain.favorite, type),
      'wnacg',
    );
    expect(
      ComicSourceTypeRegistry.displayNameOf(SourceTypeDomain.favorite, type),
      '紳士漫畫',
      reason: '源卸载后必须仍显示导入时记下的源名，而不是哈希数字',
    );
  });

  test('R2 同一 type 在历史侧也能反查（自定义源哈希与 domain 无关）', () async {
    final type = 'custom_wnacg'.hashCode;
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      type: const SourceTypeRecord(sourceKey: 'wnacg', displayName: '紳士漫畫'),
    });

    expect(
      ComicSourceTypeRegistry.sourceKeyOf(SourceTypeDomain.history, type),
      'wnacg',
    );
    expect(
      ComicSourceTypeRegistry.displayNameOf(SourceTypeDomain.history, type),
      '紳士漫畫',
    );
  });

  test('R3 枚举/裸 key 哈希形态也能反查（用户实测的 823512256）', () async {
    // `storageTypeOf` 对「已装源」的收藏会归一成裸 key 的哈希，用户看到的
    // 823512256 就是 `'wnacg'.hashCode`。导入层会把这个形态也登记进索引。
    final bareHash = 'wnacg'.hashCode;
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      bareHash: const SourceTypeRecord(sourceKey: 'wnacg', displayName: '紳士漫畫'),
    });

    expect(
      ComicSourceTypeRegistry.sourceKeyOf(SourceTypeDomain.favorite, bareHash),
      'wnacg',
    );
    expect(
      ComicSourceTypeRegistry.displayNameOf(
          SourceTypeDomain.favorite, bareHash),
      '紳士漫畫',
    );
  });

  test('R4 索引里完全查不到：显示「未知来源(#type)」而不是裸数字', () {
    const rawType = 823512256;
    expect(
      ComicSourceTypeRegistry.sourceKeyOf(SourceTypeDomain.favorite, rawType),
      isNull,
    );
    expect(
      ComicSourceTypeRegistry.displayNameOf(SourceTypeDomain.favorite, rawType),
      '未知来源(#$rawType)',
    );
  });

  test('R5 落库归一（storageTypeOf）不查索引：结果与没有索引时一致', () async {
    final customHash = 'custom_wnacg'.hashCode;
    expect(
      ComicSourceTypeRegistry.storageTypeOf(
        SourceTypeDomain.favorite,
        customHash,
      ),
      customHash,
      reason: '索引不得参与落库归一；这是「不改变既有数据形态」的硬约束',
    );

    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      customHash: const SourceTypeRecord(
        sourceKey: 'wnacg',
        displayName: '紳士漫畫',
      ),
    });
    expect(
      ComicSourceTypeRegistry.storageTypeOf(
        SourceTypeDomain.favorite,
        customHash,
      ),
      customHash,
      reason: '登记索引后落库形态也不能被改写',
    );

    // 未知大数（来源识别失败的行）同样原样保留。
    const unknownRaw = 123456789;
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      unknownRaw: const SourceTypeRecord(
        sourceKey: 'whatever',
        displayName: 'x',
      ),
    });
    expect(
      ComicSourceTypeRegistry.storageTypeOf(
        SourceTypeDomain.favorite,
        unknownRaw,
      ),
      unknownRaw,
    );
  });

  test('R6 内置枚举值不受索引影响（防索引把内置源误判成自定义源）', () async {
    // 直接写盘模拟「索引文件里混进内置枚举同号记录」。
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      2: const SourceTypeRecord(sourceKey: 'fake_source', displayName: '假源'),
    });

    // 内置名优先，且 sourceKeyOf 的契约本来就不返回内置源的 key。
    expect(
      ComicSourceTypeRegistry.displayNameOf(SourceTypeDomain.favorite, 2),
      '禁漫',
    );
    expect(
      ComicSourceTypeRegistry.sourceKeyOf(SourceTypeDomain.favorite, 2),
      isNull,
    );
    expect(
      ComicSourceTypeRegistry.storageTypeOf(SourceTypeDomain.favorite, 2),
      2,
    );
  });

  test('R7 加载前缓存了数字名，索引写入后显示名立即更新（缓存失效）', () async {
    final type = 'custom_wnacg'.hashCode;
    expect(
      ComicSourceTypeRegistry.displayNameOf(SourceTypeDomain.favorite, type),
      '未知来源(#$type)',
      reason: '索引还没记录时先退化成友好文案',
    );

    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      type: const SourceTypeRecord(sourceKey: 'wnacg', displayName: '紳士漫畫'),
    });

    expect(
      ComicSourceTypeRegistry.displayNameOf(SourceTypeDomain.favorite, type),
      '紳士漫畫',
      reason: '索引版本号变化必须让旧缓存作废，否则数字名会留到进程重启',
    );
  });

  test('R8 索引登记裸 key 后，同一源的不同落库形态可判为同源', () async {
    final bareHash = 'wnacg'.hashCode;
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      bareHash: const SourceTypeRecord(sourceKey: 'wnacg', displayName: '紳士漫畫'),
    });

    final equivalents = ComicSourceTypeRegistry.equivalentTypesOf(
      SourceTypeDomain.favorite,
      bareHash,
    );
    expect(
      equivalents,
      contains('custom_wnacg'.hashCode),
      reason: '下载 id 候选 / 收藏去重依赖同一源的不同哈希形态互相等价',
    );
  });

  test('R9 索引记录里的 prefixed key 会被防御性归一', () async {
    // 手改/旧版本索引文件可能带前缀；读取侧要能兜住。
    final type = 'custom_wnacg'.hashCode;
    await SourceTypeIndex.recordAll(<int, SourceTypeRecord>{
      type: const SourceTypeRecord(
        sourceKey: 'custom_wnacg',
        displayName: '紳士漫畫',
      ),
    });

    expect(
      ComicSourceTypeRegistry.sourceKeyOf(SourceTypeDomain.favorite, type),
      'wnacg',
    );
  });
}
