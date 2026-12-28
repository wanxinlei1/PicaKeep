/// Round 19 production-page workflow matrix. Only transport and destination
/// detail are fixtures: EH requests use its actual SearchPageData/session, and
/// the returned compact HTML runs through the actual EH parser. No real site,
/// account, install, platform IME or screen reader is used by these tests.
library;

import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/built_in/ehentai.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/favorite_query_display.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';
import 'package:picakeep/network/eh_network/eh_list_parsing.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_common/blocked_comic_placeholder.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/components/option_chip.dart';
import 'package:picakeep/pages/online_search/online_search_page.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/pages/online_search/search_options_form.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

typedef _Scenario = ({String name, Size size, double keyboardHeight});
const _viewports = <_Scenario>[
  (name: 'phone', size: Size(360, 800), keyboardHeight: 260),
  (name: 'landscape', size: Size(640, 360), keyboardHeight: 120),
  (name: 'desktop', size: Size(1280, 900), keyboardHeight: 300),
];
FlutterErrorDetails? _lastFlutterFailure;

/// Supplies the real EH adapter with encoded first/next addresses, parsed
/// metadata, and two distinct page identities. Empty covers avoid an unrelated
/// image transport mock. Destination is explicitly a navigation-only fixture.
class _EhWorkflow {
  final requests = <Uri>[];
  final parsed = <EhGalleryBrief>[];
  int detailOpens = 0;
  late final ComicSource source = ComicSource.named(
      key: 'ehentai',
      name: 'E-Hentai',
      requiresLogin: false,
      searchPageData: ehentai.searchPageData,
      comicPageBuilder: (comic) {
        detailOpens++;
        return Scaffold(
            appBar: AppBar(title: const Text('Fixture detail route')),
            body: Text('fixture-detail:${comic.id}'));
      });

  Future<Res<Galleries>> load(String address) async {
    final uri = Uri.parse(address);
    requests.add(uri);
    final page = uri.queryParameters['next'] == '2' ? 2 : 1;
    final next = uri
        .replace(queryParameters: {
          ...uri.queryParameters,
          'next': '2',
        })
        .toString()
        .replaceAll('&', '&amp;');
    final html = page == 2
        ? '<table class="itg gltc"><tr class="gtr0"><td><a href="/g/2/abcd/">'
            '<div class="glink">Fixture work 2</div></a></td></tr></table>'
        : '''<table class="itg gltc"><tr class="gtr0">
      <td><div class="cs">Manga</div></td>
      <td><div>2020-01-01 00:00</div>
      <div class="ir" style="background-position:-64px -21px"></div></td>
      <td><a href="/g/$page/abcd/"><div class="glink">Fixture work $page</div></a>
      <div class="gt" title="female:witch">witch</div>
      <div class="gt" title="artist:fixture artist">fixture artist</div>
      <div class="gt" title="language:english">english</div><div>20 pages</div></td>
      <td><a href="/uploader/fixture">fixture uploader</a></td>
      </tr></table>${page == 1 ? '<a id="dnext" href="$next">Next</a>' : ''}''';
    final list = parseEhGalleryList(html, responseUri: address);
    if (list.isParseFailure || list.galleries.length != 1) {
      debugPrint('EH workflow parser fixture failed: page=$page uri=$uri '
          'raw=${list.rawRowCount} failed=${list.failedRowCount} '
          'galleries=${list.galleries.length}');
      debugPrint(html);
    }
    // Transport runs inside a widget pointer callback. flutter_test's guarded
    // expect conflicts with that active callback and would be caught by the
    // production network error boundary. Validate fixture synchronously.
    expectSync(list.isParseFailure, isFalse);
    expectSync(list.galleries, hasLength(1));
    if (page == 1) {
      expectSync(list.next, isNotNull,
          reason: 'fixture page 1 must expose the real parsed continuation');
      expectSync(Uri.parse(list.next!).queryParameters['next'], '2');
    } else {
      expectSync(list.next, isNull);
    }
    parsed.addAll(list.galleries);
    return Res(Galleries()
      ..galleries = list.galleries
      ..next = list.next);
  }
}

/// Let genuine async persistence finish outside the widget fake clock before
/// starting the next UI action. This exercises the production event handlers.
Future<void> _activate(WidgetTester tester, Finder finder) async {
  await _reveal(tester, finder);
  await tester.pumpAndSettle();
  await tester.runAsync(() async {
    await tester.tap(finder);
    await Future<void>.delayed(const Duration(milliseconds: 40));
  });
  await tester.pumpAndSettle();
  _expectNoException(tester, '$finder');
}

Future<void> _semanticActivate(WidgetTester tester, Finder finder,
    {bool focus = false, _EhWorkflow? pageScenario}) async {
  final beforeEnabled = pageScenario == null
      ? null
      : tester.widget<IconButton>(finder).onPressed != null;
  try {
    await _reveal(tester, finder);
  } catch (_) {
    if (pageScenario != null) {
      _dumpPageState(tester, '$finder reveal failed', pageScenario,
          beforeEnabled: beforeEnabled,
          afterEnabled: tester.widget<IconButton>(finder).onPressed != null);
    }
    rethrow;
  }
  await tester.pumpAndSettle();
  var node = tester.getSemantics(finder);
  expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
  if (focus) {
    expect(node.getSemanticsData().hasAction(SemanticsAction.focus), isTrue);
    node.owner!.performAction(node.id, SemanticsAction.focus);
    await tester.pumpAndSettle();
    node = tester.getSemantics(finder);
  }
  await tester.runAsync(() async {
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await Future<void>.delayed(const Duration(milliseconds: 40));
  });
  await tester.pumpAndSettle();
  _expectNoException(tester, '$finder');
}

void _expectNoException(WidgetTester tester, String action) {
  final failure = tester.takeException();
  if (failure != null) {
    debugPrint('Round19 action failure: $action');
    if (failure is FlutterError) {
      debugPrint(failure.toStringDeep(minLevel: DiagnosticLevel.debug));
    } else {
      debugPrint('$failure');
    }
    final details = _lastFlutterFailure;
    if (details != null) {
      debugPrint(details.toString(minLevel: DiagnosticLevel.debug));
    }
    for (final text in tester.widgetList<Text>(find.byType(Text))) {
      final value = text.data ?? text.textSpan?.toPlainText() ?? '';
      if (value.contains('Expected:') || value.contains('Actual:')) {
        debugPrint('Actual search error: $value');
      }
    }
  }
  expect(failure, isNull, reason: action);
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    final vertical = find.byWidgetPredicate(
        (w) => w is Scrollable && w.axisDirection == AxisDirection.down);
    expect(vertical, findsWidgets,
        reason: 'requested action must be reachable by scrolling');
    // Configuration items are lazy. A prior source's short form can retain
    // a lower scroll position, so searching only down misses an upper item.
    final scrollable = tester.widget<Scrollable>(vertical.last);
    final stable = find.byWidget(scrollable);
    final state = tester.state<ScrollableState>(stable);
    state.position.jumpTo(state.position.minScrollExtent);
    await tester.pumpAndSettle();
    for (var i = 0; i < 35 && finder.evaluate().isEmpty; i++) {
      await tester.drag(stable, const Offset(0, -160));
      await tester.pumpAndSettle();
    }
    expect(finder, findsWidgets, reason: 'missing reachable action: $finder');
  }
  final editable =
      find.descendant(of: finder, matching: find.byType(EditableText));
  final hitTarget = editable.evaluate().isEmpty ? finder : editable;
  final element = tester.element(hitTarget);
  ScrollableState? nearestVertical;
  element.visitAncestorElements((ancestor) {
    if (ancestor is StatefulElement &&
        ancestor.state is ScrollableState &&
        (ancestor.widget as Scrollable).axisDirection == AxisDirection.down) {
      nearestVertical = ancestor.state as ScrollableState;
      return false;
    }
    return true;
  });
  // Editing a number keeps its caret active; the caret's delayed showOnScreen
  // otherwise takes the small dialog viewport back after scrolling to a chip.
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump();
  if (nearestVertical != null) {
    await nearestVertical!.position
        .ensureVisible(element.renderObject!, alignment: .5);
  } else {
    await tester.ensureVisible(finder);
  }
  // Immediate reduced-motion source replacement can clamp the preceding
  // list offset during the next layout, after ensureVisible returns.
  await tester.pump();
  if (hitTarget.hitTestable().evaluate().isEmpty) {
    if (nearestVertical != null) {
      await nearestVertical!.position
          .ensureVisible(element.renderObject!, alignment: .5);
    } else {
      await tester.ensureVisible(finder);
    }
    await tester.pump();
  }
  if (hitTarget.hitTestable().evaluate().isEmpty) {
    debugPrint(
        'Not hit-testable target: $finder rect=${tester.getRect(finder)}');
    debugPrint('Actual hit region: ${tester.getRect(hitTarget)}');
    debugPrint('Nearest vertical offset=${nearestVertical?.position.pixels} '
        'viewport=${nearestVertical?.position.viewportDimension} '
        'max=${nearestVertical?.position.maxScrollExtent}');
    for (final value in find.byType(AlertDialog).evaluate()) {
      debugPrint('Dialog rect=${tester.getRect(find.byWidget(value.widget))}');
    }
  }
  expect(hitTarget.hitTestable(), findsWidgets,
      reason: 'action must be visible and receive pointer input: $finder');
}

Future<void> _resultAction(WidgetTester tester, String label,
    {bool semantic = false}) async {
  if (find.byTooltip('更多').evaluate().isNotEmpty) {
    await _activate(tester, find.byTooltip('更多'));
    await _activate(tester, find.widgetWithText(PopupMenuItem<int>, label));
  } else if (semantic) {
    await _semanticActivate(tester, find.byTooltip(label), focus: true);
  } else {
    await _activate(tester, find.byTooltip(label));
  }
}

Future<void> _historyAction(WidgetTester tester, String raw,
    {bool keyboard = false}) async {
  final history = find.byKey(ValueKey(('search-history', raw)));
  final label = find.descendant(of: history, matching: find.text(raw));
  await _reveal(tester, label);
  if (keyboard) {
    Focus.of(tester.element(label)).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
  } else {
    await tester.longPress(label);
  }
  await tester.pumpAndSettle();
  _expectNoException(tester, 'history $raw');
}

Finder _pageControl(String label) => find.byWidgetPredicate(
    (widget) => widget is IconButton && widget.tooltip == label);

Future<void> _awaitPageAction(
    WidgetTester tester, String label, _EhWorkflow scenario) async {
  final control = _pageControl(label);
  final beforeEnabled = tester.widget<IconButton>(control).onPressed != null;
  // Widget frame settling does not settle the production filesystem/prefs
  // futures which can precede a query. Wait on the observable action state.
  for (var attempt = 0; attempt < 50; attempt++) {
    if (tester.widget<IconButton>(control).onPressed != null) return;
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 40));
    });
    await tester.pumpAndSettle();
  }
  _dumpPageState(tester, '$label remained disabled', scenario,
      beforeEnabled: beforeEnabled,
      afterEnabled: tester.widget<IconButton>(control).onPressed != null);
  expect(tester.widget<IconButton>(control).onPressed, isNotNull,
      reason: 'page action must become available after query completion');
}

void _dumpPageState(WidgetTester tester, String action, _EhWorkflow scenario,
    {required bool? beforeEnabled, required bool afterEnabled}) {
  debugPrint('PAGE ACTION $action beforeEnabled=$beforeEnabled '
      'afterEnabled=$afterEnabled '
      'requests=${scenario.requests} '
      'loadingIndicators=${find.byType(CircularProgressIndicator).evaluate().length}');
  for (final text in tester.widgetList<Text>(find.byType(Text))) {
    debugPrint('PAGE ACTION visible text: '
        '${text.data ?? text.textSpan?.toPlainText()}');
  }
}

void _expectTargets(WidgetTester tester) {
  for (final tooltip in ['上一页', '下一页']) {
    expect(find.byTooltip(tooltip), findsOneWidget);
    final size = tester.getSize(_pageControl(tooltip));
    expect(size.width, greaterThanOrEqualTo(48));
    expect(size.height, greaterThanOrEqualTo(48));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  final originalPaths = PathProviderPlatform.instance;
  late List<ComicSource> originalSources;
  late List<String> originalSettings;
  late List<String> originalHistory;
  late Set<String> originalFavorites;
  late Map<String, FavoriteQueryMetadata> originalFavoriteMetadata;
  late List<String> originalBlocking;
  void Function(FlutterErrorDetails)? originalErrorHandler;

  setUpAll(() async {
    workspace =
        await Directory.systemTemp.createTemp('round19_search_workflow_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });
  tearDownAll(() async {
    await LogFileService.instance.dispose();
    PathProviderPlatform.instance = originalPaths;
    for (var attempt = 0; attempt < 4 && await workspace.exists(); attempt++) {
      try {
        await workspace.delete(recursive: true);
      } on FileSystemException {
        if (attempt == 3) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });
  setUp(() {
    _lastFlutterFailure = null;
    originalErrorHandler = FlutterError.onError;
    FlutterError.onError = (details) {
      _lastFlutterFailure = details;
      originalErrorHandler?.call(details);
    };
    SharedPreferences.setMockInitialValues({});
    originalSources = List.of(ComicSource.sources);
    originalSettings = List.of(appdata.settings);
    originalHistory = List.of(appdata.searchHistory);
    originalFavorites = Set.of(appdata.favoriteTags);
    originalFavoriteMetadata = Map.of(appdata.favoriteQueryMetadata);
    originalBlocking = List.of(appdata.blockingKeyword);
    // 18 计划：live 的布局版本章必须与当前布局一致，否则 UI 触发的普通提交会把
    // 226 的空串写回盘（「227 + 空章」阻断态，后续冷读直接失败）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    appdata.settings[20] = '0';
    appdata.settings[25] = '1';
    appdata.settings[44] = '0';
    appdata.settings[64] = '0';
    appdata.settings[69] = '0';
    appdata.settings[83] = '0';
    // 18 计划真映射：漫画源派生槽旧 171 → 新 221；显示顺序旧 173 → 新 137。
    // 40 计划：本文件验 EH 搜索主链路，R18 默认关闭会隐藏 ehentai；默认关闭
    // 的反向断言由专门用例覆盖。只写最小 JSON：ComicSourceSettings.encode()
    // 会把空 enabled/pageOrder 写进 221，fromSettings 读回时不再从 legacy
    // 82/67/68/77 派生；最小 JSON 保留这些既有派生路径。
    appdata.settings[comicSourceSettingsIndex] =
        '{"version":1,"r18SourcesVisible":true,"defaultSearchSource":"ehentai"}';
    appdata.settings[favoriteQueryDisplayOrderSettingIndex] =
        'type-content-source';
    appdata.searchHistory = ['history fixture query'];
    appdata.favoriteTags = {};
    appdata.favoriteQueryMetadata = {};
    appdata.blockingKeyword = [];
    setTagTranslationsForTesting({
      'female': {'witch': '女巫'},
      'artist': {'fixture artist': '夹具作者'},
      'language': {'english': '英文'},
    });
  });
  tearDown(() {
    FlutterError.onError = originalErrorHandler;
    ehSearchRequestForTesting = null;
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    appdata.settings = originalSettings;
    appdata.searchHistory = originalHistory;
    appdata.favoriteTags = originalFavorites;
    appdata.favoriteQueryMetadata = originalFavoriteMetadata;
    appdata.blockingKeyword = originalBlocking;
    resetTagTranslationsForTesting();
  });

  for (final viewport in _viewports) {
    for (final reducedMotion in [false, true]) {
      testWidgets(
          '${viewport.name} rapid source transition reducedMotion=$reducedMotion',
          (tester) async {
        tester.view.physicalSize = viewport.size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final scenario = _EhWorkflow();
        ehSearchRequestForTesting = scenario.load;
        final beta = ComicSource.named(
            key: 'fixture-beta',
            name: 'Fixture Beta',
            requiresLogin: false,
            searchPageData: SearchPageData(
                searchOptions: const [
                  SearchOption(label: 'Fixture recent', value: 'recent')
                ],
                defaultOption: 'recent',
                loadPage: (_, __, ___) async => const Res(<BaseComic>[])));
        ComicSource.sources
          ..clear()
          ..addAll([scenario.source, beta]);
        await tester.pumpWidget(MaterialApp(
            builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(disableAnimations: reducedMotion),
                child: child!),
            home: const OnlineSearchPage()));
        await tester.pumpAndSettle();
        await _activate(tester, find.widgetWithText(OptionChip, '英文'));
        final animation = reducedMotion
            ? find.byType(SearchOptionsForm)
            : find.byType(AnimatedSize);
        final originalHeight = tester.getSize(animation).height;
        final betaChip = find.widgetWithText(OptionChip, 'Fixture Beta');
        await _reveal(tester, betaChip);
        await tester.tap(betaChip);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        final middleHeight = tester.getSize(animation).height;
        await tester.pump(const Duration(milliseconds: 240));
        final endHeight = tester.getSize(animation).height;
        expect(endHeight, lessThan(originalHeight));
        if (reducedMotion) {
          expect(middleHeight, endHeight);
          expect(find.byType(AnimatedSize), findsNothing);
        } else {
          expect(middleHeight, greaterThan(endHeight));
          expect(middleHeight, lessThan(originalHeight));
        }
        expect(find.widgetWithText(OptionChip, '英文'), findsNothing,
            reason: 'outgoing source choices cannot remain interactive');
        for (final label in ['E-Hentai', 'Fixture Beta', 'E-Hentai']) {
          await _reveal(tester, find.widgetWithText(OptionChip, label));
          await tester.tap(find.widgetWithText(OptionChip, label));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await tester.pumpAndSettle();
        expect(
            tester
                .widget<OptionChip>(find.widgetWithText(OptionChip, 'E-Hentai'))
                .selected,
            isTrue);
        expect(
            tester
                .widget<OptionChip>(find.widgetWithText(OptionChip, '英文'))
                .selected,
            isTrue);
        expect(scenario.requests, isEmpty);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
    for (final brightness in Brightness.values) {
      for (final textScale in [1.0, 2.0]) {
        for (final sideControls in [false, true]) {
          testWidgets(
              '${viewport.name} ${brightness.name} ${textScale}x sideControls=$sideControls production search/favorite/page/block/detail workflow',
              (tester) async {
            final semantics = tester.ensureSemantics();
            final bodyErrorHandler = FlutterError.onError;
            FlutterError.onError = (details) {
              _lastFlutterFailure = details;
              debugPrint(details.toString(minLevel: DiagnosticLevel.debug));
              bodyErrorHandler?.call(details);
            };
            try {
              tester.view.physicalSize = viewport.size;
              tester.view.devicePixelRatio = 1;
              addTearDown(tester.view.reset);
              final scenario = _EhWorkflow();
              ehSearchRequestForTesting = scenario.load;
              final betaRequests = <int>[];
              final beta = ComicSource.named(
                  key: 'fixture-beta',
                  name: 'Fixture Beta',
                  requiresLogin: false,
                  searchPageData: SearchPageData(
                      defaultOption: 'recent',
                      searchOptions: const [
                        SearchOption(label: 'Fixture recent', value: 'recent'),
                        SearchOption(
                            label: 'Fixture popular', value: 'popular'),
                      ],
                      loadPage: (word, page, option) async {
                        betaRequests.add(page);
                        return const Res(<BaseComic>[], subData: 1);
                      }));
              ComicSource.sources
                ..clear()
                ..addAll([scenario.source, beta]);
              appdata.settings[64] = sideControls ? '1' : '0';
              await tester.pumpWidget(MaterialApp(
                  theme: ThemeData(brightness: brightness, useMaterial3: true),
                  builder: (context, child) => MediaQuery(
                      data: MediaQuery.of(context)
                          .copyWith(textScaler: TextScaler.linear(textScale)),
                      child: child!),
                  home: const OnlineSearchPage()));
              await tester.pumpAndSettle();
              final keyword = find.byKey(const ValueKey('online-search-input'));
              expect(find.ancestor(of: keyword, matching: find.byType(AppBar)),
                  findsOneWidget);
              expect(tester.widget<TextField>(keyword).decoration!.prefixIcon,
                  isNull);
              expect(find.byKey(const ValueKey('online-search-clear')),
                  findsNothing);
              expect(
                  tester.getRect(keyword).center.dy,
                  closeTo(
                      tester.getRect(find.byType(BackButton)).center.dy, .5),
                  reason: 'back and input share the top toolbar row');
              await tester.showKeyboard(keyword);
              tester.view.viewInsets =
                  FakeViewPadding(bottom: viewport.keyboardHeight);
              await tester.pumpAndSettle();
              final inputRect = tester.getRect(keyword);
              final fabRect = tester
                  .getRect(find.byKey(const ValueKey('online-search-submit')));
              expect(inputRect.overlaps(fabRect), isFalse,
                  reason:
                      'FAB must not cover the live input with keyboard visible');
              expect(
                  fabRect.bottom,
                  lessThanOrEqualTo(
                      viewport.size.height - viewport.keyboardHeight));
              expect(inputRect.bottom,
                  lessThan(viewport.size.height - viewport.keyboardHeight));
              expect(tester.takeException(), isNull);

              // Platform-channel editing updates exercise composing suppression,
              // cursor replacement in the middle, and explicit selection replace.
              tester.testTextInput.updateEditingValue(const TextEditingValue(
                  text: 'head wi tail',
                  selection: TextSelection.collapsed(offset: 7)));
              await tester.pumpAndSettle();
              expect(find.text('witch'), findsOneWidget);
              tester.testTextInput.updateEditingValue(const TextEditingValue(
                  text: 'head wi tail',
                  selection: TextSelection.collapsed(offset: 7),
                  composing: TextRange(start: 5, end: 7)));
              await tester.pumpAndSettle();
              expect(find.text('witch'), findsNothing);
              tester.testTextInput.updateEditingValue(const TextEditingValue(
                  text: 'head wi tail',
                  selection: TextSelection.collapsed(offset: 7)));
              await tester.pumpAndSettle();
              await _activate(tester, find.text('witch'));
              var editor = tester.widget<TextField>(keyword).controller!;
              expect(editor.text, 'head female:"witch\$"  tail');
              await tester.showKeyboard(keyword);
              tester.testTextInput.updateEditingValue(const TextEditingValue(
                  text: 'head witch tail',
                  selection: TextSelection(baseOffset: 5, extentOffset: 10)));
              await tester.pumpAndSettle();
              await _activate(tester, find.text('witch'));
              editor = tester.widget<TextField>(keyword).controller!;
              expect(editor.text, 'head female:"witch\$"  tail');
              expect(scenario.requests, isEmpty);
              final clear = find.byKey(const ValueKey('online-search-clear'));
              final submit = find.byKey(const ValueKey('online-search-submit'));
              final clearRect = tester.getRect(clear);
              final submitRect = tester.getRect(submit);
              expect(clearRect.right, lessThan(submitRect.left));
              expect(clearRect.center.dy, closeTo(submitRect.center.dy, .01));
              expect(clearRect.width, greaterThanOrEqualTo(48));
              expect(clearRect.height, greaterThanOrEqualTo(48));
              expect(clearRect.overlaps(tester.getRect(keyword)), isFalse);
              expect(
                  clearRect.bottom,
                  lessThanOrEqualTo(
                      viewport.size.height - viewport.keyboardHeight));
              await _semanticActivate(tester, clear, focus: true);
              expect(editor.text, isEmpty);
              expect(find.byKey(const ValueKey('online-search-clear')),
                  findsNothing);
              expect(scenario.requests, isEmpty,
                  reason: 'clear removes input without submitting a query');
              FocusManager.instance.primaryFocus?.unfocus();
              tester.view.viewInsets = FakeViewPadding.zero;
              await tester.pumpAndSettle();

              // Change source by focus/tap semantics; drafts and capabilities are
              // actually rebuilt while transport remains idle.
              await _semanticActivate(
                  tester, find.widgetWithText(OptionChip, 'Fixture Beta'),
                  focus: true);
              await _activate(
                  tester, find.widgetWithText(OptionChip, 'Fixture popular'));
              await _semanticActivate(
                  tester, find.widgetWithText(OptionChip, 'E-Hentai'),
                  focus: true);
              await _semanticActivate(
                  tester, find.widgetWithText(OptionChip, '英文'),
                  focus: true);
              await _activate(tester, find.widgetWithText(OptionChip, 'Misc'));
              await _activate(
                  tester, find.widgetWithText(OptionChip, 'Fixture Beta'));
              expect(
                  tester
                      .widget<OptionChip>(
                          find.widgetWithText(OptionChip, 'Fixture popular'))
                      .selected,
                  isTrue);
              await _activate(
                  tester, find.widgetWithText(OptionChip, 'E-Hentai'));
              expect(
                  tester
                      .widget<OptionChip>(find.widgetWithText(OptionChip, '英文'))
                      .selected,
                  isTrue);
              expect(
                  tester
                      .widget<OptionChip>(
                          find.widgetWithText(OptionChip, 'Misc'))
                      .selected,
                  isFalse);

              // History menu -> cancel deletion -> favorite raw query to chosen
              // source. Semantic menu activation must never accidentally search.
              expect(find.byTooltip('历史操作'), findsNothing);
              expect(find.text('收藏当前搜索词'), findsNothing);
              await _historyAction(tester, 'history fixture query',
                  keyboard: true);
              await _activate(tester, find.text('删除此条历史'));
              await _activate(tester, find.widgetWithText(TextButton, '取消'));
              expect(appdata.searchHistory, contains('history fixture query'));
              await _historyAction(tester, 'history fixture query');
              await _activate(tester, find.text('收藏到指定源'));
              await _activate(tester, find.widgetWithText(FilledButton, '收藏'));
              expect(QueryCollections.favorites.single.sourceKey, 'ehentai');
              expect(QueryCollections.favorites.single.rawQuery,
                  'history fixture query');
              expect(
                  (await SharedPreferences.getInstance())
                      .getStringList('favoriteTags'),
                  ['ehentai:history fixture query']);
              expect(scenario.requests, isEmpty);
              expect(betaRequests, isEmpty);
              final favoriteTile = find.byKey(const ValueKey(
                  ('search-favorite', 'ehentai:history fixture query')));
              await _reveal(tester, favoriteTile);
              await tester.pumpAndSettle();
              expect(
                  find.descendant(
                      of: favoriteTile,
                      matching:
                          find.text('搜索词 - history fixture query - ehentai')),
                  findsOneWidget);
              await _activate(tester, favoriteTile);
              expect(find.byType(OnlineSearchResultPage), findsOneWidget);
              expect(scenario.requests, hasLength(1));
              expect(scenario.requests.single.queryParameters['f_search'],
                  'history fixture query');
              _expectTargets(tester);
              expect(find.text('Fixture work 1'), findsOneWidget);
              expect(
                  find.textContaining('上传者: fixture uploader'), findsOneWidget);
              expect(find.textContaining('评分 0.5 / 5'), findsOneWidget);
              expect(tester.takeException(), isNull);

              // Commit production EH form; URI comes from the real adapter, not a
              // mirrored expected implementation. Only commit triggers a request.
              await _resultAction(tester, '搜索选项', semantic: true);
              final dialog = find.byType(AlertDialog);
              await _semanticActivate(
                  tester,
                  find.descendant(
                      of: dialog,
                      matching: find.widgetWithText(OptionChip, '英文')),
                  focus: true);
              await _activate(
                  tester,
                  find.descendant(
                      of: dialog,
                      matching: find.widgetWithText(OptionChip, 'Misc')));
              final fromPages = find.byKey(const ValueKey('ehentai-最少页数'));
              final toPages = find.byKey(const ValueKey('ehentai-最多页数'));
              await _reveal(tester, fromPages);
              await tester.enterText(fromPages, '100');
              await _reveal(tester, toPages);
              await tester.enterText(toPages, '20');
              await tester.pumpAndSettle();
              await _activate(tester, find.widgetWithText(FilledButton, '确认'));
              expect(find.byType(AlertDialog), findsOneWidget);
              expect(find.text('起始页数不能大于结束页数'), findsWidgets);
              expect(scenario.requests, hasLength(1));
              await _reveal(tester, fromPages);
              await tester.enterText(fromPages, '0');
              await _reveal(tester, toPages);
              await tester.enterText(toPages, '60');
              await _activate(
                  tester,
                  find.descendant(
                      of: dialog,
                      matching: find.widgetWithText(OptionChip, '0')));
              await _activate(
                  tester,
                  find.descendant(
                      of: dialog, matching: find.byType(CheckboxListTile)));
              expect(scenario.requests, hasLength(1));
              await _activate(tester, find.widgetWithText(FilledButton, '确认'));
              expect(scenario.requests, hasLength(2));
              expect(scenario.requests.last.queryParameters['f_search'],
                  'history fixture query language:english');
              expect(scenario.requests.last.queryParameters,
                  containsPair('f_cats', '1'));
              expect(scenario.requests.last.queryParameters,
                  containsPair('f_spf', '0'));
              expect(scenario.requests.last.queryParameters,
                  containsPair('f_spt', '60'));
              expect(scenario.requests.last.queryParameters,
                  containsPair('f_srdd', '0'));
              expect(scenario.requests.last.queryParameters,
                  containsPair('f_sh', 'on'));
              if (find.text('Fixture work 1').evaluate().isEmpty) {
                debugPrint(
                    'FILTER COMMIT fixture transport=${scenario.requests} '
                    'parsedTitles=${scenario.parsed.map((c) => c.title).toList()}');
                for (final text in tester.widgetList<Text>(find.byType(Text))) {
                  debugPrint('FILTER COMMIT visible text: '
                      '${text.data ?? text.textSpan?.toPlainText()}');
                }
              }
              expect(find.text('Fixture work 1'), findsOneWidget,
                  reason:
                      'filter commit must return a successful real parsed result');
              await _awaitPageAction(tester, '下一页', scenario);
              await _semanticActivate(tester, _pageControl('下一页'),
                  focus: true, pageScenario: scenario);
              expect(scenario.requests, hasLength(3));
              expect(scenario.requests.last.queryParameters['next'], '2');
              expect(find.text('Fixture work 2'), findsOneWidget);
              expect(find.textContaining('评分 0.5 / 5'), findsNothing,
                  reason:
                      'sparse page cannot inherit a known rating from prior page');
              expect(
                  find.textContaining('上传者: fixture uploader'), findsNothing);
              _expectTargets(tester);
              await _awaitPageAction(tester, '上一页', scenario);
              await _semanticActivate(tester, _pageControl('上一页'),
                  focus: true, pageScenario: scenario);
              expect(scenario.requests, hasLength(3),
                  reason: 'cached page must not refetch');
              expect(find.text('Fixture work 1'), findsOneWidget);

              // 页内模式切换入口已撤除（024）：模式只从设置页改。矩阵实例的
              // 分页场景在 setUp 里就由 settings[25]='1' 静态构造，这里不再翻
              // 模式 —— 翻了反而会把下面依赖分页控件的步骤（长按屏蔽、返回、
              // `_expectTargets`）推离分页分支，所以在分页态把缓存不重取的
              // 契约就地锁一次，再回设置页往返一次证明往返同样不重取。
              expect(appdata.settings[25], '1',
                  reason: 'matrix instance is statically paginated');
              expect(scenario.requests, hasLength(3));
              _expectTargets(tester);
              // 设置页往返（非 opaque 路由）不得让结果页重取：写值 + 通知是
              // 设置页 `SelectSetting(settingsIndex: 25)` 的生产通路。
              appdata.settings[25] = '0';
              App.notifyDisplaySettingsChanged();
              await tester.pumpAndSettle();
              expect(appdata.settings[25], '0');
              expect(scenario.requests, hasLength(3),
                  reason: 'mode change from settings must not refetch');
              appdata.settings[25] = '1';
              App.notifyDisplaySettingsChanged();
              await tester.pumpAndSettle();
              expect(appdata.settings[25], '1');
              expect(scenario.requests, hasLength(3),
                  reason: 'returning to pagination must not refetch');
              _expectTargets(tester);

              // Real production card -> block menu -> persisted matcher -> common
              // placeholder -> production management deletion restores raw page.
              // 51f232e 起搜索结果卡片长按改为批量多选入口（现行生产行为），
              // 屏蔽对话框由卡片右键/次要点击的上下文菜单进入，测试按现行路径走。
              await tester.tap(find.text('Fixture work 1'),
                  buttons: kSecondaryButton);
              await tester.pumpAndSettle();
              await _activate(tester, find.text('屏蔽作品关键词'));
              expect(find.text('全局关键词屏蔽'), findsOneWidget);
              final blockDialog = find.byType(AlertDialog);
              await _activate(
                  tester,
                  find.descendant(
                      of: blockDialog,
                      matching:
                          find.widgetWithText(ActionChip, 'female:witch')));
              await _activate(tester, find.widgetWithText(FilledButton, '屏蔽'));
              expect(appdata.blockingKeyword, ['female:witch']);
              expect(find.byType(BlockedComicPlaceholder), findsOneWidget);
              expect(find.text('Fixture work 1'), findsNothing);
              expect(find.byType(OnlineComicListItem), findsNothing);
              expect(scenario.requests, hasLength(3));
              await _activate(tester, find.text('管理屏蔽词'));
              final blockRow = find.widgetWithText(ListTile, 'female:witch');
              await _activate(
                  tester,
                  find.descendant(
                      of: blockRow, matching: find.byType(IconButton)));
              expect(appdata.blockingKeyword, isEmpty);
              Navigator.of(tester.element(find.text('关键词屏蔽'))).pop();
              await tester.pumpAndSettle();
              expect(find.text('Fixture work 1'), findsOneWidget);
              expect(scenario.requests, hasLength(3));
              expect(
                  scenario.parsed
                      .where((c) => c.title == 'Fixture work 1')
                      .every((c) => c.tags.contains('female:witch')),
                  isTrue);

              await _activate(tester, find.text('Fixture work 1'));
              expect(scenario.detailOpens, 1);
              expect(find.textContaining('fixture-detail:'), findsOneWidget);
              await _activate(tester, find.byType(BackButton));
              expect(find.text('Fixture work 1'), findsOneWidget);
              expect(scenario.requests, hasLength(3),
                  reason: 'detail pop preserves query/page');
              expect(betaRequests, isEmpty);
              expect(tester.takeException(), isNull);

              // Return to retained preparation, submit arbitrary text through
              // FAB semantics, then favorite its history through long press.
              await _activate(tester, find.byType(BackButton));
              expect(find.byType(OnlineSearchPage), findsOneWidget);
              final prepInput =
                  find.byKey(const ValueKey('online-search-input'));
              const fresh = 'matrix fresh & 中文 + # tail';
              await tester.enterText(prepInput, fresh);
              FocusManager.instance.primaryFocus?.unfocus();
              await tester.pumpAndSettle();
              expect(find.text('收藏当前搜索词'), findsNothing);
              expect(scenario.requests, hasLength(3));
              await tester.showKeyboard(prepInput);
              tester.view.viewInsets =
                  FakeViewPadding(bottom: viewport.keyboardHeight);
              await tester.pumpAndSettle();
              final fab = find.byKey(const ValueKey('online-search-submit'));
              expect(tester.getRect(fab).overlaps(tester.getRect(prepInput)),
                  isFalse);
              await _semanticActivate(tester, fab, focus: true);
              tester.view.viewInsets = FakeViewPadding.zero;
              await tester.pumpAndSettle();
              expect(find.byType(OnlineSearchResultPage), findsOneWidget);
              expect(scenario.requests, hasLength(4));
              expect(scenario.requests.last.queryParameters['f_search'], fresh);
              expect(appdata.searchHistory.last, fresh);
              await _activate(tester, find.byType(BackButton));
              await _historyAction(tester, fresh);
              await _activate(tester, find.text('收藏到指定源'));
              await _activate(tester, find.widgetWithText(FilledButton, '收藏'));
              expect(QueryCollections.favorites.map((f) => f.rawQuery),
                  containsAll(['history fixture query', fresh]));
              expect(scenario.requests, hasLength(4));
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.runAsync(
                  () => Future<void>.delayed(const Duration(milliseconds: 50)));
            } finally {
              FlutterError.onError = bodyErrorHandler;
              semantics.dispose();
            }
          });
        }
      }
    }
  }
}
