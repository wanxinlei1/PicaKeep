import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:picakeep/foundation/archive/archive_models.dart';
import 'package:picakeep/foundation/archive/archive_registry.dart';
import 'package:picakeep/foundation/download_export/download_export_core.dart';
import 'package:picakeep/foundation/download_export/download_export_formatter.dart';
import 'package:picakeep/foundation/download_export/download_export_models.dart';
import 'package:picakeep/foundation/download_export/download_export_paths.dart';
import 'package:picakeep/foundation/download_export/download_export_sources.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DownloadExportFieldConfiguration', () {
    test('defaults and compact fields stay separate', () {
      expect(
        DownloadExportFieldConfiguration.defaults().fields,
        const [
          DownloadExportField.title,
          DownloadExportField.author,
          DownloadExportField.id,
        ],
      );
      expect(
        DownloadExportFieldConfiguration.compact().fields,
        containsAllInOrder(const [
          DownloadExportField.title,
          DownloadExportField.author,
          DownloadExportField.id,
          DownloadExportField.link,
          DownloadExportField.source,
          DownloadExportField.rawTags,
          DownloadExportField.translatedTags,
          DownloadExportField.chapters,
          DownloadExportField.pageCount,
          DownloadExportField.size,
        ]),
      );
      expect(
        DownloadExportFieldConfiguration.compact().fields,
        isNot(contains(DownloadExportField.localPath)),
      );
    });

    test('descriptor copies collection values', () {
      final authors = <String>['artist'];
      final descriptor = DownloadExportDescriptor(
        title: 'Comic',
        author: authors,
      );
      authors.add('changed');
      expect(descriptor.author, ['artist']);
      expect(() => descriptor.author.add('blocked'), throwsUnsupportedError);
    });
  });

  test('formatter keeps source fields and multi-values in stable order', () {
    final descriptor = DownloadExportDescriptor(
      title: '示例',
      author: const ['画师'],
      id: '42',
      link: 'https://example.test/comic/42',
      source: '测试来源',
      rawTags: const ['artist:画师', 'language:中文'],
      translatedTags: const ['画师', '中文'],
      chapters: const ['第 1 章', '第 2 章'],
      pageCount: 12,
      sizeBytes: 1024 * 1024,
    );
    final text = DownloadExportFormatter.format(
      [DownloadExportManifestRecord(descriptor: descriptor)],
      DownloadExportFieldConfiguration.compact(),
    );
    expect(text, contains('=== 示例 ==='));
    expect(text, contains('作者/画师: 画师'));
    expect(text, contains('原始标签:\n  - artist:画师\n  - language:中文'));
    expect(text, contains('翻译后标签:\n  - 画师\n  - 中文'));
    expect(text, contains('页数: 12'));
    expect(text, contains('大小: 1.0 MB'));
  });

  test('page count accepts only positive values and keeps unknown explicit',
      () {
    for (final value in <int?>[0, -1, null]) {
      final descriptor = DownloadExportDescriptor(
        title: '未知页数',
        pageCount: value,
      );
      final text = DownloadExportFormatter.format(
        [DownloadExportManifestRecord(descriptor: descriptor)],
        DownloadExportFieldConfiguration.compact(),
        omitEmptyOptionalFields: true,
      );
      expect(descriptor.pageCount, isNull);
      expect(text, contains('页数: 无/不确定'));
    }

    final selectedWithoutPages = DownloadExportFormatter.format(
      [
        DownloadExportManifestRecord(
          descriptor: DownloadExportDescriptor(title: '不选页数'),
        ),
      ],
      DownloadExportFieldConfiguration.defaults(),
    );
    expect(selectedWithoutPages, isNot(contains('页数:')));
  });

  test('manifest builder counts directory images and excludes sidecar cover',
      () async {
    final temp =
        await Directory.systemTemp.createTemp('download_export_pages_');
    try {
      await File(_join(temp.path, 'cover.jpg')).writeAsBytes([0]);
      await File(_join(temp.path, 'page-1.jpg')).writeAsBytes([1]);
      await File(_join(temp.path, 'page-2.PNG')).writeAsBytes([2]);
      await File(_join(temp.path, 'metadata.json')).writeAsString('{}');
      final text = await const DownloadExportService().buildManifestText(
        requests: [
          DownloadExportRequest(
            descriptor: DownloadExportDescriptor(title: '目录漫画'),
            source: DownloadExportDirectorySource(rootPath: temp.path),
          ),
        ],
        fields: DownloadExportFieldConfiguration.compact(),
      );
      expect(text, contains('页数: 2'));
      expect(text, isNot(contains('页数: 3')));
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('single file source exports only the selected image', () async {
    final temp =
        await Directory.systemTemp.createTemp('download_export_single_');
    try {
      final selected = File(_join(temp.path, 'page-3.jpg'));
      await selected.writeAsBytes([3, 4, 5]);
      await File(_join(temp.path, 'page-4.jpg')).writeAsBytes([6]);
      final source = DownloadExportSingleFileSource(filePath: selected.path);
      final files = await source.listFiles(DownloadExportCancellationToken());
      expect(files, hasLength(1));
      expect(files.single.relativePath, 'page-3.jpg');
      final target = File(_join(temp.path, 'out.jpg'));
      final bytes = await files.single.copyTo(
        target,
        DownloadExportCancellationToken(),
        (_) {},
      );
      expect(bytes, 3);
      expect(await target.readAsBytes(), [3, 4, 5]);
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('descriptor factory keeps source-specific author and link semantics',
      () {
    final eh = DownloadedGallery(
      galleryTitle: 'EH title',
      uploader: 'uploader-must-not-be-author',
      link: 'https://e-hentai.org/g/123/abc/',
      tagList: const ['artist:alice', 'tag:general'],
    );
    final ehDescriptor = DownloadExportDescriptorFactory.fromItem(
      eh,
      translateTag: (tag) => 'translated:$tag',
    );
    expect(ehDescriptor.id, '123-abc');
    expect(ehDescriptor.author, ['alice']);
    expect(ehDescriptor.author, isNot(contains('uploader-must-not-be-author')));
    expect(ehDescriptor.link, eh.link);
    expect(ehDescriptor.translatedTags,
        ['translated:artist:alice', 'translated:tag:general']);

    final nh = NhentaiDownloadedComic(
      comicID: '456',
      title: 'NH title',
      categorizedTags: const {
        'Artists': ['artist-a'],
        'Tags': ['ordinary-tag'],
      },
      tagList: const ['ordinary-tag'],
    );
    final nhDescriptor = DownloadExportDescriptorFactory.fromItem(nh);
    expect(nhDescriptor.author, ['artist-a']);
    expect(nhDescriptor.author, isNot(contains('ordinary-tag')));
    expect(nhDescriptor.link, 'https://nhentai.net/g/456/');
  });

  test('path tools sanitize, natural sort and de-duplicate', () {
    expect(DownloadExportPathTools.sanitizeSegment('CON'), '_CON');
    expect(
      DownloadExportPathTools.sanitizeRelativePath(r'../第:1章\10?.jpg'),
      '_/第_1章/10_.jpg',
    );
    expect(
      ['page10.jpg', 'page2.jpg', 'page1.jpg'].toList()
        ..sort(DownloadExportPathTools.naturalCompare),
      ['page1.jpg', 'page2.jpg', 'page10.jpg'],
    );
    final used = <String>{};
    expect(DownloadExportPathTools.uniqueName('Comic', used), 'Comic');
    expect(DownloadExportPathTools.uniqueName('Comic', used), 'Comic (2)');
    final paths = <String>{};
    expect(
      DownloadExportPathTools.uniqueRelativePath('chapter/page.jpg', paths),
      'chapter/page.jpg',
    );
    expect(
      DownloadExportPathTools.uniqueRelativePath('chapter/page.jpg', paths),
      'chapter/page (2).jpg',
    );
  });

  test('directory source creates an outer ZIP and cleans temporary files',
      () async {
    final temp = await Directory.systemTemp.createTemp('download_export_test_');
    try {
      final sourceDir = Directory(_join(temp.path, 'comic'));
      await sourceDir.create();
      await File(_join(sourceDir.path, 'page10.jpg')).writeAsBytes([10]);
      await File(_join(sourceDir.path, 'page2.jpg')).writeAsBytes([2]);
      final sink = _CapturingSink();
      final result = await const DownloadExportService().exportAndDeliver(
        requests: [
          DownloadExportRequest(
            descriptor: DownloadExportDescriptor(title: 'Comic'),
            source: DownloadExportDirectorySource(rootPath: ''),
          ),
        ],
        fields: DownloadExportFieldConfiguration.compact(),
        includeContent: true,
        sink: sink,
      );
      expect(result.status, DownloadExportResultStatus.failure);

      final successful = await const DownloadExportService().exportAndDeliver(
        requests: [
          DownloadExportRequest(
            descriptor: DownloadExportDescriptor(title: 'Comic'),
            source: DownloadExportDirectorySource(rootPath: sourceDir.path),
          ),
        ],
        fields: DownloadExportFieldConfiguration.compact(),
        includeContent: true,
        sink: sink,
      );
      expect(successful.status, DownloadExportResultStatus.success);
      expect(
        sink.names,
        containsAll(<String>[
          'Comic/page2.jpg',
          'Comic/page10.jpg',
          '漫画清单.txt',
        ]),
      );
      expect(sink.manifest, contains('标题: Comic'));
      expect(sink.manifest, contains('页数: 2'));
      expect(sink.lastArtifactPath, isNotNull);
      expect(File(sink.lastArtifactPath!).existsSync(), isFalse);
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('partial failure preserves successful content and manifest reason',
      () async {
    final temp =
        await Directory.systemTemp.createTemp('download_export_partial_');
    try {
      final sourceDir = Directory(_join(temp.path, 'ok'));
      await sourceDir.create();
      await File(_join(sourceDir.path, 'page.jpg')).writeAsBytes([1, 2, 3]);
      final sink = _CapturingSink();
      final result = await const DownloadExportService().exportAndDeliver(
        requests: [
          DownloadExportRequest(
            descriptor: DownloadExportDescriptor(title: '成功项'),
            source: DownloadExportDirectorySource(rootPath: sourceDir.path),
          ),
          DownloadExportRequest(
            descriptor: DownloadExportDescriptor(title: '失败项'),
            source: DownloadExportDirectorySource(
              rootPath: _join(temp.path, 'missing'),
            ),
          ),
        ],
        fields: DownloadExportFieldConfiguration.compact(),
        includeContent: true,
        sink: sink,
      );
      expect(result.status, DownloadExportResultStatus.partialFailure);
      expect(result.failures.single.title, '失败项');
      expect(sink.names, contains('成功项/page.jpg'));
      expect(sink.manifest, contains('导出状态: 失败'));
      expect(sink.manifest, contains('目录不存在或无法访问'));
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('cancelled export never delivers an artifact', () async {
    final token = DownloadExportCancellationToken()..cancel();
    final sink = _CapturingSink();
    final result = await const DownloadExportService().exportAndDeliver(
      requests: [
        DownloadExportRequest(
          descriptor: DownloadExportDescriptor(title: 'Comic'),
          source: const DownloadExportUnsupportedSource('should not run'),
        ),
      ],
      fields: DownloadExportFieldConfiguration.compact(),
      includeContent: true,
      cancellation: token,
      sink: sink,
    );
    expect(result.status, DownloadExportResultStatus.cancelled);
    expect(sink.lastArtifactPath, isNull);
  });

  test('manifest-only export does not enumerate content source', () async {
    final sink = _CapturingSink();
    final result = await const DownloadExportService().exportAndDeliver(
      requests: [
        DownloadExportRequest(
          descriptor: DownloadExportDescriptor(title: 'Comic'),
          source: const DownloadExportUnsupportedSource('content must not run'),
        ),
      ],
      fields: DownloadExportFieldConfiguration.defaults(),
      includeContent: false,
      sink: sink,
    );
    expect(result.status, DownloadExportResultStatus.success);
    expect(sink.manifest, contains('标题: Comic'));
  });

  test('archive source unwraps inner ZIP entries', () async {
    final temp =
        await Directory.systemTemp.createTemp('download_export_archive_');
    try {
      final input = File(_join(temp.path, 'comic.cbz'));
      final page = File(_join(temp.path, 'page.jpg'));
      await page.writeAsBytes([4, 5, 6]);
      final encoder = ZipFileEncoder()..create(input.path);
      await encoder.addFile(page, 'chapter/page.jpg');
      await encoder.close();
      ArchiveRegistry.initDefaults();

      final sink = _CapturingSink();
      final result = await const DownloadExportService().exportAndDeliver(
        requests: [
          DownloadExportRequest(
            descriptor: DownloadExportDescriptor(title: 'Archive Comic'),
            source: DownloadExportArchiveSource(archivePath: input.path),
          ),
        ],
        fields: DownloadExportFieldConfiguration.compact(),
        includeContent: true,
        sink: sink,
      );
      expect(result.status, DownloadExportResultStatus.success);
      expect(sink.names, contains('Archive Comic/chapter/page.jpg'));
      expect(sink.manifest, contains('页数: 1'));
      expect(sink.names, isNot(contains('Archive Comic/comic.cbz')));
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('archive source maps chapter names by position for multi-episode keys',
      () async {
    final temp =
        await Directory.systemTemp.createTemp('download_export_archive_ep_');
    try {
      final input = File(_join(temp.path, 'comic.cbz'));
      final page = File(_join(temp.path, 'page.jpg'));
      await page.writeAsBytes([7, 8, 9]);
      final encoder = ZipFileEncoder()..create(input.path);
      await encoder.addFile(page, 'chapter/page.jpg');
      await encoder.addFile(page, 'chapter/page2.jpg');
      await encoder.close();
      ArchiveRegistry.initDefaults();

      final sink = _CapturingSink();
      final result = await const DownloadExportService().exportAndDeliver(
        requests: [
          DownloadExportRequest(
            descriptor: DownloadExportDescriptor(title: 'Archive Comic'),
            source: DownloadExportArchiveSource(
              archivePath: input.path,
              episodeFiles: {
                1: [buildArchiveUri(input.path, 'chapter/page.jpg').toString()],
                2: [
                  buildArchiveUri(input.path, 'chapter/page2.jpg').toString(),
                ],
              },
              episodeNames: const ['第1章', '第2章'],
            ),
          ),
        ],
        fields: DownloadExportFieldConfiguration.compact(),
        includeContent: true,
        sink: sink,
      );

      expect(result.status, DownloadExportResultStatus.success);
      // 章名按枚举位置取：第 1 章不能被套成「第2章」，第 2 章不越界无名。
      // 两个章节用不同条目名，避免同包重名被 uniqueRelativePath 去重干扰。
      expect(
        sink.names.any((name) => name.contains('第1章/chapter/page.jpg')),
        isTrue,
      );
      expect(
        sink.names.any((name) => name.contains('第2章/chapter/page2.jpg')),
        isTrue,
      );
      expect(
        sink.names.any((name) => name.contains('第2章/chapter/page.jpg')),
        isFalse,
      );
    } finally {
      await temp.delete(recursive: true);
    }
  });

  group('导出清单样式与 ZIP 内嵌清单（F2）', () {
    // F2② 验收点：样式二精确字符串 —— 记录头 = kStyle2Separator（引用常量、
    // 不写死 16 个 `=`）、无标题横幅、字段仍是「字段名: 值」与「字段名:」+
    // 「  - 值」、失败行仍是「导出状态: 失败」、记录之间保留一个空行。
    test('样式二精确字符串：无标题横幅且字段写法与样式一相同', () {
      final records = _styleSampleRecords();

      expect(kStyle2Separator.length, 16,
          reason: '记录头长度是用户暂定值，测试必须引用常量而不是写死字符串');

      final text = DownloadExportFormatter.format(
        records,
        DownloadExportFieldConfiguration.compact(),
        style: DownloadExportStyle.style2,
      );

      expect(
        text,
        '$kStyle2Separator\n'
        '标题: 示例漫画 A\n'
        '作者/画师: 画师甲\n'
        'ID: 42\n'
        '链接: https://example.test/comic/42\n'
        '来源: 测试来源\n'
        '原始标签:\n'
        '  - artist:画师甲\n'
        '  - language:中文\n'
        '翻译后标签:\n'
        '  - 画师甲\n'
        '  - 中文\n'
        '章节: 第 1 章\n'
        '页数: 12\n'
        '大小: 1.0 MB\n'
        '\n'
        '$kStyle2Separator\n'
        '标题: 示例漫画 B\n'
        '作者/画师: 画师乙\n'
        'ID: 43\n'
        '链接: 无\n'
        '来源: 测试来源\n'
        '原始标签: 无\n'
        '翻译后标签: 无\n'
        '章节: 无\n'
        '页数: 无/不确定\n'
        '大小: 无\n'
        '导出状态: 失败\n'
        '失败原因: 找不到漫画本地路径\n'
        '\n',
      );

      // 逐字节断言已覆盖全部格式；以下断言只把计划的验收点写成可读证据。
      expect(text, isNot(contains('=== ')), reason: '样式二不得再写标题横幅');
      expect(text, contains('标题: 示例漫画 A'), reason: '字段必须是冒号式');
      expect(text, isNot(contains('标题=')), reason: '字段不得变成等号式');
      expect(
        text,
        contains('原始标签:\n  - artist:画师甲\n  - language:中文'),
        reason: '多值字段沿用「字段名:」+ 两空格缩进「- 值」',
      );
      expect(text, contains('导出状态: 失败'));
      expect(
        text.indexOf('$kStyle2Separator\n标题: 示例漫画 B'),
        greaterThan(text.indexOf('大小: 1.0 MB\n')),
        reason: '第二条记录必须在前一条记录结束（含一个空行）之后',
      );
    });

    // F2① 验收点：样式一精确字符串回归（整段 equals，不是 contains）——
    // 新增 style 参数后历史输出必须逐字节不变。
    test('样式一精确字符串：逐字节保持历史格式', () {
      final text = DownloadExportFormatter.format(
        _styleSampleRecords(),
        DownloadExportFieldConfiguration.compact(),
      );

      expect(
        text,
        '=== 示例漫画 A ===\n'
        '标题: 示例漫画 A\n'
        '作者/画师: 画师甲\n'
        'ID: 42\n'
        '链接: https://example.test/comic/42\n'
        '来源: 测试来源\n'
        '原始标签:\n'
        '  - artist:画师甲\n'
        '  - language:中文\n'
        '翻译后标签:\n'
        '  - 画师甲\n'
        '  - 中文\n'
        '章节: 第 1 章\n'
        '页数: 12\n'
        '大小: 1.0 MB\n'
        '\n'
        '=== 示例漫画 B ===\n'
        '标题: 示例漫画 B\n'
        '作者/画师: 画师乙\n'
        'ID: 43\n'
        '链接: 无\n'
        '来源: 测试来源\n'
        '原始标签: 无\n'
        '翻译后标签: 无\n'
        '章节: 无\n'
        '页数: 无/不确定\n'
        '大小: 无\n'
        '导出状态: 失败\n'
        '失败原因: 找不到漫画本地路径\n'
        '\n',
      );
      expect(text, contains('=== 示例漫画 B ===\n'));
      expect(text, isNot(contains('$kStyle2Separator\n')),
          reason: '样式一不得出现样式二的纯等号记录头');
    });

    // F2③ 验收点：omitEmptyOptionalFields 在两种样式下省略同一批字段——
    // 只省略「非必填且为空」的自动字段；pageCount 有专门出口，必填三项也保留。
    test('omitEmptyOptionalFields 在两种样式下省略同一批字段', () {
      final records = [
        DownloadExportManifestRecord(
          descriptor: DownloadExportDescriptor(
            title: '仅必填',
            author: const ['画师丙'],
            id: '7',
          ),
        ),
      ];
      final configuration = DownloadExportFieldConfiguration.compact();
      final style1Text = DownloadExportFormatter.format(
        records,
        configuration,
        omitEmptyOptionalFields: true,
      );
      final style2Text = DownloadExportFormatter.format(
        records,
        configuration,
        omitEmptyOptionalFields: true,
        style: DownloadExportStyle.style2,
      );

      const style1Header = '=== 仅必填 ===\n';
      expect(style1Text, startsWith(style1Header));
      // 两种样式只差记录头：去掉记录头后字段体必须逐字节相同。
      expect(
        style2Text,
        '$kStyle2Separator\n${style1Text.substring(style1Header.length)}',
        reason: '样式差异只能落在记录头，字段体不得分叉',
      );

      const omittedLabels = ['链接', '来源', '原始标签', '翻译后标签', '章节', '大小'];
      for (final label in omittedLabels) {
        expect(style1Text, isNot(contains('$label:')),
            reason: '样式一：$label 为空且非必填，应被省略');
        expect(style2Text, isNot(contains('$label:')),
            reason: '样式二：$label 为空且非必填，应被省略');
      }
      for (final expectedLine in const [
        '标题: 仅必填',
        '作者/画师: 画师丙',
        'ID: 7',
        '页数: 无/不确定',
      ]) {
        expect(style1Text, contains(expectedLine));
        expect(style2Text, contains(expectedLine));
      }

      // 对照：不传 omitEmptyOptionalFields 时，可选空字段仍写「无」。
      final withEmptyFields = DownloadExportFormatter.format(
        records,
        configuration,
        style: DownloadExportStyle.style2,
      );
      expect(withEmptyFields, contains('链接: 无'));
      expect(withEmptyFields, contains('来源: 无'));
    });

    // F2④ 验收点：纯函数层不传 style 时输出 == 显式样式一（向后兼容默认）。
    test('不传 style 时输出与显式样式一逐字节相同', () {
      final records = _styleSampleRecords();
      final configuration = DownloadExportFieldConfiguration.compact();
      final defaultStyle =
          DownloadExportFormatter.format(records, configuration);
      final explicitStyle1 = DownloadExportFormatter.format(
        records,
        configuration,
        style: DownloadExportStyle.style1,
      );

      expect(defaultStyle, explicitStyle1);
      expect(defaultStyle, startsWith('=== 示例漫画 A ===\n'));
      expect(defaultStyle, isNot(contains('$kStyle2Separator\n')));
      expect(
        DownloadExportFormatter.format(
          records,
          configuration,
          style: DownloadExportStyle.style2,
        ),
        isNot(defaultStyle),
        reason: '两种样式必须有可观察差异，否则「不传 == 样式一」没有区分力',
      );
    });

    // F2⑤-① 验收点：includeContent ZIP 内嵌「漫画清单.txt」在 style2 下 ==
    // compact() + omitEmptyOptionalFields: true + style2 的 format 输出，逐字节。
    test('ZIP 内嵌清单（样式二）逐字节等于 compact+omitEmpty 的 format 输出', () async {
      final manifest = await _exportZipManifestText(DownloadExportStyle.style2);
      final expected = _expectedZipManifestText(DownloadExportStyle.style2);

      expect(manifest, expected);
      expect(manifest, startsWith('$kStyle2Separator\n'),
          reason: '记录头必须是 kStyle2Separator 纯等号线');
      expect(manifest, isNot(contains('=== ')), reason: '样式二不得有标题横幅');
      expect(manifest, contains('标题: 样式契约'), reason: '字段必须仍是冒号式');
      expect(manifest, isNot(contains('标题=')), reason: '字段不得变成等号式');
      expect(manifest, contains('页数: 1'));
    });

    // F2⑤-② 验收点：同一 ZIP 契约在 style1 下记录头恢复为 `=== 标题 ===`。
    test('ZIP 内嵌清单（样式一）逐字节等于 compact+omitEmpty 的 format 输出', () async {
      final manifest = await _exportZipManifestText(DownloadExportStyle.style1);
      final expected = _expectedZipManifestText(DownloadExportStyle.style1);

      expect(manifest, expected);
      expect(manifest, startsWith('=== 样式契约 ===\n'));
      expect(manifest, contains('标题: 样式契约'));
      expect(manifest, isNot(contains('$kStyle2Separator\n')),
          reason: '样式一不得出现样式二的纯等号记录头');
    });
  });
}

String _join(String base, String child) =>
    base + Platform.pathSeparator + child;

/// F2 样例记录：与计划 §8 输出样例逐项对应。
///
/// 两条记录分别覆盖「全部字段有值」与「可选字段为空 + 失败状态」，使样式一 /
/// 样式二的精确字符串能同时验证多值缩进、空值「无」、页数「无/不确定」以及
/// 失败行位于字段之后。
List<DownloadExportManifestRecord> _styleSampleRecords() {
  return [
    DownloadExportManifestRecord(
      descriptor: DownloadExportDescriptor(
        title: '示例漫画 A',
        author: const ['画师甲'],
        id: '42',
        link: 'https://example.test/comic/42',
        source: '测试来源',
        rawTags: const ['artist:画师甲', 'language:中文'],
        translatedTags: const ['画师甲', '中文'],
        chapters: const ['第 1 章'],
        pageCount: 12,
        sizeBytes: 1024 * 1024,
      ),
    ),
    DownloadExportManifestRecord(
      descriptor: DownloadExportDescriptor(
        title: '示例漫画 B',
        author: const ['画师乙'],
        id: '43',
        source: '测试来源',
      ),
      status: DownloadExportItemStatus.failed,
      failureReason: '找不到漫画本地路径',
    ),
  ];
}

/// F2⑤：用目录源导出一个含内容的 ZIP，返回其中 `漫画清单.txt` 的文本。
///
/// `fields` 故意传 [DownloadExportFieldConfiguration.defaults]（模拟页面只勾
/// title/author/id）：ZIP 内嵌清单的字段集合固定为 `compact()`，不随页面勾选
/// 变化（`download_export_core.dart` 的 ZIP 分支不使用 fields 参数）。
Future<String> _exportZipManifestText(DownloadExportStyle style) async {
  final temp =
      await Directory.systemTemp.createTemp('download_export_zip_style_');
  try {
    final sourceDir = Directory(_join(temp.path, 'comic'));
    await sourceDir.create();
    await File(_join(sourceDir.path, 'page.jpg')).writeAsBytes([1]);
    final sink = _CapturingSink();
    final result = await const DownloadExportService().exportAndDeliver(
      requests: [
        DownloadExportRequest(
          descriptor: DownloadExportDescriptor(title: '样式契约', pageCount: 1),
          source: DownloadExportDirectorySource(rootPath: sourceDir.path),
        ),
      ],
      fields: DownloadExportFieldConfiguration.defaults(),
      includeContent: true,
      sink: sink,
      style: style,
    );
    expect(result.status, DownloadExportResultStatus.success);
    expect(sink.names, contains('漫画清单.txt'));
    return sink.manifest;
  } finally {
    await temp.delete(recursive: true);
  }
}

/// F2⑤：ZIP 内嵌清单的期望文本 —— 对应 style 的 `compact()` +
/// `omitEmptyOptionalFields: true` 直接 `format` 的输出。
String _expectedZipManifestText(DownloadExportStyle style) {
  return DownloadExportFormatter.format(
    [
      DownloadExportManifestRecord(
        descriptor: DownloadExportDescriptor(title: '样式契约', pageCount: 1),
      ),
    ],
    DownloadExportFieldConfiguration.compact(),
    omitEmptyOptionalFields: true,
    style: style,
  );
}

class _CapturingSink implements DownloadExportArtifactSink {
  String? lastArtifactPath;
  List<String> names = const [];
  String manifest = '';

  @override
  Future<DownloadExportDeliveryOutcome> deliver(
    DownloadExportArtifact artifact,
  ) async {
    lastArtifactPath = artifact.path;
    final bytes = await File(artifact.path).readAsBytes();
    if (artifact.mimeType == 'application/zip') {
      final archive = ZipDecoder().decodeBytes(Uint8List.fromList(bytes));
      names = archive.files.map((file) => file.name).toList(growable: false);
      final manifestFile =
          archive.files.where((file) => file.name == '漫画清单.txt').single;
      manifest = utf8.decode(manifestFile.readBytes()!);
    } else {
      manifest = utf8.decode(bytes);
    }
    return const DownloadExportDeliveryOutcome.delivered();
  }
}
