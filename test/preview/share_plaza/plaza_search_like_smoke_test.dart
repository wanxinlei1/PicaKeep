// 分享清单广场 · 搜索清单 ID / 分享复制 ID / 详情清单 ID + 点赞 的 smoke 测试。
//
// 搜索只按 ID、只搜当前档位可见且未被管理的清单；分享复制 ID；点赞是会话内
// 状态（不再影响收藏书签）；所有 mock 状态在 setUp/tearDown reset。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'like_store.dart';
import 'local_library_store.dart';
import 'mock_data.dart';
import 'models.dart';
import 'moderation_store.dart';
import 'preview.dart';
import 'widgets/share_list_card.dart';

Finder _k(String value) => find.byKey(ValueKey<String>(value));

Future<void> _pumpApp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(const SharePlazaPreviewApp());
  await tester.pumpAndSettle();
}

Future<void> _openSearch(WidgetTester tester) async {
  expect(_k('plaza-search-button'), findsOneWidget);
  await tester.tap(_k('plaza-search-button'));
  await tester.pumpAndSettle();
  expect(_k('plaza-search-page'), findsOneWidget);
}

Future<void> _openRainyDetail(WidgetTester tester) async {
  await tester.tap(_k('share-card-allAges-rainy-rereads'));
  await tester.pumpAndSettle();
  expect(_k('detail-list-id'), findsOneWidget);
  expect(find.text('清单详情'), findsOneWidget);
}

String _textOf(WidgetTester tester, String key) {
  final Finder finder = _k(key);
  expect(finder, findsOneWidget, reason: '应存在 $key');
  final Widget widget = tester.widget(finder);
  if (widget is Text) return widget.data ?? widget.textSpan!.toPlainText();
  fail('$key 不是 Text（实际 ${widget.runtimeType}）');
}

void main() {
  setUp(() {
    ModerationStore.instance.reset();
    PlazaLikeStore.instance.reset();
    PlazaLocalLibraryStore.instance.reset();
  });
  tearDown(() {
    ModerationStore.instance.reset();
    PlazaLikeStore.instance.reset();
    PlazaLocalLibraryStore.instance.reset();
  });

  testWidgets('顶栏搜索：按清单 ID 搜当前档位；标题文字不匹配；结果可进详情', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await _openSearch(tester);
    expect(_k('plaza-search-hint'), findsOneWidget);
    expect(_k('plaza-search-field'), findsOneWidget);

    // 目前只按 ID 搜：搜标题文字“雨天”不命中。
    await tester.enterText(_k('plaza-search-field'), '雨天');
    await tester.pumpAndSettle();
    expect(_k('plaza-search-empty'), findsOneWidget);
    expect(find.text('没有找到匹配的清单 ID'), findsOneWidget);

    // ID 子串：rainy → rainy-rereads；结果带 ID 标签与卡片。
    await tester.enterText(_k('plaza-search-field'), 'rainy');
    await tester.pumpAndSettle();
    expect(_k('plaza-search-result-rainy-rereads'), findsOneWidget);
    expect(find.text('清单 ID · rainy-rereads'), findsOneWidget);
    expect(
      _textOf(tester, 'plaza-search-count'),
      '找到 1 份清单',
    );

    // 点结果进详情：Hero 里显示清单 ID。
    final Finder resultCard = find.descendant(
      of: _k('plaza-search-result-rainy-rereads'),
      matching: find.byType(ShareListCard),
    );
    await tester.tap(resultCard);
    await tester.pumpAndSettle();
    expect(find.text('清单详情'), findsOneWidget);
    expect(_textOf(tester, 'detail-list-id'), 'rainy-rereads');

    // 返回搜索页（查询仍在），再返回广场。
    await tester.tap(find.byTooltip('返回广场'));
    await tester.pumpAndSettle();
    expect(_k('plaza-search-page'), findsOneWidget);
    expect(_k('plaza-search-result-rainy-rereads'), findsOneWidget);
    await tester.tap(_k('plaza-search-back'));
    await tester.pumpAndSettle();
    expect(_k('plaza-search-page'), findsNothing);
    expect(_k('plaza-discovery-bar'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('搜索只搜当前档位：全年龄搜不到 R18-only；R18 档可搜到', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await _openSearch(tester);
    await tester.enterText(_k('plaza-search-field'), 'midnight');
    await tester.pumpAndSettle();
    expect(_k('plaza-search-empty'), findsOneWidget);
    expect(_k('plaza-search-result-midnight-screening'), findsNothing);
    await tester.tap(_k('plaza-search-back'));
    await tester.pumpAndSettle();

    await tester.tap(_k('plaza-shelf-r18'));
    await tester.pumpAndSettle();
    await _openSearch(tester);
    await tester.enterText(_k('plaza-search-field'), 'midnight');
    await tester.pumpAndSettle();
    expect(_k('plaza-search-result-midnight-screening'), findsOneWidget);
    expect(_textOf(tester, 'plaza-search-count'), '找到 1 份清单');
    // 清空搜索 → 回到提示态。
    await tester.tap(_k('plaza-search-clear'));
    await tester.pumpAndSettle();
    expect(_k('plaza-search-hint'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情：分享按钮复制清单 ID；Hero 显示 ID；点赞切换计数并跨次进入保留', (
    WidgetTester tester,
  ) async {
    final List<MethodCall> platformCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        platformCalls.add(call);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await _pumpApp(tester);
    await _openRainyDetail(tester);
    // 浏览量放在「清单 ID」标签同一行（不增加行高）；来自 mock 数据。
    expect(_textOf(tester, 'detail-view-count'), '浏览 1,286');
    expect(SharePlazaMock.viewCountFor('rainy-rereads'), 1286);
    // 收藏与点赞同为 TextButton，视觉高度 / 外点击区一致（48）。
    expect(tester.widget(_k('detail-like-button')), isA<TextButton>());
    expect(tester.widget(_k('detail-save-button')), isA<TextButton>());
    expect(
      tester.getSize(_k('detail-save-button')).height,
      tester.getSize(_k('detail-like-button')).height,
    );
    final int base = PlazaLikeStore.instance.likeCount('rainy-rereads');
    expect(_textOf(tester, 'detail-like-count'), '$base');
    expect(PlazaLikeStore.instance.isLiked('rainy-rereads'), isFalse);

    // 点赞 +1；提示已点赞。
    await tester.tap(_k('detail-like-button'));
    await tester.pumpAndSettle();
    expect(PlazaLikeStore.instance.isLiked('rainy-rereads'), isTrue);
    expect(_textOf(tester, 'detail-like-count'), '${base + 1}');
    expect(find.text('已点赞这份清单'), findsOneWidget);

    // 再次点按取消；计数回落。
    await tester.tap(_k('detail-like-button'));
    await tester.pumpAndSettle();
    expect(PlazaLikeStore.instance.isLiked('rainy-rereads'), isFalse);
    expect(_textOf(tester, 'detail-like-count'), '$base');
    expect(find.text('已取消点赞'), findsOneWidget);

    // 再点亮，离开再进入：会话内保留已赞与 +1 计数。
    await tester.tap(_k('detail-like-button'));
    await tester.pumpAndSettle();
    expect(_textOf(tester, 'detail-like-count'), '${base + 1}');
    await tester.tap(find.byTooltip('返回广场'));
    await tester.pumpAndSettle();
    await _openRainyDetail(tester);
    expect(_textOf(tester, 'detail-like-count'), '${base + 1}');
    expect(PlazaLikeStore.instance.isLiked('rainy-rereads'), isTrue);

    // 顶栏分享按钮：复制清单 ID，并给出轻提示。
    expect(_k('detail-share-button'), findsOneWidget);
    await tester.tap(_k('detail-share-button'));
    await tester.pumpAndSettle();
    expect(find.text('已复制清单 ID：rainy-rereads'), findsOneWidget);
    final Iterable<MethodCall> clipboardCalls = platformCalls.where(
      (MethodCall call) => call.method == 'Clipboard.setData',
    );
    expect(clipboardCalls, isNotEmpty, reason: '应调用系统剪贴板');
    final Object? arguments = clipboardCalls.last.arguments;
    expect(arguments, isA<Map<Object?, Object?>>());
    expect(
      (arguments! as Map<Object?, Object?>)['text'],
      'rainy-rereads',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('本地已下载：打开清单即显示已下载角标（无需重新点下载），未命中不显示', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await _openRainyDetail(tester);
    final Finder detailScrollable = find
        .descendant(
          of: find.byType(Scaffold).last,
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      _k('detail-item-0'),
      160,
      scrollable: detailScrollable,
    );
    await tester.pumpAndSettle();
    // 猫与旧书店（kc10482）、雨夜慢车（10482736）在本地下载库 → 已下载。
    expect(_k('detail-item-downloaded-0'), findsOneWidget);
    expect(_k('detail-item-downloaded-1'), findsOneWidget);
    expect(find.text('已下载'), findsNWidgets(2));
    // 已下载角标在底部行、来源徽标右侧，不再混进作品标签行。
    final Rect downloaded = tester.getRect(_k('detail-item-downloaded-0'));
    final Rect source = tester.getRect(_k('detail-item-source-badge-0'));
    expect(downloaded.left, greaterThan(source.right));
    expect((downloaded.center.dy - source.center.dy).abs(), lessThan(6));

    // 第三本「纸上花园」不在本地下载库 → 无已下载角标。
    await tester.scrollUntilVisible(
      _k('detail-item-2'),
      160,
      scrollable: detailScrollable,
    );
    await tester.pumpAndSettle();
    expect(_k('detail-item-downloaded-2'), findsNothing);

    // 本地库 key 用「来源 + sourceId」同源匹配；跨清单共用的雨夜慢车也会命中。
    final ShareItem cat = SharePlazaMock.byId('rainy-rereads')!.items[0];
    final ShareItem garden = SharePlazaMock.byId('rainy-rereads')!.items[2];
    expect(shareItemLibraryKey(cat), 'komiic:kc10482');
    expect(PlazaLocalLibraryStore.instance.isLocallyDownloaded(cat), isTrue);
    expect(
      PlazaLocalLibraryStore.instance.isLocallyDownloaded(garden),
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });
}
