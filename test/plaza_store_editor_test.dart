import 'dart:convert';
import 'dart:io';
import 'dart:ffi' show DynamicLibrary;
import 'package:sqlite3/open.dart';
import 'package:flutter/material.dart';
import 'package:picakeep/pages/share_plaza/plaza_page.dart';
import 'package:picakeep/pages/share_plaza/plaza_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/pages/share_plaza/plaza_editor.dart';
import 'package:picakeep/pages/share_plaza/plaza_store.dart';

PlazaJson sample(String source, String id, {List<String> tags = const []}) => {
      'sourceKey': source,
      'sourceComicId': id,
      'title': '测试标题',
      'sourceTags': tags,
      'userNote': '不上传的备注',
      'userTags': ['自定义'],
      'coverPath': 'never-export',
      'localPath': 'not-for-sharing',
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));
  late Directory dir;
  late PlazaRules rules;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('pk-plaza-');
    await App.init(dataPathOverride: dir.path, cachePathOverride: dir.path);
    SharedPreferences.setMockInitialValues({});
    await PlazaPreferences.instance.load();

    rules = await PlazaRules.load();
  });
  tearDownAll(() async {
    PlazaStore.instance.dispose();
    await dir.delete(recursive: true);
  });

  test('分级共用来源词表，拒绝用户标签、翻译、缺字段及词边界误判', () {
    expect(
        rules.eligible({
          ...sample('ehentai', '1'),
          'sourceCategories': ['Non-H']
        }),
        isTrue);
    expect(
        rules.eligible({
          ...sample('ehentai', '1', tags: ['male:yaoi']),
          'sourceCategories': ['Non-H']
        }),
        isFalse);
    expect(
        rules.eligible(sample('picacg', '1', tags: ['無H內容', 'blue'])), isTrue);
    expect(
        rules.eligible(sample('picacg', '1', tags: ['無H內容', '人棍'])), isFalse);
    expect(
        rules.eligible(sample('picacg', '1', tags: ['無H內容', 'ＢＬ'])), isFalse);
    expect(
        rules.eligible({
          ...sample('picacg', '1'),
          'userTags': ['無H內容'],
          'translated': ['無H內容']
        }),
        isFalse);
    final p = {
      ...sample('pixiv', '1', tags: ['sky']),
      'xRestrict': 0
    };
    expect(rules.eligible(p), isFalse);
    expect(rules.eligible({...p, 'isMasked': false}), isTrue);
    expect(
        rules.eligible({
          ...p,
          'isMasked': false,
          'sourceTags': ['R-18G']
        }),
        isFalse);
    // 128 双端一致语料：繁简/日新字折叠、Pixiv users入り 边界与放行词。
    expect(
        rules.eligible(sample('picacg', '2', tags: ['无H内容', '一般'])), isTrue);
    expect(
        rules.eligible(sample('picacg', '3', tags: ['無H內容', '猟奇'])), isFalse);
    expect(
        rules.eligible(
            {...p, 'isMasked': false, 'sourceTags': ['BL1000users入り']}),
        isFalse);
    expect(
        rules.eligible(
            {...p, 'isMasked': false, 'sourceTags': ['NTR100users入り']}),
        isFalse);
    expect(
        rules.eligible({
          ...sample('ehentai', '2', tags: [
            'sm64',
            'bl2',
            'black',
            'asmr',
            'glasses',
            'maguro',
            '血液',
            '百合'
          ]),
          'sourceCategories': ['Non-H']
        }),
        isTrue);
    for (final k in ['jm', 'nhentai', 'third-party']) {
      expect(rules.eligible(sample(k, '1', tags: ['Non-H', '無H內容'])), isFalse);
    }
    expect(
        hasOnlineIdentity({'sourceKey': 'local_album', 'sourceComicId': '1'}),
        isFalse);
    expect(
        hasOnlineIdentity(
            {'sourceKey': 'jm', 'sourceComicId': 'declarative:inst:1'}),
        isFalse);
    expect(
        hasOnlineIdentity(
            {'sourceKey': 'jm', 'sourceComicId': 'js:custom_js_a:1'}),
        isFalse);
    expect(
        hasOnlineIdentity({'sourceKey': 'jm', 'sourceComicId': '../secret'}),
        isFalse);
  });

  test('草稿按身份去重，容量上限原子拒绝，本地字段和关闭的备注不传输', () {
    final draft = emptyDraft()..['title'] = '清单';
    addPlazaEntries(draft,
        [sample('picacg', '1'), sample('picacg', '1'), sample('ehentai', '1')]);
    expect(plazaRows(draft['items']), hasLength(2));
    expect(
        () => addPlazaEntries(
            draft, List.generate(99, (i) => sample('otherSource', '$i'))),
        throwsFormatException);
    expect(plazaRows(draft['items']), hasLength(2));
    final store = PlazaStore.instance;
    store.save(draft);
    store.dispose();
    final copy = store.read(draft['localId'])!;
    expect(jsonEncode(copy), isNot(contains('coverPath')));
    expect(jsonEncode(copy), isNot(contains('localPath')));
    expect(jsonEncode(copy), contains('不上传的备注'));
    expect(jsonEncode(plazaSnapshot(copy)), isNot(contains('不上传的备注')));
    copy['publishUserTags'] = true;
    expect(jsonEncode(plazaSnapshot(copy)), contains('不上传的备注'));
    addPlazaEntries(copy, [sample('picacg', 'local_work::x')]);
    expect(() => plazaSnapshot(copy), throwsFormatException);
    store.delete(copy['localId']);
    expect(store.read(copy['localId']), isNull);
  });

  test('两档磁盘缓存隔离，更新后失效', () {
    final store = PlazaStore.instance;
    store.cache('all_age', 'a', {
      'lists': [1]
    });
    store.cache('r18', 'b', {
      'lists': [1, 2]
    });
    store.dispose();
    expect(store.cached('all_age')!['body']['lists'], [1]);
    expect(store.cached('r18')!['etag'], 'b');
    store.invalidate();
    expect(store.cached('r18'), isNull);
  });

  test('广场会话和设备流凭据不进入结构化及文本日志', () {
    for (final key in [
      'sessionToken',
      'flow_token',
      'deviceCode',
      'user_code'
    ]) {
      expect(LogCredentialRedactor.redactText('$key=opaque'),
          isNot(contains('opaque')));
      expect(LogCredentialRedactor.redactCopy({key: 'opaque'}).toString(),
          isNot(contains('opaque')));
    }
  });

  testWidgets('打开新清单不写库，放弃修改不留记录，保存草稿无需登录', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Builder(
            builder: (context) => Scaffold(
                body: TextButton(
                    onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                            builder: (_) => PlazaEditor(emptyDraft(), rules))),
                    child: const Text('新建'))))));
    Future<void> start() async {
      await tester.tap(find.text('新建'));
      await tester.pumpAndSettle();
      expect(find.text('编辑清单'), findsOneWidget);
      await tester.enterText(find.byType(TextFormField).first, '草稿一');
      await tester.pump();
    }

    await start();
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('放弃修改'));
    await tester.pumpAndSettle();
    expect(await PlazaStore.instance.drafts(), isEmpty);
    await start();
    await tester.tap(find.text('保存草稿'));
    await tester.pumpAndSettle();
    expect((await PlazaStore.instance.drafts()).single['title'], '草稿一');
  });

  testWidgets('离线广场窄屏可用，默认不构建另一档，打开草稿无需授权', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(home: PlazaPage()));
    await tester.pumpAndSettle();
    expect(find.text('全年龄'), findsOneWidget);
    expect(find.text('R18'), findsNothing);
    expect(find.textContaining('配置服务地址'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('plaza-title')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('本地草稿'));
    await tester.pumpAndSettle();
    expect(find.text('新建清单'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('128：广场侧栏支持右滑全高展开与遮罩关闭', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(home: PlazaPage()));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('plaza-drawer-panel')), findsNothing);
    expect(find.byKey(const ValueKey('plaza-search-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('plaza-settings-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('plaza-sort-menu')), findsOneWidget);

    await tester.dragFrom(const Offset(40, 360), const Offset(220, 0));
    await tester.pumpAndSettle();
    final panel = find.byKey(const ValueKey('plaza-drawer-panel'));
    expect(panel, findsOneWidget);
    final rect = tester.getRect(panel);
    expect(rect.top, 0);
    expect(rect.bottom, 844);

    await tester.tapAt(const Offset(360, 420));
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('编辑器能展开纯本地条目，移除后仍保留草稿', (tester) async {
    final draft = emptyDraft();
    addPlazaEntries(draft, [sample('', '')]);
    await tester.pumpWidget(MaterialApp(home: PlazaEditor(draft, rules)));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('测试标题'), 240,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('测试标题'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byTooltip('移除作品'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('移除作品'));
    await tester.pumpAndSettle();
    expect(plazaRows(draft['items']), isEmpty);
  });

  testWidgets('公开缓存可离线进入详情和返回，发现栏随滚动恢复', (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const origin = 'https://plaza.example.invalid';
    await tester.runAsync(() => PlazaPreferences.instance.setEndpoint(origin));
    final data = <String, dynamic>{
      'title': '纸上城市',
      'description': '一个测试',
      'author': {'id': 'u', 'login': 'reader'},
      'likes': 2,
      'totalCount': 1,
      'permission': 'private',
      'listType': 1,
      'id': 'a'
    };
    final store = PlazaStore.instance;
    store.cache(
        '$origin/api/v1/lists?tier=all_age&section=hot&sort=latest', 'etag', {
      'lists': [
        for (var i = 0; i < 18; i++) {...data, 'id': 'd$i', 'title': '纸上城市 $i'}
      ],
    });
    store.cache('$origin/api/v1/lists/d0?tier=all_age', 'detail', {
      ...data,
      'id': 'd0',
      'items': [sample('', '')],
    });
    await tester.pumpWidget(const MaterialApp(home: PlazaPage()));
    await tester.pumpAndSettle();
    expect(find.text('纸上城市 0'), findsOneWidget);
    await tester.tap(find.text('纸上城市 0'));
    await tester.pumpAndSettle();
    expect(find.text('测试标题'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.drag(find.text('纸上城市 1'), const Offset(0, -420));
    await tester.pumpAndSettle();
    expect(find.text('Comiket').hitTestable(), findsNothing);
    await tester.dragFrom(const Offset(120, 230), const Offset(0, 160));
    await tester.pumpAndSettle();
    expect(find.text('Comiket').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => PlazaPreferences.instance.setEndpoint(''));
  });
}
