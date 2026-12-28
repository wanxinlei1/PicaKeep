/// 目录浏览器的 `pickFile` 用途（`.picadata` 导入选文件）。
///
/// 这里锁住四件事：
/// 1. 扩展名过滤函数本身（大小写、前导点、后缀匹配、null = 不过滤）；
/// 2. pickFile 页只列**目标文件**，目录永远可见、可点；
/// 3. 点文件 = 选中而不返回；未选时底部按钮禁用、选中后启用并返回文件路径；
/// 4. 既有目录用途（readOnlySource / downloadDestination）的默认行为一字不改：
///    文件仍然不可点、底部按钮仍返回当前目录；
/// 5. `initialPath` 为空时落共享存储根（导入选择器修复依赖这条既有语义）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _root = '/storage/emulated/0';

Future<List<DirectoryBrowserTestEntry>> _fakeListEntries(String path) async {
  return <DirectoryBrowserTestEntry>[
    (name: 'PicaKeep', path: '$path/PicaKeep', isDirectory: true),
    (name: 'userData.picadata', path: '$path/userData.picadata', isDirectory: false),
    (name: 'backup.PICADATA', path: '$path/backup.PICADATA', isDirectory: false),
    (name: 'notes.txt', path: '$path/notes.txt', isDirectory: false),
    (name: 'comics.zip', path: '$path/comics.zip', isDirectory: false),
  ];
}

Widget _buildBrowser({
  DirectoryBrowserPurpose purpose = DirectoryBrowserPurpose.pickFile,
  List<String>? fileExtensions = const <String>['picadata'],
}) {
  return MaterialApp(
    home: buildInternalDirectoryBrowserPageForTest(
      title: '选择要导入的 .picadata',
      initialPath: '$_root/Download',
      sharedStorageRoot: _root,
      purpose: purpose,
      fileExtensions: fileExtensions,
      listEntries: _fakeListEntries,
    ),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('directoryBrowserFileMatchesExtensions', () {
    test('null / 空列表不过滤', () {
      expect(directoryBrowserFileMatchesExtensions('a.txt', null), isTrue);
      expect(directoryBrowserFileMatchesExtensions('a.txt', const <String>[]),
          isTrue);
    });

    test('扩展名大小写不敏感，可带前导点', () {
      for (final ext in <String>['picadata', '.picadata', 'PICADATA', '.PICADATA']) {
        expect(
          directoryBrowserFileMatchesExtensions('userData.picadata', [ext]),
          isTrue,
          reason: ext,
        );
        expect(
          directoryBrowserFileMatchesExtensions('userData.PICADATA', [ext]),
          isTrue,
          reason: ext,
        );
      }
    });

    test('只做后缀匹配：相似名不算命中', () {
      const ext = <String>['picadata'];
      expect(directoryBrowserFileMatchesExtensions('xpicadata', ext), isFalse);
      expect(
        directoryBrowserFileMatchesExtensions('userData.picadata.zip', ext),
        isFalse,
      );
      expect(
        directoryBrowserFileMatchesExtensions('userData.picadata.bak', ext),
        isFalse,
      );
      expect(directoryBrowserFileMatchesExtensions('.picadata', ext), isFalse,
          reason: '只有扩展名、没有主名不算合法文件');
    });

    test('多个扩展名任一命中', () {
      const ext = <String>['picadata', 'zip'];
      expect(directoryBrowserFileMatchesExtensions('a.zip', ext), isTrue);
      expect(directoryBrowserFileMatchesExtensions('a.picadata', ext), isTrue);
      expect(directoryBrowserFileMatchesExtensions('a.txt', ext), isFalse);
    });
  });

  group('pickFile 页面行为', () {
    testWidgets('只列目标扩展名文件；目录与非目标文件不出现', (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_buildBrowser());
      await tester.pump();
      await tester.pump();

      expect(find.text('PicaKeep'), findsOneWidget);
      expect(find.text('userData.picadata'), findsOneWidget);
      expect(find.text('backup.PICADATA'), findsOneWidget);
      expect(find.text('notes.txt'), findsNothing);
      expect(find.text('comics.zip'), findsNothing);
    });

    testWidgets('点文件只选中不返回；未选中时按钮禁用，选中后返回文件路径', (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      String? popped;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                popped = await Navigator.of(context).push<String>(
                  MaterialPageRoute(
                    builder: (_) => buildInternalDirectoryBrowserPageForTest(
                      title: '选择要导入的 .picadata',
                      initialPath: '$_root/Download',
                      sharedStorageRoot: _root,
                      purpose: DirectoryBrowserPurpose.pickFile,
                      fileExtensions: const <String>['picadata'],
                      listEntries: _fakeListEntries,
                    ),
                  ),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      FilledButton selectButton() => tester.widget<FilledButton>(
            find.ancestor(
              of: find.text('选择文件'),
              matching: find.byType(FilledButton),
            ),
          );

      // 未选中：禁用态。
      expect(find.text('选择文件'), findsOneWidget);
      expect(selectButton().onPressed, isNull);

      // 点文件：仍留在本页，只是选中。
      await tester.tap(find.text('userData.picadata'));
      await tester.pump();
      expect(find.text('选择文件'), findsOneWidget);
      expect(popped, isNull);
      expect(
        find.textContaining('已选中：'),
        findsOneWidget,
        reason: '选中态要让用户看清选的是哪个文件',
      );
      expect(selectButton().onPressed, isNotNull);

      // 再点一次同一文件 = 取消选中，按钮回到禁用。
      await tester.tap(find.text('userData.picadata'));
      await tester.pump();
      expect(selectButton().onPressed, isNull);

      // 重新选中并确认：返回完整文件路径。
      await tester.tap(find.text('userData.picadata'));
      await tester.pump();
      await tester.tap(find.text('选择文件'));
      await tester.pumpAndSettle();
      expect(popped, '$_root/Download/userData.picadata');
    });

    testWidgets('点目录仍可进入，进入后选中态清空', (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(_buildBrowser());
      await tester.pump();
      await tester.pump();

      await tester.tap(find.text('userData.picadata'));
      await tester.pump();
      expect(find.textContaining('已选中：'), findsOneWidget);

      await tester.tap(find.text('PicaKeep'));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('已选中：'), findsNothing);
      expect(
        tester
            .widget<FilledButton>(find.ancestor(
              of: find.text('选择文件'),
              matching: find.byType(FilledButton),
            ))
            .onPressed,
        isNull,
      );
    });

    testWidgets('被过滤光时的空状态明确说明只显示 .picadata', (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: buildInternalDirectoryBrowserPageForTest(
            title: '选择要导入的 .picadata',
            initialPath: '$_root/Download',
            sharedStorageRoot: _root,
            purpose: DirectoryBrowserPurpose.pickFile,
            fileExtensions: const <String>['picadata'],
            listEntries: (path) async => <DirectoryBrowserTestEntry>[
              (name: 'notes.txt', path: '$path/notes.txt', isDirectory: false),
            ],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('.picadata'), findsWidgets);
      expect(find.text('notes.txt'), findsNothing);
    });

    testWidgets('pickFile：initialPath 为空时落共享存储根', (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final listedPaths = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: buildInternalDirectoryBrowserPageForTest(
            title: '选择要导入的 .picadata',
            initialPath: '',
            sharedStorageRoot: _root,
            purpose: DirectoryBrowserPurpose.pickFile,
            fileExtensions: const <String>['picadata'],
            listEntries: (path) async {
              listedPaths.add(path);
              return <DirectoryBrowserTestEntry>[
                (name: 'PicaKeep', path: '$path/PicaKeep', isDirectory: true),
              ];
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      // 空初值 ⇒ 用浏览器自身的 sharedStorageRoot（导入不传 initialPath 的依赖）。
      expect(listedPaths, isNotEmpty);
      expect(listedPaths.first, _root,
          reason: '空 initialPath 必须落共享存储根，而不是 Download');
      // 面包屑按 `/storage/emulated/0` 分段显示。
      expect(find.text('storage'), findsOneWidget);
      expect(find.text('emulated'), findsOneWidget);
      expect(find.text('0'), findsOneWidget);
    });
  });

  group('downloadDestination 空初值守卫', () {
    testWidgets('downloadDestination：initialPath 为空时落共享存储根', (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final listedPaths = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: buildInternalDirectoryBrowserPageForTest(
            title: '选择导出位置',
            initialPath: '',
            sharedStorageRoot: _root,
            purpose: DirectoryBrowserPurpose.downloadDestination,
            listEntries: (path) async {
              listedPaths.add(path);
              return <DirectoryBrowserTestEntry>[
                (name: 'PicaKeep', path: '$path/PicaKeep', isDirectory: true),
              ];
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      // 空初值 ⇒ 共享存储根（导出「首次落根」依赖的浏览器既有语义）。
      expect(listedPaths, isNotEmpty);
      expect(listedPaths.first, _root,
          reason: 'downloadDestination 空 initialPath 必须落共享存储根，而不是 Download');
      expect(find.text('storage'), findsOneWidget);
      expect(find.text('emulated'), findsOneWidget);
      expect(find.text('0'), findsOneWidget);
    });
  });

  group('既有目录用途零回归', () {
    for (final purpose in <DirectoryBrowserPurpose>[
      DirectoryBrowserPurpose.readOnlySource,
      DirectoryBrowserPurpose.downloadDestination,
    ]) {
      testWidgets('$purpose：文件仍不可点，按钮仍是「选择文件夹」', (tester) async {
        tester.view.physicalSize = const Size(400, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        String? popped;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  popped = await Navigator.of(context).push<String>(
                    MaterialPageRoute(
                      builder: (_) => buildInternalDirectoryBrowserPageForTest(
                        title: '选择目录',
                        initialPath: '$_root/Download',
                        sharedStorageRoot: _root,
                        purpose: purpose,
                        listEntries: _fakeListEntries,
                      ),
                    ),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        // 默认用途下所有文件都可见（不过滤）、且不可点。
        expect(find.text('notes.txt'), findsOneWidget);
        expect(find.text('comics.zip'), findsOneWidget);
        await tester.tap(find.text('notes.txt'));
        await tester.pump();
        expect(popped, isNull);

        // 按钮文案与可用性保持原样：恒可点，返回当前目录。
        final button = tester.widget<FilledButton>(
          find.ancestor(
            of: find.text('选择文件夹'),
            matching: find.byType(FilledButton),
          ),
        );
        expect(button.onPressed, isNotNull);
        await tester.tap(find.text('选择文件夹'));
        await tester.pumpAndSettle();
        expect(popped, '$_root/Download');
      });
    }
  });
}
