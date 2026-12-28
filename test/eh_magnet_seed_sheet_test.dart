/// EH 磁力种子二级选择面板的离线 widget 测试（计划 84 §7-A）。
///
/// 全部假数据：直接 pump `EhMagnetSeedSheet`，不网络、不入队、不碰引擎。
/// 锁住的契约：
/// - 按 `added` 降序、未知时间排最后、相等用 hash 兜底（顺序唯一确定）；
/// - 默认选中第一条；
/// - 名称 / 内容大小 / UTC 时间 / seeds·leechers 的**精确字符串**；
/// - 确认回调只带选中项、取消不回调、空列表禁用确认；
/// - 375×667 + TextScaler 2.0 下无溢出，列表可滚，取消/确认可命中。
library;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/network/eh_network/eh_torrent_models.dart';
import 'package:picakeep/pages/online_comic/eh_magnet_seed_sheet.dart';

/// 40 位 hex infohash（hash 只需唯一且合法即可，不参与真实校验）。
String _hash(String c) => List<String>.filled(40, c).join();

EhTorrentInfo _torrent({
  required String hash,
  required String name,
  required int added,
  int contentBytes = 310511523,
  int torrentBytes = 12256,
  int? seeds,
  int? leechers,
  int? completes,
}) =>
    EhTorrentInfo(
      hash: hash,
      name: name,
      added: added,
      torrentBytes: torrentBytes,
      contentBytes: contentBytes,
      seeds: seeds,
      leechers: leechers,
      completes: completes,
    );

/// 三条乱序样本：中间 / 最新 / 最旧（与 84 §7-A-1 的时间戳一致）。
final _middle = _torrent(
  hash: _hash('b'),
  name: 'Middle Package [zip]',
  added: 1700000000,
  contentBytes: 310511523,
);
final _newest = _torrent(
  hash: _hash('a'),
  name: 'Newest Package [zip]',
  added: 1741064767,
  contentBytes: 310511523,
  seeds: 12,
  leechers: 3,
  completes: 7,
);
final _oldest = _torrent(
  hash: _hash('c'),
  name: 'Oldest Package [zip]',
  added: 1672531200,
  contentBytes: 1024 * 1024,
);
final _unknownTime = _torrent(
  hash: _hash('d'),
  name: 'Unknown Time [zip]',
  added: 0,
  contentBytes: 512,
);

Future<void> _pumpSheet(
  WidgetTester tester, {
  required List<EhTorrentInfo> torrents,
  required void Function(EhTorrentInfo) onConfirm,
  String? galleryTitle,
  Size size = const Size(400, 800),
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: Scaffold(
      body: Center(
        child: EhMagnetSeedSheet(
          torrents: torrents,
          galleryTitle: galleryTitle,
          onConfirm: onConfirm,
        ),
      ),
    ),
  ));
  await tester.pump();
}

List<String> _radioValues(WidgetTester tester) => tester
    .widgetList<RadioListTile<String>>(find.byType(RadioListTile<String>))
    .map((tile) => tile.value!)
    .toList();

String? _groupValue(WidgetTester tester) => tester
    .widget<RadioGroup<String>>(find.byType(RadioGroup<String>))
    .groupValue;

void main() {
  group('格式化纯函数', () {
    test('formatTorrentBytes 按 1024 进制、保留 1 位小数', () {
      expect(formatTorrentBytes(310511523), '296.1 MB');
      expect(formatTorrentBytes(1024 * 1024), '1.0 MB');
      expect(formatTorrentBytes(1536 * 1024 * 1024), '1.5 GB');
      expect(formatTorrentBytes(0), '0 B');
      expect(formatTorrentBytes(-5), '0 B', reason: '坏值兜底，不显示负数');
      expect(formatTorrentBytes(512), '512 B');
      expect(formatTorrentBytes(2048), '2.0 KB');
      expect(formatTorrentBytes(1024 * 1024 * 1024 * 1024), '1.0 TB');
    });

    test('formatTorrentAdded 统一按 UTC 显示并带后缀', () {
      // 1741064767 = 2025-03-04 05:06:07 UTC
      expect(formatTorrentAdded(1741064767), '2025-03-04 05:06 UTC');
      expect(formatTorrentAdded(1700000000), '2023-11-14 22:13 UTC');
      expect(formatTorrentAdded(1672531200), '2023-01-01 00:00 UTC');
      expect(formatTorrentAdded(0), '时间未知');
      expect(formatTorrentAdded(-1), '时间未知');
      // 超过 9999 年（或误把毫秒当秒）时不显示乱码年份。
      expect(formatTorrentAdded(1741064767000), '时间未知');
    });

    test('torrentSubtitle 只在 seeds/leechers 有值时追加统计', () {
      expect(
        torrentSubtitle(_newest),
        '296.1 MB · 2025-03-04 05:06 UTC · 做种 12 / 下载 3',
      );
      expect(
        torrentSubtitle(_oldest),
        '1.0 MB · 2023-01-01 00:00 UTC',
        reason: '统计为 null 时不追加、不占位',
      );
      expect(
        torrentSubtitle(_unknownTime),
        '512 B · 时间未知',
      );
      final onlySeeds = _torrent(
        hash: _hash('e'),
        name: 'Seed Only',
        added: 1741064767,
        contentBytes: 1024,
        seeds: 0,
      );
      expect(torrentSubtitle(onlySeeds), '1.0 KB · 2025-03-04 05:06 UTC · 做种 0',
          reason: '0 是"实测无人做种"，与 null（未查询）语义不同');
    });

    test('sortTorrentsByAddedDesc 降序、未知排最后、相等用 hash 兜底', () {
      final input = <EhTorrentInfo>[_middle, _unknownTime, _newest, _oldest];
      final sorted = sortTorrentsByAddedDesc(input);
      expect(sorted.map((t) => t.hash).toList(),
          [_newest.hash, _middle.hash, _oldest.hash, _unknownTime.hash]);
      expect(input.map((t) => t.hash).toList(),
          [_middle.hash, _unknownTime.hash, _newest.hash, _oldest.hash],
          reason: '不得改入参列表顺序');

      final tieA = _torrent(hash: _hash('6'), name: 'A', added: 1700000000);
      final tieB = _torrent(hash: _hash('3'), name: 'B', added: 1700000000);
      expect(
        sortTorrentsByAddedDesc([tieA, tieB]).map((t) => t.hash).toList(),
        [tieB.hash, tieA.hash],
        reason: 'added 相等时按 hash 升序，顺序在任何机器上都唯一',
      );
      expect(
        sortTorrentsByAddedDesc([tieB, tieA]).map((t) => t.hash).toList(),
        [tieB.hash, tieA.hash],
        reason: '入参顺序变化不影响结果',
      );
    });
  });

  group('面板渲染与选择', () {
    testWidgets('按 added 降序渲染，默认选中第一条', (tester) async {
      await _pumpSheet(
        tester,
        torrents: [_middle, _unknownTime, _newest, _oldest],
        onConfirm: (_) {},
      );

      expect(_radioValues(tester),
          [_newest.hash, _middle.hash, _oldest.hash, _unknownTime.hash]);
      expect(_groupValue(tester), _newest.hash);
    });

    testWidgets('行内同时显示名称、格式化大小与 UTC 时间', (tester) async {
      await _pumpSheet(
        tester,
        torrents: [_newest, _oldest],
        onConfirm: (_) {},
      );

      expect(find.text('Newest Package [zip]'), findsOneWidget);
      expect(find.text('Oldest Package [zip]'), findsOneWidget);
      // 第一条有统计，第二条没有：两条副标题各自精确。
      expect(
        find.text('296.1 MB · 2025-03-04 05:06 UTC · 做种 12 / 下载 3'),
        findsOneWidget,
      );
      expect(find.text('1.0 MB · 2023-01-01 00:00 UTC'), findsOneWidget);
      expect(find.textContaining('做种'), findsOneWidget,
          reason: '未富化的条目不得出现在做种文案里');
    });

    testWidgets('点第二行后确认，onConfirm 收到第二行；取消不回调', (tester) async {
      final confirmed = <EhTorrentInfo>[];
      await _pumpSheet(
        tester,
        torrents: [_middle, _newest, _oldest],
        onConfirm: confirmed.add,
      );

      // 默认第一条 = _newest；点 _middle 后组值应切换。
      await tester.tap(find.text('Middle Package [zip]'));
      await tester.pump();
      expect(_groupValue(tester), _middle.hash);

      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pump();
      expect(confirmed.length, 1);
      expect(confirmed.single.hash, _middle.hash);
      expect(identical(confirmed.single, _middle), isTrue,
          reason: '回调里必须是被选中的那一条对象本身');

      // 面板本身不做 pop（pop 由 showEhMagnetSeedSheet 负责），所以这里
      // 仍停在原页；点取消不得再触发回调。
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pump();
      expect(confirmed.length, 1, reason: '取消不得回调 onConfirm');
    });

    testWidgets('空列表显示「暂无磁力种子」且确认禁用', (tester) async {
      await _pumpSheet(tester, torrents: const [], onConfirm: (_) {});

      expect(find.text('暂无磁力种子'), findsOneWidget);
      expect(find.byType(RadioListTile<String>), findsNothing);
      final confirm =
          tester.widget<FilledButton>(find.widgetWithText(FilledButton, '确认'));
      expect(confirm.onPressed, isNull);
    });

    testWidgets('语义 label 与可见文案一致（RadioListTile 的 MergeSemantics）',
        (tester) async {
      final handle = tester.ensureSemantics();
      await _pumpSheet(tester, torrents: [_newest], onConfirm: (_) {});

      // 期望值来自同一条可见文案：名称 + 副标题，中间用换行分隔。
      expect(
        torrentSemanticsLabel(_newest),
        'Newest Package [zip]\n'
        '296.1 MB · 2025-03-04 05:06 UTC · 做种 12 / 下载 3',
        reason: '函数本身必须与 UI 里 title/subtitle 的拼接口径一致',
      );
      expect(find.bySemanticsLabel(torrentSemanticsLabel(_newest)),
          findsOneWidget,
          reason: '读屏读到的就是用户看到的名称、大小、时间与做种数');
      // 行仍是可点节点：语义里必须带 onTap（不能被额外 Semantics 包掉）。
      final node = tester.getSemantics(
          find.bySemanticsLabel(torrentSemanticsLabel(_newest)));
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      handle.dispose();
    });

    testWidgets('标题：传画廊标题则显示，未传用「选择磁力种子」', (tester) async {
      await _pumpSheet(
        tester,
        torrents: [_newest],
        galleryTitle: 'Some Gallery Title',
        onConfirm: (_) {},
      );
      expect(find.text('Some Gallery Title'), findsOneWidget);
      expect(find.text('选择磁力种子'), findsNothing);

      await _pumpSheet(tester, torrents: [_newest], onConfirm: (_) {});
      expect(find.text('选择磁力种子'), findsOneWidget);
    });

    testWidgets('长名称限制 2 行并省略，不撑破布局', (tester) async {
      final longName = 'Very Long Torrent Name ${'x' * 300} [zip]';
      await _pumpSheet(
        tester,
        torrents: [
          _torrent(hash: _hash('a'), name: longName, added: 1741064767),
        ],
        size: const Size(320, 640),
        onConfirm: (_) {},
      );
      final title = tester.widget<Text>(find.text(longName));
      expect(title.maxLines, 2);
      expect(title.overflow, TextOverflow.ellipsis);
      expect(tester.takeException(), isNull);
    });

    testWidgets('375×667 + TextScaler 2.0 无溢出，列表可滚，取消/确认可命中',
        (tester) async {
      final many = List<EhTorrentInfo>.generate(
        12,
        (i) => _torrent(
          hash: _hash('0123456789abcdef'[i]),
          name: 'Torrent #$i with a fairly long display name',
          added: 1700000000 + i,
          contentBytes: 310511523 + i,
          seeds: i,
          leechers: i * 2,
        ),
      );
      await _pumpSheet(
        tester,
        torrents: many,
        galleryTitle: 'A Gallery Title That Is Long Enough To Wrap',
        size: const Size(375, 667),
        textScale: 2.0,
        onConfirm: (_) {},
      );

      expect(tester.takeException(), isNull, reason: '大字号下不得 RenderFlex overflow');

      // 列表被 60% 屏高约束住，超出部分靠面板内滚动。
      final scrollable = tester.widget<ListView>(find.byType(ListView));
      expect(scrollable.shrinkWrap, isTrue);
      final listHeight = tester.getSize(find.byType(ListView)).height;
      expect(listHeight, lessThanOrEqualTo(667 * .6 + 0.5));
      expect(many.length, 12);
      expect(
        tester.getSize(find.byType(ListView)).height,
        lessThan(12 * 48.0),
        reason: '12 行在 2.0 字号下必然高于 60% 屏高，说明受约束而非无限展开',
      );

      // 底部按钮始终可见可点（在滚动区域之外）。
      expect(find.widgetWithText(TextButton, '取消'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '确认'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });
}
