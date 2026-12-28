import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/changelog_service.dart';
import 'package:picakeep/pages/settings/changelog_page.dart';

void main() {
  // rootBundle 读取 asset 需要 binding；真实 asset 会从 build/unit_test_assets
  // 里读，因此 pubspec 的 assets 声明也是本测试前提（下方有断言守着）。
  TestWidgetsFlutterBinding.ensureInitialized();

  group('内置更新日志 asset', () {
    test('assets/CHANGELOG.md 已在 pubspec 注册', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(pubspec, contains('- assets/CHANGELOG.md'));
    });

    test('默认 loader 真读 rootBundle，解析出按新版本在前的章节', () async {
      final result = await ChangelogService().loadChangelog();

      expect(result, isNotNull, reason: 'asset 缺失或解析失败时 loadChangelog 返回 null');
      final entries = result!.entries;
      expect(entries.length, greaterThanOrEqualTo(2));
      expect(entries.first.version, '1.10.0');
      expect(entries.first.title, '1.10.0');
      expect(entries.first.body, isNotEmpty);
      expect(entries.first.body, contains('- '));

      final versions = [for (final entry in entries) entry.version];
      expect(versions, contains('更早版本'));
      expect(versions.indexOf('1.10.0'), lessThan(versions.indexOf('更早版本')));
      for (final entry in entries) {
        expect(entry.version, isNotEmpty);
        expect(entry.body, isNotEmpty);
        // 章节正文不能再带自己的行首 `## ` 标题，否则会被切成另一章。
        expect(entry.body, isNot(startsWith('## ')));
      }
    });

    test('维护说明写在第一个章节之前，不会被当成章节正文', () {
      final source = File('assets/CHANGELOG.md').readAsStringSync();
      expect(source, contains('发版时'));
      final entries = ChangelogService.parseChangelog(source);
      expect(entries, isNotEmpty);
      expect(entries.first.body, isNot(contains('维护说明')));
    });
  });

  group('ChangelogService.parseChangelog', () {
    test('按行首 `## ` 切章节并保持文件顺序（新版本在前）', () {
      const source = '''
<!-- 维护说明 -->
这段文件级简介必须被忽略
## 2.0.0
### 新增
- 第一条
- 第二条
## 1.9.0
- 旧版修复
''';
      final entries = ChangelogService.parseChangelog(source);

      expect([for (final entry in entries) entry.version], ['2.0.0', '1.9.0']);
      expect(entries[0].title, '2.0.0');
      expect(entries[0].body, '### 新增\n- 第一条\n- 第二条');
      expect(entries[1].body, '- 旧版修复');
      // 首个 `## ` 之前的内容整段忽略，不混进第一章。
      expect(entries[0].body, isNot(contains('维护说明')));
      expect(entries[0].body, isNot(contains('文件级简介')));
      expect(entries[1].body, isNot(contains('## 2.0.0')));
    });

    test('裁剪正文首尾空行，保留正文内部空行与缩进', () {
      const source = '## 1.0.0\n\n- a\n\n  - b\n\n\n## 0.9.0\n- c\n';
      final entries = ChangelogService.parseChangelog(source);

      expect(entries[0].body, '- a\n\n  - b');
      expect(entries[1].body, '- c');
    });

    test('空文件、纯空白、没有任何 `## ` 章节都返回空列表', () {
      expect(ChangelogService.parseChangelog(''), isEmpty);
      expect(ChangelogService.parseChangelog('  \n\n\t\n'), isEmpty);
      expect(
        ChangelogService.parseChangelog('# 只是一个一级标题\n\n没有版本章节'),
        isEmpty,
      );
    });

    test('`###` 等下级标题属于章节正文，不会再切一章', () {
      final entries = ChangelogService.parseChangelog(
        '## 1.0.0\n### 小节\n- a\n#### 更深\n',
      );

      expect(entries, hasLength(1));
      expect(entries.single.version, '1.0.0');
      expect(entries.single.body, '### 小节\n- a\n#### 更深');
    });

    test('空标题是格式错误：跳过该行，不生成空版本号章节', () {
      const source = '## 1.0.0\n\n- a\n##  \n## 0.9.0\n\n- b\n';
      final entries = ChangelogService.parseChangelog(source);

      expect([for (final entry in entries) entry.version], ['1.0.0', '0.9.0']);
      expect(entries[0].body, '- a');
      expect(entries[1].body, '- b');
    });

    test('正文为空的章节保留（页面用占位文案说明）', () {
      final entries =
          ChangelogService.parseChangelog('## 1.0.0\n\n## 0.9.0\n- b\n');

      expect(entries, hasLength(2));
      expect(entries[0].version, '1.0.0');
      expect(entries[0].body, isEmpty);
      expect(entries[1].body, '- b');
    });

    test('CRLF 换行与 LF 解析结果一致', () {
      const lf = '## 1.0.0\n- a\n\n## 0.9.0\n- b\n';
      const crlf = '## 1.0.0\r\n- a\r\n\r\n## 0.9.0\r\n- b\r\n';
      final fromLf = ChangelogService.parseChangelog(lf);
      final fromCrlf = ChangelogService.parseChangelog(crlf);

      expect(
        [for (final entry in fromCrlf) entry.version],
        [for (final entry in fromLf) entry.version],
      );
      expect(
        [for (final entry in fromCrlf) entry.body],
        [for (final entry in fromLf) entry.body],
      );
    });
  });

  group('ChangelogService.loadChangelog', () {
    test('使用注入的 assetLoader 解析内容', () async {
      final service = ChangelogService(
        assetLoader: () async => '## 9.9.9\n- 注入内容',
      );

      final result = await service.loadChangelog();

      expect(result, isNotNull);
      final entries = result!.entries;
      expect(entries.single.version, '9.9.9');
      expect(entries.single.body, '- 注入内容');
    });

    test('asset 读取失败返回 null，不向调用方抛异常', () async {
      final service = ChangelogService(
        assetLoader: () => Future<String>.error(StateError('missing asset')),
      );

      expect(await service.loadChangelog(), isNull);
    });
  });

  group('ChangelogPage', () {
    Widget page(ChangelogLoader loader) =>
        MaterialApp(home: ChangelogPage(loader: loader));

    testWidgets('先显示加载中，成功后渲染章节与 markdown 正文，且不自动刷新', (tester) async {
      var calls = 0;
      final completer = Completer<ChangelogLoadResult?>();
      await tester.pumpWidget(page(() {
        calls++;
        return completer.future;
      }));
      await tester.pump();

      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(calls, 1);

      completer.complete(const ChangelogLoadResult(entries: [
        ChangelogEntry(
          version: '1.10.0',
          body: '### 更新内容\n\n- 修复阅读问题',
        ),
      ]));
      await tester.pumpAndSettle();

      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('更新日志'), findsOneWidget);
      expect(find.text('V1.10.0'), findsOneWidget);
      expect(find.byType(MarkdownBody), findsOneWidget);
      expect(
        tester.widget<MarkdownBody>(find.byType(MarkdownBody)).data,
        contains('修复阅读问题'),
      );

      // 不自动刷新：settle 后再等 5 秒，loader 仍只被调用一次。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('失败态显示「更新日志加载失败」，点重试后恢复', (tester) async {
      var calls = 0;
      await tester.pumpWidget(page(() async {
        calls++;
        if (calls == 1) return null;
        return const ChangelogLoadResult(entries: [
          ChangelogEntry(version: '1.10.0', body: '- ok'),
        ]);
      }));
      await tester.pumpAndSettle();

      expect(find.text('更新日志加载失败'), findsOneWidget);
      expect(find.text('V1.10.0'), findsNothing);

      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();

      expect(calls, 2);
      expect(find.text('更新日志加载失败'), findsNothing);
      expect(find.text('V1.10.0'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('loader 抛出的意外异常也落到失败态，不崩溃', (tester) async {
      await tester.pumpWidget(page(() async => throw StateError('boom')));
      await tester.pumpAndSettle();

      expect(find.text('更新日志加载失败'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('空章节列表显示「暂无更新日志」，不给重试', (tester) async {
      await tester.pumpWidget(page(
        () async => const ChangelogLoadResult(entries: []),
      ));
      await tester.pumpAndSettle();

      expect(find.text('暂无更新日志'), findsOneWidget);
      expect(find.text('重试'), findsNothing);
    });

    testWidgets('非版本号标题原样展示，空正文用占位文案', (tester) async {
      await tester.pumpWidget(page(
        () async => const ChangelogLoadResult(entries: [
          ChangelogEntry(version: '1.10.0', body: ''),
          ChangelogEntry(version: '更早版本', body: '- 汇总'),
        ]),
      ));
      await tester.pumpAndSettle();

      expect(find.text('V1.10.0'), findsOneWidget);
      expect(find.text('该版本暂未提供更新说明。'), findsOneWidget);
      expect(find.text('更早版本'), findsOneWidget);
      expect(find.text('V更早版本'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('changelog translations', () {
    test('页面用到的既有文案在 zh_TW / en_US 都有翻译', () {
      // assets/translation.json 只有 zh_TW / en_US 两节；简中就是代码里的
      // 源字符串本身（`String.tl` 在 zh_CN 下原样返回）。
      //
      // 注：失败态「更新日志加载失败」是本次新文案，翻译表由维护者统一补；
      // 缺翻译时 `.tl` 回退中文原文，不影响中文环境。
      final file = File('assets/translation.json');
      expect(file.existsSync(), isTrue, reason: '翻译表应存在于 assets 下');
      final decoded =
          jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      const keys = <String>[
        '更新日志',
        '暂无更新日志',
        '该版本暂未提供更新说明。',
        '无法打开链接，请稍后重试',
        '加载中',
        '重试',
      ];
      for (final locale in <String>['zh_TW', 'en_US']) {
        final map = decoded[locale] as Map<String, dynamic>;
        for (final key in keys) {
          final value = map[key];
          expect(value, isA<String>(), reason: '$locale 缺少「$key」');
          expect(
            (value as String).trim(),
            isNotEmpty,
            reason: '$locale 的「$key」不能为空',
          );
        }
      }
    });
  });
}
