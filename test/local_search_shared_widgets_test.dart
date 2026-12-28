import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/local_search/local_search_controller.dart';
import 'package:picakeep/components/local_search/local_search_field.dart';
import 'package:picakeep/components/local_search/local_search_suggestion.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/state_controller.dart';
import 'package:picakeep/pages/download_page.dart';
import 'package:picakeep/tools/tags_translation.dart';

/// 45 号 Step 2：共享搜索组件的契约测试。
///
/// 覆盖三件事：
/// 1. 建议模型/列表的三行结构与作者特殊行；
/// 2. 控制器的建议过滤、别名推导（含底层显式空别名契约与智能匹配；页面作者点击
///    自 45 §14 起改走 artist 别名 `authorAliasesForName`，见文件末尾用例）；
/// 3. `LocalSearchField` 的 submit / debounce 两种触发模式与已下载页接入。

/// 让 `loadTagTranslations()/loadTagTranslationsTW()` 在测试里读到空表 `{}`，
/// 用于构造「作者点击时表尚未就绪/为空，表晚到后重放」的确定性时序。
void _installEmptyTagAssetsMock() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMessageHandler('flutter/assets', (message) async {
    return ByteData.sublistView(Uint8List.fromList(utf8.encode('{}')));
  });
  addTearDown(() {
    messenger.setMockMessageHandler('flutter/assets', null);
  });
}

/// 测试用 `LocalLibraryComicItem`（NH）：作者从 `sourceRowJson.categorizedTags`
/// 的 `Artists` 还原；itemId 用非托管前缀避免 cover 解析触碰 `App.dataPath`。
LocalLibraryComicItem _localNhItem({
  required String itemId,
  required String originalId,
  required String name,
  required List<String> artists,
  required String coverPath,
}) =>
    LocalLibraryComicItem(
      itemId: 'local_library::$itemId',
      originalId: originalId,
      type: DownloadType.nhentai,
      name: name,
      subTitle: '',
      tags: const <String>[],
      sourceDisplayName: 'NHentai',
      fileSystemPath: '/tmp/$itemId',
      episodeFiles: const <int, List<String>>{},
      downloadedEps: const <int>[0],
      eps: const <String>['第一章'],
      localCoverPath: coverPath,
      localStorageExists: true,
      canDelete: true,
      aliases: const <String>[],
      sourceRowJson: jsonEncode(<String, dynamic>{
        'comicID': originalId.replaceFirst('nhentai', ''),
        'title': name,
        'tags': <String>[],
        'categorizedTags': <String, List<String>>{
          'Artists': artists,
          'Tags': <String>['single female'],
        },
      }),
    );

/// 测试用 `LocalLibraryComicItem`（JM）：作者从 `sourceRowJson.comic.author` 还原。
LocalLibraryComicItem _localJmItem({
  required String itemId,
  required String originalId,
  required String name,
  required String author,
  required String coverPath,
}) =>
    LocalLibraryComicItem(
      itemId: 'local_library::$itemId',
      originalId: originalId,
      type: DownloadType.jm,
      name: name,
      subTitle: '',
      tags: const <String>[],
      sourceDisplayName: '禁漫',
      fileSystemPath: '/tmp/$itemId',
      episodeFiles: const <int, List<String>>{},
      downloadedEps: const <int>[1],
      eps: const <String>['第一章'],
      localCoverPath: coverPath,
      localStorageExists: true,
      canDelete: true,
      aliases: const <String>[],
      sourceRowJson: jsonEncode(<String, dynamic>{
        'comic': <String, dynamic>{
          'id': originalId.replaceFirst('jm', ''),
          'name': name,
          'author': <String>[author],
          'tags': <String>[],
        },
        'downloadedChapters': <int>[1],
        'epNames': <String>[],
      }),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    resetTagTranslationsForTesting();
    setTagTranslationsForTesting(const <String, Map<String, String>>{
      'parody': {'blue archive': '蔚蓝档案'},
      'character': {'mari iochi': '伊落玛丽'},
      'cosplayer': {'ai lei jiang': '少女映画'},
    });
  });

  tearDown(resetTagTranslationsForTesting);

  group('LocalSearchController 建议', () {
    test('标签建议生成值/译文/namespace，作者条目保留前缀并标记', () {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      addTearDown(controller.dispose);
      controller.setTagTranslationsReady(true);
      controller.setChips(const <String>[
        '作者: 少女映画',
        'parody:blue archive',
        'character:mari iochi',
      ]);

      controller.updateSuggestions('蔚蓝');
      expect(controller.suggestions, hasLength(1));
      final tag = controller.suggestions.single;
      expect(tag.namespace, 'parody');
      expect(tag.value, 'blue archive');
      expect(tag.cn, '蔚蓝档案');
      expect(tag.isAuthor, isFalse);
      expect(tag.preferredText, '蔚蓝档案');

      controller.updateSuggestions('少女');
      final author = controller.suggestions.single;
      expect(author.isAuthor, isTrue);
      expect(author.namespace, '作者');
      expect(author.value, '作者: 少女映画');
      expect(author.authorName, '少女映画');
    });

    test('建议入口先剥引号再匹配（详情页带入的在线语法）', () {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      addTearDown(controller.dispose);
      controller.setTagTranslationsReady(true);
      controller.setChips(const <String>['parody:blue archive']);

      controller.updateSuggestions('"蔚蓝"');
      expect(controller.suggestions.single.value, 'blue archive');
    });
  });

  group('LocalSearchController 搜索', () {
    test('底层契约：自动别名走 tagAliasesForTag，显式空别名不被自动反查吃掉', () async {
      // 控制器不感知调用方是谁：传 `const []` 就抑制自动反查（作者点击在页面层
      // 已改为传 artist 别名，但该底层契约仍保留，防止将来误删）。
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      addTearDown(controller.dispose);
      controller.setTagTranslationsReady(true);
      final queries = <LocalSearchQuery>[];
      controller.onSearch = queries.add;

      await controller.search(keyword: ' "蔚蓝档案" ');
      expect(queries.single.keyword, '蔚蓝档案');
      expect(queries.single.aliases, contains('blue archive'));
      expect(queries.single.aliasesExplicit, isFalse);
      expect(controller.lastAliases, isNull);

      await controller.search(keyword: '少女映画', aliases: const <String>[]);
      expect(queries.last.aliases, isEmpty);
      expect(queries.last.aliasesExplicit, isTrue);
      expect(controller.lastSubmittedAliases, isEmpty);
    });

    test('智能匹配关闭不拆首词，开启后补出 mari', () async {
      final queries = <LocalSearchQuery>[];
      final off = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
        smartMatchEnabled: () => false,
      );
      addTearDown(off.dispose);
      off.setTagTranslationsReady(true);
      off.onSearch = queries.add;
      await off.search(keyword: '伊落玛丽');
      expect(queries.last.aliases, isNot(contains('mari')));

      final on = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
        smartMatchEnabled: () => true,
      );
      addTearDown(on.dispose);
      on.setTagTranslationsReady(true);
      on.onSearch = queries.add;
      await on.search(keyword: '伊落玛丽');
      expect(queries.last.aliases, contains('mari'));
      expect(queries.last.aliases, contains('mari iochi'));
    });

    test('replayLastSearch 按当前标签表重放，空表时算出空别名', () async {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      addTearDown(controller.dispose);
      final queries = <LocalSearchQuery>[];
      controller.onSearch = queries.add;

      // 表未就绪：不反查。
      await controller.search(keyword: '蔚蓝档案');
      expect(queries.single.aliases, isEmpty);
      expect(controller.lastAliases, isNull);

      // 表就绪后重放：按新表重新推导。
      controller.setTagTranslationsReady(true);
      await controller.replayLastSearch();
      expect(queries.last.keyword, '蔚蓝档案');
      expect(queries.last.aliases, contains('blue archive'));
      expect(controller.lastAliases, isNull);
    });
  });

  group('LocalSearchSuggestionList', () {
    testWidgets('值/译文与分类、作者条目的结构与点击回调', (tester) async {
      LocalSearchSuggestion? tapped;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 400,
              child: LocalSearchSuggestionList(
                items: const <LocalSearchSuggestion>[
                  LocalSearchSuggestion(
                    namespace: 'parody',
                    value: 'blue archive',
                    cn: '蔚蓝档案',
                  ),
                  LocalSearchSuggestion(
                    namespace: '作者',
                    value: '作者: 少女映画',
                    isAuthor: true,
                  ),
                ],
                onTap: (value) => tapped = value,
                maxHeight: 240,
              ),
            ),
          ),
        ),
      );

      expect(find.text('blue archive'), findsOneWidget);
      expect(find.text('蔚蓝档案'), findsOneWidget);
      expect(find.text('parody · 原作'), findsOneWidget);
      expect(find.text('作者: 少女映画'), findsOneWidget);
      expect(find.text('作者'), findsOneWidget);

      await tester.tap(find.text('blue archive'));
      expect(tapped?.value, 'blue archive');
    });
  });

  group('LocalSearchSuggestionList 值/译文自适应布局', () {
    Future<void> pumpList(WidgetTester tester, double width) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: width,
                height: 400,
                child: LocalSearchSuggestionList(
                  items: const <LocalSearchSuggestion>[
                    LocalSearchSuggestion(
                      namespace: 'character',
                      value: 'kikyou kiryuu',
                      cn: '桐生桔梗',
                    ),
                  ],
                  onTap: (_) {},
                  maxHeight: 200,
                ),
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('宽度充足时值/译文同一行，分类单独一行', (tester) async {
      await pumpList(tester, 600);
      final valueCenter = tester.getCenter(find.text('kikyou kiryuu')).dy;
      final cnCenter = tester.getCenter(find.text('桐生桔梗')).dy;
      expect(cnCenter, moreOrLessEquals(valueCenter, epsilon: 0.5),
          reason: '第一行必须是「值 + 译文」并排，而不是译文另起一行');
      final categoryTop = tester.getTopLeft(find.text('character · 角色')).dy;
      expect(categoryTop, greaterThan(cnCenter),
          reason: '`namespace · 分类` 始终单独占一行，不参与并排');
    });

    testWidgets('宽度不足时译文自动换行到下一行', (tester) async {
      await pumpList(tester, 120);
      final valueTop = tester.getTopLeft(find.text('kikyou kiryuu')).dy;
      final cnTop = tester.getTopLeft(find.text('桐生桔梗')).dy;
      expect(cnTop, greaterThan(valueTop),
          reason: '宽度不够时 Wrap 必须把译文换到下一行，不能溢出');
    });
  });

  group('DownloadPageLogic 接入共享控制器', () {
    test('搜索框打开即准备建议，输入经 280ms 防抖走共享匹配核心', () async {
      final savedSmartMatch = appdata.localSearchSmartMatch;
      appdata.localSearchSmartMatch = false;
      addTearDown(() => appdata.localSearchSmartMatch = savedSmartMatch);
      final logic = DownloadPageLogic();
      addTearDown(logic.dispose);
      final item = NhentaiDownloadedComic(
        comicID: 'nh-1',
        title: 'Blue Archive work',
        tagList: const ['parody:blue archive'],
      );
      logic.baseComics = <DownloadedItem>[item];
      logic.toggleSearchMode();
      expect(logic.searchMode, isTrue);
      expect(
        logic.searchController.triggerMode,
        LocalSearchTriggerMode.debounce,
      );
      expect(logic.searchController.chipsReady, isTrue);

      logic.searchController.setText('parody:"blue archive"');
      await logic.searchController.search(keyword: 'parody:"blue archive"');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(logic.comics.map((e) => e.id), <String>[item.id]);

      await logic.searchController.search(keyword: 'nonexistent');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(logic.comics, isEmpty);

      await logic.searchController.search(keyword: '');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(logic.comics.map((e) => e.id), <String>[item.id]);
    });
  });

  group('LocalSearchField 触发模式', () {
    testWidgets('submit：输入不搜索，回车才搜索', (tester) async {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      final queries = <LocalSearchQuery>[];
      controller.onSearch = queries.add;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              title: LocalSearchField(controller: controller),
            ),
          ),
        ),
      );
      addTearDown(controller.dispose);

      await tester.enterText(find.byType(TextField), 'blue');
      await tester.pump(const Duration(milliseconds: 400));
      expect(queries, isEmpty);

      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
      expect(queries, hasLength(1));
      expect(queries.single.keyword, 'blue');
    });

    testWidgets('debounce：280ms 合并窗口结束才搜索', (tester) async {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.debounce,
      );
      final queries = <LocalSearchQuery>[];
      controller.onSearch = queries.add;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              title: LocalSearchField(controller: controller),
            ),
          ),
        ),
      );
      addTearDown(controller.dispose);

      await tester.enterText(find.byType(TextField), 'blue');
      await tester.pump(const Duration(milliseconds: 279));
      expect(queries, isEmpty);

      await tester.pump(const Duration(milliseconds: 2));
      expect(queries, hasLength(1));
      expect(queries.single.keyword, 'blue');

      // 清空输入也走防抖，并按空关键词通知页面恢复完整列表。
      await tester.enterText(find.byType(TextField), '');
      await tester.pump(const Duration(milliseconds: 300));
      expect(queries.last.keyword, isEmpty);
    });

    testWidgets('建议浮层：输入后出现建议，点击后填充并立即搜索', (tester) async {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.debounce,
      );
      final queries = <LocalSearchQuery>[];
      controller.onSearch = queries.add;
      controller.setTagTranslationsReady(true);
      controller.setChips(const <String>['parody:blue archive']);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              title: LocalSearchField(
                controller: controller,
                onSuggestionTap: (suggestion) {
                  controller.setText(suggestion.preferredText);
                  controller.search(keyword: suggestion.preferredText);
                },
              ),
            ),
          ),
        ),
      );
      addTearDown(controller.dispose);

      await tester.enterText(find.byType(TextField), '蔚蓝');
      await tester.pump();
      expect(find.text('blue archive'), findsOneWidget);
      expect(find.text('parody · 原作'), findsOneWidget);

      await tester.tap(find.text('blue archive'));
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '蔚蓝档案',
      );
      expect(queries.last.keyword, '蔚蓝档案');
    });

    testWidgets('debounce 搜索执行后建议面板持续可见（不闪现消失）', (tester) async {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.debounce,
      );
      final queries = <LocalSearchQuery>[];
      controller.onSearch = queries.add;
      controller.setTagTranslationsReady(true);
      controller.setChips(const <String>['parody:blue archive']);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              title: LocalSearchField(controller: controller),
            ),
          ),
        ),
      );
      addTearDown(controller.dispose);

      await tester.enterText(find.byType(TextField), '蔚蓝');
      await tester.pump();
      expect(find.byType(LocalSearchSuggestionList), findsOneWidget);

      // 280ms 防抖窗口结束 → 执行搜索。建议面板必须仍在：旧实现会在
      // `_executeSearch` 里清空建议，导致用户看到「闪一下就消失」。
      await tester.pump(const Duration(milliseconds: 300));
      expect(queries, hasLength(1));
      expect(find.byType(LocalSearchSuggestionList), findsOneWidget,
          reason: 'debounce 搜索不能把建议面板清掉');
      expect(find.text('blue archive'), findsOneWidget);

      // 连续多帧也不能消失（OverlayPortal show/hide 不能互相打架）。
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(find.text('blue archive'), findsOneWidget);
    });

    testWidgets('建议浮层整体右移，不贴输入框左边缘且不超出右边缘', (tester) async {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      controller.setTagTranslationsReady(true);
      controller.setChips(const <String>['parody:blue archive']);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              title: LocalSearchField(controller: controller),
            ),
          ),
        ),
      );
      addTearDown(controller.dispose);

      await tester.enterText(find.byType(TextField), '蔚蓝');
      await tester.pump();

      final fieldRect = tester.getRect(find.byType(TextField));
      final panelRect = tester.getRect(find.byType(LocalSearchSuggestionList));
      // 第二批真机反馈：宽度保持「输入宽 − 基准内边距」不变，整体右移基准值的
      // 50%——左内边距 = 基准 × 1.5，右缘比输入框右缘多出基准 × 0.5。
      final inset = (fieldRect.width * 0.06).clamp(12.0, 24.0).toDouble();
      expect(panelRect.width, moreOrLessEquals(fieldRect.width - inset, epsilon: 0.5),
          reason: '宽度保持「输入宽 − 内边距」不变');
      expect(panelRect.left, moreOrLessEquals(fieldRect.left + inset * 1.5, epsilon: 0.5),
          reason: '整体右移：左内边距为基准的 1.5 倍，不贴住左侧封面/chips');
      expect(panelRect.right, moreOrLessEquals(fieldRect.right + inset * 0.5, epsilon: 0.5),
          reason: '右缘比输入框右缘多出 0.5×基准，换右侧留白减半');
      expect(panelRect.right, lessThanOrEqualTo(800),
          reason: '仍不能超出屏幕右侧');
    });
  });

  group('已下载页多选态快捷收藏入口', () {
    testWidgets('顶栏快捷收藏与删除 FAB 上方的收藏 FAB 都只在多选态显示', (tester) async {
      // 给条目一个真实存在的封面文件：测试环境下载根目录未初始化，
      // 否则 `coverFor` 会走到 `DownloadManager._comicPath` 的 null check。
      final cover = File(
          '${Directory.systemTemp.path}/pk45fix_cover_${DateTime.now().microsecondsSinceEpoch}.png')
        ..writeAsBytesSync(const <int>[
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
          0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ]);
      addTearDown(() {
        if (cover.existsSync()) cover.deleteSync();
      });

      await tester.pumpWidget(
        const MaterialApp(home: DownloadPage(forceLocal: true)),
      );
      await tester.pump();
      final logic = StateController.find<DownloadPageLogic>();

      // 非多选态不显示（用户 2026-12-02 明确要求）。
      expect(
          find.byKey(const ValueKey('download-appbar-favorite')), findsNothing);
      expect(find.byKey(const ValueKey('download-favorite-fab')), findsNothing);

      logic.comics = <DownloadedItem>[
        CustomDownloadedItem(
          downloadedEps: const <int>[1],
          id: 'jm45fix',
          name: '收藏入口测试',
          subTitle: '作者',
          tags: const <String>[],
          sourceKey: 'jm',
          sourceName: 'JM',
          cover: cover.path,
          comicId: 'jm45fix',
        ),
      ];
      logic.baseComics = List<DownloadedItem>.of(logic.comics);
      logic.selected = <bool>[true];
      logic.selectedNum = 1;
      logic.selecting = true;
      logic.update();
      // Scaffold 的 FAB 切换有过渡动画；等旧 FAB 退场后再断言唯一性。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(
        find.byKey(const ValueKey('download-appbar-favorite')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('download-favorite-fab')),
        findsOneWidget,
      );
      expect(find.byTooltip('添加至本地收藏'), findsNWidgets(2));

      final favoriteFab =
          tester.getRect(find.byKey(const ValueKey('download-favorite-fab')));
      final deleteFab =
          tester.getRect(find.byIcon(Icons.delete_forever_outlined).last);
      expect(favoriteFab.bottom, lessThanOrEqualTo(deleteFab.top),
          reason: '收藏 FAB 必须叠在删除 FAB 上方');
      expect(tester.takeException(), isNull);
    });
  });


  group('建议浮层最大高度（第二批真机反馈）', () {
    testWidgets('最大高度为 480（原 320 × 1.5）', (tester) async {
      final controller = LocalSearchController(
        triggerMode: LocalSearchTriggerMode.submit,
      );
      controller.setTagTranslationsReady(true);
      controller.setChips(const <String>['parody:blue archive']);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              title: LocalSearchField(controller: controller),
            ),
          ),
        ),
      );
      addTearDown(controller.dispose);

      expect(
        tester.widget<LocalSearchField>(find.byType(LocalSearchField))
            .maxSuggestionHeight,
        480,
      );
      await tester.enterText(find.byType(TextField), '蔚蓝');
      await tester.pump();
      expect(
        tester
            .widget<LocalSearchSuggestionList>(
                find.byType(LocalSearchSuggestionList))
            .maxHeight,
        480,
      );
    });
  });

  group('已下载页标签翻译表接入（第二批真机反馈）', () {
    test('加载标签表后中文关键词按别名命中、中文输入出建议', () async {
      appdata.localSearchSmartMatch = false;
      addTearDown(() => appdata.localSearchSmartMatch = false);
      final logic = DownloadPageLogic();
      addTearDown(logic.dispose);
      final item = NhentaiDownloadedComic(
        comicID: 'nh-zh-second-batch-1',
        title: 'Mari work',
        tagList: const <String>['character:mari iochi'],
      );
      logic.baseComics = <DownloadedItem>[item];
      logic.toggleSearchMode();

      expect(logic.searchController.tagTranslationsReady, isFalse,
          reason: '加载前控制器未就绪（此前已下载页从未加载标签表）');
      logic.ensureSearchTagTranslationsLoaded();
      await Future<void>.delayed(Duration.zero);
      expect(logic.searchController.tagTranslationsReady, isTrue);

      logic.searchController.updateSuggestions('伊落');
      expect(
        logic.searchController.suggestions.map((s) => s.value),
        contains('mari iochi'),
        reason: '中文输入应给出英文 key + 中文译文建议',
      );

      logic.searchController.setText('伊落玛丽');
      await logic.searchController.search(keyword: '伊落玛丽');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(logic.comics.map((e) => e.id), <String>[item.id],
          reason: '中文译名应经别名反查命中英文标签条目');
    });

    test('标签表晚到/替换后按 tagTranslationChanges 重放上次搜索', () async {
      appdata.localSearchSmartMatch = false;
      addTearDown(() => appdata.localSearchSmartMatch = false);
      final logic = DownloadPageLogic();
      addTearDown(logic.dispose);
      final item = NhentaiDownloadedComic(
        comicID: 'nh-zh-second-batch-2',
        title: 'late table work',
        tagList: const <String>['character:akari hoshino'],
      );
      logic.baseComics = <DownloadedItem>[item];
      logic.toggleSearchMode();
      logic.ensureSearchTagTranslationsLoaded();
      await Future<void>.delayed(Duration.zero);

      logic.searchController.setText('星野阿卡莉');
      await logic.searchController.search(keyword: '星野阿卡莉');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(logic.comics, isEmpty, reason: '表里没有该译名时只剩标题字面匹配');

      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'character': <String, String>{'akari hoshino': '星野阿卡莉'},
      });
      tagTranslationChanges.value++;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(logic.comics.map((e) => e.id), <String>[item.id],
          reason: '表晚到后应自动按新表重算别名并重放上次搜索');
    });
  });

  group('已下载页作者建议点击（45 §14 新契约）', () {
    testWidgets('点作者建议带出 artist 别名，NH 与 JM 同时命中', (tester) async {
      final cover = File(
          '${Directory.systemTemp.path}/pk45cjk_cover_${DateTime.now().microsecondsSinceEpoch}.png')
        ..writeAsBytesSync(const <int>[
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
          0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ]);
      addTearDown(() {
        if (cover.existsSync()) cover.deleteSync();
      });
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'artist': <String, String>{'nagase tooru': '長瀬 徹'},
      });
      addTearDown(resetTagTranslationsForTesting);
      appdata.localSearchSmartMatch = false;
      addTearDown(() => appdata.localSearchSmartMatch = false);

      // 已下载页真实拿到的类型是 LocalLibraryComicItem：作者/分类桶在
      // sourceRowJson 里；封面给真实临时文件，避免 coverFor 触碰未初始化的下载根。
      // itemId 不用 `local_download::` 托管前缀：托管分支的封面解析依赖
      // `App.dataPath`（widget 测试未初始化 App）；非托管本地条目走
      // `localCoverPath → FileImage` 快路径，不触达该管线。
      final nh = LocalLibraryComicItem(
        itemId: 'local_library::nhentai1',
        originalId: 'nhentai1',
        type: DownloadType.nhentai,
        name: 'Nagase Tooru no Eromanga-teki na Seikatsu',
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: 'NHentai',
        fileSystemPath: '/tmp/nh1',
        episodeFiles: const <int, List<String>>{},
        downloadedEps: const <int>[0],
        eps: const <String>['第一章'],
        localCoverPath: cover.path,
        localStorageExists: true,
        canDelete: true,
        aliases: const <String>[],
        sourceRowJson: jsonEncode(<String, dynamic>{
          'comicID': '1',
          'title': 'Nagase Tooru no Eromanga-teki na Seikatsu',
          'tags': <String>['single female'],
          'categorizedTags': <String, List<String>>{
            'Artists': <String>['nagase tooru'],
            'Tags': <String>['single female'],
          },
        }),
      );
      final jm = LocalLibraryComicItem(
        itemId: 'local_library::jm1466163',
        originalId: 'jm1466163',
        type: DownloadType.jm,
        name: '[白杨汉化组] [長瀬彻] 猫耳としっぽ',
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: '禁漫',
        fileSystemPath: '/tmp/jm1',
        episodeFiles: const <int, List<String>>{},
        downloadedEps: const <int>[1],
        eps: const <String>['第一章'],
        localCoverPath: cover.path,
        localStorageExists: true,
        canDelete: true,
        aliases: const <String>[],
        sourceRowJson: jsonEncode(<String, dynamic>{
          'comic': <String, dynamic>{
            'id': '1466163',
            'name': '[白杨汉化组] [長瀬彻] 猫耳としっぽ',
            'author': <String>['长濑彻'],
            'tags': <String>[],
          },
          'downloadedChapters': <int>[1],
          'epNames': <String>[],
        }),
      );

      await tester.pumpWidget(
        const MaterialApp(home: DownloadPage(forceLocal: true)),
      );
      await tester.pump();
      final logic = StateController.find<DownloadPageLogic>();
      logic.baseComics = <DownloadedItem>[nh, jm];
      logic.comics = <DownloadedItem>[nh, jm];
      // 页面卡片按 `logic.selected[index]` 取选中态：手工注入 comics 时同步长度。
      logic.resetSelected(logic.comics.length);
      logic.toggleSearchMode();
      await tester.pump();
      await tester.pump();
      logic.ensureSearchTagTranslationsLoaded();
      await tester.pump();

      await tester.enterText(find.byType(TextField), '長瀬');
      await tester.pump();
      expect(find.text('作者: 长濑彻'), findsOneWidget);
      expect(find.text('作者: nagase tooru'), findsOneWidget);

      await tester.tap(find.text('作者: 长濑彻'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));

      expect(logic.searchController.lastSubmittedKeyword, '长濑彻');
      expect(
        logic.searchController.lastSubmittedAliases,
        contains('nagase tooru'),
        reason: '作者名命中 artist 表时应带出 artist 别名，而非空别名',
      );
      expect(
        logic.comics.map((e) => e.id),
        containsAll(<String>[nh.id, jm.id]),
        reason: 'NH（经 artist 别名）与 JM（经折叠+别名）应同时命中',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('表未就绪时点作者，表就绪后重放按最新表重算 artist 别名', (tester) async {
      _installEmptyTagAssetsMock();
      resetTagTranslationsForTesting();
      addTearDown(resetTagTranslationsForTesting);
      appdata.localSearchSmartMatch = false;
      addTearDown(() => appdata.localSearchSmartMatch = false);

      final cover = File(
          '${Directory.systemTemp.path}/pk45cjk_late_cover_${DateTime.now().microsecondsSinceEpoch}.png')
        ..writeAsBytesSync(const <int>[
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
          0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ]);
      addTearDown(() {
        if (cover.existsSync()) cover.deleteSync();
      });

      // itemId 不用 `local_download::` 托管前缀，避免 cover 解析触碰
      // 未初始化的 `App.dataPath`（只影响 widget 测试构造）。
      final nh = LocalLibraryComicItem(
        itemId: 'local_library::nhentai1',
        originalId: 'nhentai1',
        type: DownloadType.nhentai,
        name: 'Nagase Tooru no Eromanga-teki na Seikatsu',
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: 'NHentai',
        fileSystemPath: '/tmp/nh1',
        episodeFiles: const <int, List<String>>{},
        downloadedEps: const <int>[0],
        eps: const <String>['第一章'],
        localCoverPath: cover.path,
        localStorageExists: true,
        canDelete: true,
        aliases: const <String>[],
        sourceRowJson: jsonEncode(<String, dynamic>{
          'comicID': '1',
          'title': 'Nagase Tooru no Eromanga-teki na Seikatsu',
          'tags': <String>['single female'],
          'categorizedTags': <String, List<String>>{
            'Artists': <String>['nagase tooru'],
            'Tags': <String>['single female'],
          },
        }),
      );
      final jm = LocalLibraryComicItem(
        itemId: 'local_library::jm1466163',
        originalId: 'jm1466163',
        type: DownloadType.jm,
        name: '[白杨汉化组] [長瀬彻] 猫耳としっぽ',
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: '禁漫',
        fileSystemPath: '/tmp/jm1',
        episodeFiles: const <int, List<String>>{},
        downloadedEps: const <int>[1],
        eps: const <String>['第一章'],
        localCoverPath: cover.path,
        localStorageExists: true,
        canDelete: true,
        aliases: const <String>[],
        sourceRowJson: jsonEncode(<String, dynamic>{
          'comic': <String, dynamic>{
            'id': '1466163',
            'name': '[白杨汉化组] [長瀬彻] 猫耳としっぽ',
            'author': <String>['长濑彻'],
            'tags': <String>[],
          },
          'downloadedChapters': <int>[1],
          'epNames': <String>[],
        }),
      );

      await tester.pumpWidget(
        const MaterialApp(home: DownloadPage(forceLocal: true)),
      );
      await tester.pump();
      final logic = StateController.find<DownloadPageLogic>();
      logic.baseComics = <DownloadedItem>[nh, jm];
      logic.comics = <DownloadedItem>[nh, jm];
      logic.resetSelected(logic.comics.length);
      logic.toggleSearchMode();
      // 等空表（mock assets）加载完成：此时 artist 反查为空。
      for (var i = 0;
          i < 12 && !logic.searchController.tagTranslationsReady;
          i++) {
        await tester.pump();
      }
      expect(logic.searchController.tagTranslationsReady, isTrue,
          reason: '空表加载应完成');
      await tester.pump();

      await tester.enterText(find.byType(TextField), '長瀬');
      await tester.pump();
      expect(find.text('作者: 长濑彻'), findsOneWidget);
      expect(find.text('作者: nagase tooru'), findsNothing,
          reason: '空表下翻译逆查不出 nagase tooru');

      await tester.tap(find.text('作者: 长濑彻'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(logic.searchController.lastWasAuthorClick, isTrue);
      expect(logic.searchController.lastSubmittedAliases, isEmpty);
      expect(logic.comics.map((e) => e.id), contains(jm.id));
      expect(logic.comics.map((e) => e.id), isNot(contains(nh.id)),
          reason: '表为空时 NH 只能靠 artist 别名，此时应未命中');

      // 提供 artist 表 + 广播：页面重放应重算 authorAliasesForName。
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'artist': <String, String>{'nagase tooru': '長瀬 徹'},
      });
      tagTranslationChanges.value++;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));

      expect(
        logic.searchController.lastSubmittedAliases,
        contains('nagase tooru'),
        reason: '表晚到后重放必须重算 artist 别名，不能沿用点击时的空列表',
      );
      expect(logic.searchController.lastWasAuthorClick, isTrue);
      expect(
        logic.comics.map((e) => e.id),
        containsAll(<String>[nh.id, jm.id]),
        reason: '重放后 NH（经 artist 别名）与 JM 应同时命中',
      );
      expect(tester.takeException(), isNull);
    });

    Future<void> runUppercaseAuthorLateTableReplay(
      WidgetTester tester, {
      required String author,
      required String jmAuthor,
      required Map<String, String> artistTable,
      required List<String> expectedAliases,
    }) async {
      _installEmptyTagAssetsMock();
      resetTagTranslationsForTesting();
      addTearDown(resetTagTranslationsForTesting);
      appdata.localSearchSmartMatch = false;
      addTearDown(() => appdata.localSearchSmartMatch = false);
      final cover = File(
          '${Directory.systemTemp.path}/pk45cjk_upper_${DateTime.now().microsecondsSinceEpoch}.png')
        ..writeAsBytesSync(const <int>[
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
          0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ]);
      addTearDown(() {
        if (cover.existsSync()) cover.deleteSync();
      });
      final nh = _localNhItem(
        itemId: 'nhentai1',
        originalId: 'nhentai1',
        name: 'NH work',
        artists: <String>[author],
        coverPath: cover.path,
      );
      final jm = _localJmItem(
        itemId: 'jm1466163',
        originalId: 'jm1466163',
        name: '[白杨汉化组] 猫耳としっぽ',
        author: jmAuthor,
        coverPath: cover.path,
      );
      await tester.pumpWidget(
        const MaterialApp(home: DownloadPage(forceLocal: true)),
      );
      await tester.pump();
      final logic = StateController.find<DownloadPageLogic>();
      logic.baseComics = <DownloadedItem>[nh, jm];
      logic.comics = <DownloadedItem>[nh, jm];
      logic.resetSelected(logic.comics.length);
      logic.toggleSearchMode();
      for (var i = 0;
          i < 12 && !logic.searchController.tagTranslationsReady;
          i++) {
        await tester.pump();
      }
      expect(logic.searchController.tagTranslationsReady, isTrue,
          reason: '空表加载应完成');
      await tester.pump();

      await tester.enterText(find.byType(TextField), author);
      await tester.pump();
      expect(find.text('作者: $author'), findsOneWidget);
      await tester.tap(find.text('作者: $author'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(logic.searchController.lastWasAuthorClick, isTrue);
      expect(logic.searchController.lastSubmittedAliases, isEmpty);
      expect(logic.comics.map((e) => e.id), contains(nh.id),
          reason: '空表时仍可按作者字面命中 NH');
      expect(logic.comics.map((e) => e.id), isNot(contains(jm.id)),
          reason: '空表时 JM 只能靠 artist 别名，此时应未命中');

      setTagTranslationsForTesting(<String, Map<String, String>>{
        'artist': artistTable,
      });
      tagTranslationChanges.value++;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));

      expect(
        logic.searchController.lastSubmittedAliases,
        containsAll(expectedAliases),
        reason: '大写作者也应按最新表重算 artist 别名（不能因大小写差异回落通用别名）',
      );
      expect(logic.searchController.lastWasAuthorClick, isTrue);
      expect(
        logic.comics.map((e) => e.id),
        containsAll(<String>[nh.id, jm.id]),
        reason: '重放后 NH 与 JM（经 artist 别名）应同时命中',
      );
      expect(tester.takeException(), isNull);
    }

    testWidgets('大写作者 URAN：空表点击 → 注入表广播 → 重放含 artist 别名且两本均中',
        (tester) async {
      await runUppercaseAuthorLateTableReplay(
        tester,
        author: 'URAN',
        jmAuthor: '雨兰',
        artistTable: const <String, String>{'uran': 'URAN | 雨兰'},
        expectedAliases: const <String>['uran', '雨兰'],
      );
    });

    testWidgets('大写作者 Nagase Tooru：空表点击 → 注入表广播 → 两本均中',
        (tester) async {
      await runUppercaseAuthorLateTableReplay(
        tester,
        author: 'Nagase Tooru',
        jmAuthor: '长濑彻',
        artistTable: const <String, String>{'nagase tooru': '長瀬 徹'},
        expectedAliases: const <String>['nagase tooru', '長瀬 徹'],
      );
    });

    test('reload 重放收口：作者点击后表/数据换批，replaySearchAfterReload 仍按 artist 别名重过滤',
        () async {
      resetTagTranslationsForTesting();
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'artist': <String, String>{'uran': 'URAN'},
      });
      addTearDown(resetTagTranslationsForTesting);
      appdata.localSearchSmartMatch = false;
      addTearDown(() => appdata.localSearchSmartMatch = false);
      final logic = DownloadPageLogic();
      addTearDown(logic.dispose);
      final nh = _localNhItem(
        itemId: 'nhentai1',
        originalId: 'nhentai1',
        name: 'NH work',
        artists: const <String>['URAN'],
        coverPath: '',
      );
      final jm = _localJmItem(
        itemId: 'jm1466163',
        originalId: 'jm1466163',
        name: '[白杨汉化组] 猫耳としっぽ',
        author: '雨兰',
        coverPath: '',
      );
      logic.baseComics = <DownloadedItem>[nh, jm];
      logic.toggleSearchMode();
      await logic.searchController.search(keyword: 'URAN', authorClick: true);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(logic.searchController.lastWasAuthorClick, isTrue);
      expect(
        logic.searchController.lastSubmittedAliases,
        containsAll(<String>['uran', 'URAN']),
      );
      expect(
        logic.comics.map((e) => e.id),
        <String>[nh.id],
        reason: '初次表只有 URAN：JM（雨兰）不应命中',
      );

      // 模拟 reload：表已更新（URAN | 雨兰）且 baseComics 换批（这里同批）；
      // `_reloadContent` 在换完 baseComics 后调用的就是 replaySearchAfterReload。
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'artist': <String, String>{'uran': 'URAN | 雨兰'},
      });
      logic.baseComics = <DownloadedItem>[nh, jm];
      logic.replaySearchAfterReload();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(logic.searchController.lastWasAuthorClick, isTrue);
      expect(
        logic.searchController.lastSubmittedAliases,
        containsAll(<String>['uran', '雨兰']),
        reason: 'reload 重放必须按最新表重算 artist 别名',
      );
      expect(
        logic.comics.map((e) => e.id),
        containsAll(<String>[nh.id, jm.id]),
        reason: '若 reload 回落通用 find(force:true)，URAN | 雨兰 整串别名无法拆词命中 JM',
      );
    });
  });
}
