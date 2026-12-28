/// EH 详情页「下载选项」弹窗的离线 widget 测试（计划 84 §7-B，测试 5~11）。
///
/// 全部走页面级注入 `EhDownloadTestHooks`：假种子 loader、假归档 loader、
/// 假可用性探测、假入队，不依赖真实网络 / `OnlineDownloadManager` 单例 /
/// 真实 BT 引擎。锁住的契约：
/// - 第三项「磁力下载」存在且文案原文；
/// - 五种状态（可用 / 加载中 / 无磁力 / 失败可重试 / 平台不支持）的
///   `enabled` 与文案；
/// - 平台不支持时不发起 gdata 请求；身份缺失进失败态而不是空态；
/// - 重试真的再次请求；
/// - 确认磁力 → 先关弹窗再开种子面板 → 选中后 `enqueueMagnet` 收到具体 torrent；
/// - 普通下载 / 归档下载（0/1/2）的行为、文案、顺序逐字回归；
/// - 375×667 + TextScaler 2.0 下无溢出、弹窗可滚、取消/确认可命中。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/eh_network/eh_torrent_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/eh_magnet_seed_sheet.dart';

const String _link = 'https://e-hentai.org/g/2231376/a7584a5932/';

String _hash(String c) => List<String>.filled(40, c).join();

Gallery _gallery({
  String link = _link,
  Map<String, String>? auth = const {
    'gid': '2231376',
    'token': 'a7584a5932',
    'archiveDownload': '',
  },
}) =>
    Gallery(
      'Magnet Entry Gallery',
      'doujinshi',
      '2026-12-07 00:00',
      'Uploader',
      4.5,
      '4.5',
      '',
      const {
        'language': ['chinese']
      },
      const [],
      auth,
      false,
      link,
      '20',
      20,
      const [],
      'jpg',
      1200,
      null,
    );

Gallery _galleryWithArchive() => _gallery(auth: const {
      'gid': '2231376',
      'token': 'a7584a5932',
      'archiveDownload': 'https://e-hentai.org/archiver.php?gid=2231376',
    });

EhTorrentInfo _torrent({
  required String hashSeed,
  required String name,
  required int added,
  int contentBytes = 310511523,
}) =>
    EhTorrentInfo(
      hash: _hash(hashSeed),
      name: name,
      added: added,
      torrentBytes: 12256,
      contentBytes: contentBytes,
    );

final _older = _torrent(
  hashSeed: 'b',
  name: 'Older Version [zip]',
  added: 1672531200,
  contentBytes: 1024 * 1024,
);
final _newer = _torrent(
  hashSeed: 'a',
  name: 'Newer Version [zip]',
  added: 1741064767,
);

/// 记录所有钩子调用，便于断言"调用了几次""收到了什么"。
class _Recorder {
  int torrentCalls = 0;
  int archiveCalls = 0;
  int availableCalls = 0;
  final List<(String, String)> torrentArgs = [];
  final List<(Gallery, int)> enqueued = [];
  final List<(Gallery, EhTorrentInfo)> enqueuedMagnets = [];
  bool available = true;
  Future<Res<List<EhTorrentInfo>>> Function(int call)? torrentLoader;
  Future<Res<ArchiveDownloadInfo>> Function(String url)? archiveLoader;

  EhDownloadTestHooks hooks() => EhDownloadTestHooks(
        loadTorrents: (gid, token, {galleryLink}) {
          torrentCalls++;
          torrentArgs.add((gid, token));
          final loader = torrentLoader;
          if (loader == null) return Future.value(const Res(<EhTorrentInfo>[]));
          return loader(torrentCalls);
        },
        loadArchiveInfo: (url) {
          archiveCalls++;
          final loader = archiveLoader;
          if (loader == null) {
            return Future.value(const Res<ArchiveDownloadInfo>(
              ArchiveDownloadInfo('1.2 GB', '400 MB', '100 GP', '30 GP', null),
            ));
          }
          return loader(url);
        },
        enqueueDownload: (gallery, type) {
          enqueued.add((gallery, type));
          return Future.value(const Res(true));
        },
        enqueueMagnet: (gallery, torrent) {
          enqueuedMagnets.add((gallery, torrent));
          return Future.value(const Res(true));
        },
        checkAvailable: () {
          availableCalls++;
          return Future.value(available);
        },
      );
}

/// 把 `onDownload` 跑起来：先 pump 带 Navigator 的宿主拿 context，
/// 再**不 await** 地调 `onDownload`（它会挂到弹窗关闭），靠 pump 驱动交互。
///
/// `page.onDownload` 的返回值刻意丢掉：它只在弹窗关闭后才完成，
/// 等它会死锁在这里；需要验证"最终入队"时断言假入队的调用记录。
Future<void> _openDownloadDialog(
  WidgetTester tester,
  Gallery gallery, {
  EhDownloadTestHooks? hooks,
  Size size = const Size(500, 900),
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  late BuildContext pageContext;
  await tester.pumpWidget(MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: Scaffold(
      body: Builder(builder: (context) {
        pageContext = context;
        return const SizedBox.expand();
      }),
    ),
  ));
  final page = EhentaiComicPageV2(gallery.link, debugHooks: hooks);
  // 故意不 await：该 Future 直到弹窗关闭才完成。
  unawaited(page.onDownload(pageContext, gallery));
  await tester.pump();
  await tester.pump();
}

/// 让钩子里的 Future 落地并完成重建。
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump();
}

RadioListTile<int> _magnetTile(WidgetTester tester) =>
    tester.widget<RadioListTile<int>>(find.ancestor(
      of: find.text('磁力下载'),
      matching: find.byType(RadioListTile<int>),
    ));

String _subtitleOf(WidgetTester tester, String titleText) {
  final tile = tester.widget<RadioListTile<int>>(find.ancestor(
    of: find.text(titleText),
    matching: find.byType(RadioListTile<int>),
  ));
  return (tile.subtitle as Text).data!;
}

/// 一个 radio 行**实际生效**的可用性。
///
/// 不能直接读 `widget.enabled`：它是 `bool?`，`null` 表示"由上层决定"
/// （本弹窗三档都用默认值，靠 `RadioGroup.onChanged` 决议），断言 `== true`
/// 会把"确实可用"误判成失败。这里按 `RadioListTile` 自己的口径还原：
/// 显式值优先；否则本行有 `onChanged` 或所在 `RadioGroup` 有 `onChanged` 即可用。
bool _radioEnabled(WidgetTester tester, int value) {
  final tile = tester.widget<RadioListTile<int>>(find.byWidgetPredicate(
    (w) => w is RadioListTile<int> && w.value == value,
  ));
  if (tile.enabled != null) return tile.enabled!;
  final group = tester.widget<RadioGroup<int>>(
    find.byType(RadioGroup<int>),
  );
  return tile.onChanged != null || group.onChanged != null;
}

/// 当前 `RadioGroup` 的选中值。
int? _selected(WidgetTester tester) =>
    tester.widget<RadioGroup<int>>(find.byType(RadioGroup<int>)).groupValue;

Future<void> _tapText(WidgetTester tester, String text) async {
  await tester.tap(find.text(text));
  await tester.pump();
}

Future<void> _tapButton(WidgetTester tester, String label) async {
  await tester.tap(find.widgetWithText(FilledButton, label));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

void main() {
  group('磁力项五种状态', () {
    testWidgets('可用：enabled +「N 个版本」，选磁力→确认→选第二条→确认后入队具体 torrent',
        (tester) async {
      final recorder = _Recorder()
        ..torrentLoader = (_) =>
            Future.value(Res<List<EhTorrentInfo>>([_older, _newer]));
      await _openDownloadDialog(tester, _gallery(), hooks: recorder.hooks());
      await _settle(tester);

      expect(find.text('下载选项'), findsOneWidget);
      expect(find.text('磁力下载'), findsOneWidget, reason: '第三项必须存在');
      final tile = _magnetTile(tester);
      expect(tile.value, 3);
      expect(_radioEnabled(tester, 3), isTrue);
      expect((tile.subtitle as Text).data,
          'BT 下载后自动解开入库（2 个版本）');

      // 选中磁力项。
      await _tapText(tester, '磁力下载');
      expect(tester.widget<RadioGroup<int>>(find.byType(RadioGroup<int>)),
          isNotNull);

      // 确认：弹窗关闭 → 种子面板打开（页面里不应残留「下载选项」）。
      await _tapButton(tester, '确认');
      await tester.pumpAndSettle();
      expect(find.text('下载选项'), findsNothing, reason: '必须先关下载弹窗再开面板');
      expect(find.byType(EhMagnetSeedSheet), findsOneWidget);
      expect(find.text('Newer Version [zip]'), findsOneWidget);
      expect(find.text('Older Version [zip]'), findsOneWidget);
      // 面板标题取画廊标题。
      expect(find.text('Magnet Entry Gallery'), findsOneWidget);

      // 面板内默认选中第一条（最新的），改选第二条后确认。
      await tester.tap(find.text('Older Version [zip]'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();

      expect(find.byType(EhMagnetSeedSheet), findsNothing);
      expect(recorder.enqueuedMagnets.length, 1);
      expect(recorder.enqueuedMagnets.single.$2.hash, _older.hash);
      expect(recorder.enqueuedMagnets.single.$2.name, 'Older Version [zip]');
      expect(recorder.enqueuedMagnets.single.$1.link, _link);
      expect(recorder.enqueued.isEmpty, isTrue, reason: '磁力不得走逐页入队');
      expect(recorder.torrentArgs.single, ('2231376', 'a7584a5932'));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('空态：禁用 +「该画廊暂无磁力种子」，点它不改变选中项', (tester) async {
      final recorder = _Recorder()
        ..torrentLoader = (_) => Future.value(const Res(<EhTorrentInfo>[]));
      await _openDownloadDialog(tester, _gallery(), hooks: recorder.hooks());
      await _settle(tester);

      final tile = _magnetTile(tester);
      expect(_radioEnabled(tester, 3), isFalse);
      expect((tile.subtitle as Text).data, '该画廊暂无磁力种子');
      expect(tile.secondary, isNull, reason: '空态不给重试（重试也不会变）');

      final before = tester
          .widget<RadioGroup<int>>(find.byType(RadioGroup<int>))
          .groupValue;
      await _tapText(tester, '磁力下载');
      final after = tester
          .widget<RadioGroup<int>>(find.byType(RadioGroup<int>))
          .groupValue;
      expect(after, before, reason: '禁用项点击后选中项不得改变');
      expect(recorder.torrentCalls, 1);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('失败 + 重试：首次报错→禁用+文案+重试可点→重试再次请求并变可用',
        (tester) async {
      final recorder = _Recorder()
        ..torrentLoader = (call) => call == 1
            ? Future.value(const Res<List<EhTorrentInfo>>.error('boom'))
            : Future.value(Res<List<EhTorrentInfo>>([_newer]));
      await _openDownloadDialog(tester, _gallery(), hooks: recorder.hooks());
      await _settle(tester);

      var tile = _magnetTile(tester);
      expect(_radioEnabled(tester, 3), isFalse);
      expect((tile.subtitle as Text).data, '磁力信息加载失败');
      expect(find.widgetWithText(TextButton, '重试'), findsOneWidget);
      expect(recorder.torrentCalls, 1);

      await tester.tap(find.widgetWithText(TextButton, '重试'));
      await _settle(tester);

      expect(recorder.torrentCalls, 2, reason: '重试必须真的再次请求');
      tile = _magnetTile(tester);
      expect(_radioEnabled(tester, 3), isTrue);
      expect((tile.subtitle as Text).data, 'BT 下载后自动解开入库（1 个版本）');
      expect(find.widgetWithText(TextButton, '重试'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('平台不支持：禁用 +「当前平台暂不支持磁力下载」且不发 gdata 请求',
        (tester) async {
      final recorder = _Recorder()
        ..available = false
        ..torrentLoader = (_) =>
            Future.value(Res<List<EhTorrentInfo>>([_newer]));
      await _openDownloadDialog(tester, _gallery(), hooks: recorder.hooks());
      await _settle(tester);

      final tile = _magnetTile(tester);
      expect(_radioEnabled(tester, 3), isFalse);
      expect((tile.subtitle as Text).data, '当前平台暂不支持磁力下载');
      expect(tile.secondary, isNull, reason: '不支持不给重试');
      expect(recorder.torrentCalls, 0, reason: '不可用平台不得白发 gdata 请求');
      expect(recorder.availableCalls, 1);
      expect(find.text('该画廊暂无磁力种子'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('加载中：单帧后显示「正在加载磁力信息…」且禁用', (tester) async {
      final pending = Completer<Res<List<EhTorrentInfo>>>();
      final recorder = _Recorder()..torrentLoader = (_) => pending.future;
      await _openDownloadDialog(tester, _gallery(), hooks: recorder.hooks());
      await tester.pump();

      final tile = _magnetTile(tester);
      expect(_radioEnabled(tester, 3), isFalse);
      expect((tile.subtitle as Text).data, '正在加载磁力信息…');
      expect(tile.secondary, isA<SizedBox>());
      expect(
        find.descendant(
          of: find.byType(RadioListTile<int>),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );

      // 完成挂起的请求后应切换到可用态。
      pending.complete(Res<List<EhTorrentInfo>>([_newer]));
      await _settle(tester);
      expect(_radioEnabled(tester, 3), isTrue);
      expect(recorder.torrentCalls, 1, reason: '只能触发一次懒加载');
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('身份缺失与校验', () {
    testWidgets('link 与 auth 都取不到 gid/token → 失败态而不是「暂无磁力种子」',
        (tester) async {
      final recorder = _Recorder()
        ..torrentLoader = (_) =>
            Future.value(const Res<List<EhTorrentInfo>>.error('should not call'));
      final gallery = _gallery(
        link: 'https://example.com/not-a-gallery',
        auth: const {'archiveDownload': ''},
      );
      await _openDownloadDialog(tester, gallery, hooks: recorder.hooks());
      await _settle(tester);

      final tile = _magnetTile(tester);
      expect(_radioEnabled(tester, 3), isFalse);
      expect((tile.subtitle as Text).data, '磁力信息加载失败');
      expect(find.text('该画廊暂无磁力种子'), findsNothing);
      expect(find.widgetWithText(TextButton, '重试'), findsOneWidget);

      // 重试仍失败（身份依旧缺失），状态与文案保持一致。
      await tester.tap(find.widgetWithText(TextButton, '重试'));
      await _settle(tester);
      expect((_magnetTile(tester).subtitle as Text).data, '磁力信息加载失败');
      expect(find.text('该画廊暂无磁力种子'), findsNothing);
      expect(recorder.torrentCalls, 0, reason: '身份缺失不发请求');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('link 无 gid/token 但 auth 有 → 用 auth 的身份查询', (tester) async {
      final recorder = _Recorder()
        ..torrentLoader = (_) =>
            Future.value(Res<List<EhTorrentInfo>>([_newer]));
      final gallery = _gallery(
        link: 'https://e-hentai.org/s/abcdef/2231376-1',
        auth: const {'gid': '2231376', 'token': 'a7584a5932'},
      );
      await _openDownloadDialog(tester, gallery, hooks: recorder.hooks());
      await _settle(tester);

      expect(recorder.torrentArgs.single, ('2231376', 'a7584a5932'));
      expect(_radioEnabled(tester, 3), isTrue);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('普通下载 / 归档下载回归（0/1/2 逐字不动）', () {
    testWidgets('归档文案与顺序不变，0/1/2 分别入队', (tester) async {
      final recorder = _Recorder()
        ..torrentLoader = (_) =>
            Future.value(Res<List<EhTorrentInfo>>([_newer]));
      await _openDownloadDialog(tester, _galleryWithArchive(),
          hooks: recorder.hooks());
      await _settle(tester);

      expect(find.text('普通下载'), findsOneWidget);
      expect(find.text('归档下载'), findsOneWidget);
      expect(_subtitleOf(tester, '普通下载'), '逐页下载，支持断点续传');
      expect(recorder.archiveCalls, 1);

      // 展开归档分组。
      await _tapText(tester, '归档下载');
      await tester.pumpAndSettle();
      expect(find.text('Original'), findsOneWidget);
      expect(find.text('Resample'), findsOneWidget);
      expect(_subtitleOf(tester, 'Original'), '100 GP  1.2 GB');
      expect(_subtitleOf(tester, 'Resample'), '30 GP  400 MB');

      // 顺序：普通下载 → 归档下载分组 → 磁力下载（第三项）。
      final order = tester
          .widgetList<Widget>(find.byType(RadioListTile<int>))
          .map((w) => (w as RadioListTile<int>).value)
          .toList();
      expect(order, [0, 1, 2, 3]);

      await _tapButton(tester, '确认');
      await tester.pumpAndSettle();
      expect(recorder.enqueued.map((e) => e.$2).toList(), [0]);
      expect(recorder.enqueuedMagnets, isEmpty);

      // 1（Original）
      await _openDownloadDialog(tester, _galleryWithArchive(),
          hooks: recorder.hooks());
      await _settle(tester);
      await _tapText(tester, '归档下载');
      await tester.pumpAndSettle();
      await _tapText(tester, 'Original');
      await _tapButton(tester, '确认');
      await tester.pumpAndSettle();

      // 2（Resample）
      await _openDownloadDialog(tester, _galleryWithArchive(),
          hooks: recorder.hooks());
      await _settle(tester);
      await _tapText(tester, '归档下载');
      await tester.pumpAndSettle();
      await _tapText(tester, 'Resample');
      await _tapButton(tester, '确认');
      await tester.pumpAndSettle();

      expect(recorder.enqueued.map((e) => e.$2).toList(), [0, 1, 2]);
      expect(recorder.enqueuedMagnets, isEmpty);
      expect(find.byType(EhMagnetSeedSheet), findsNothing,
          reason: '普通/归档确认后不得打开种子面板');
      // 种子名从未出现在 UI 上（0/1/2 路径不展示磁力数据）。
      expect(find.text('Newer Version [zip]'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('磁力入队结果写入失败反馈（走 enqueueDownloadWithFeedback）',
        (tester) async {
      final recorder = _Recorder()
        ..torrentLoader = (_) =>
            Future.value(Res<List<EhTorrentInfo>>([_newer]));
      final hooks = EhDownloadTestHooks(
        loadTorrents: recorder.hooks().loadTorrents,
        checkAvailable: recorder.hooks().checkAvailable,
        enqueueMagnet: (gallery, torrent) {
          recorder.enqueuedMagnets.add((gallery, torrent));
          return Future.value(const Res<bool>.error('boom'));
        },
      );
      await _openDownloadDialog(tester, _gallery(), hooks: hooks);
      await _settle(tester);

      await _tapText(tester, '磁力下载');
      await _tapButton(tester, '确认');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(recorder.enqueuedMagnets.length, 1);
      expect(find.text('入队失败，请重试'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('几何与可滚动', () {
    testWidgets('375×667 + TextScaler 2.0：无溢出、弹窗可滚、取消/确认可命中',
        (tester) async {
      final recorder = _Recorder()
        ..torrentLoader = (_) =>
            Future.value(Res<List<EhTorrentInfo>>([_newer]));
      await _openDownloadDialog(
        tester,
        _galleryWithArchive(),
        hooks: recorder.hooks(),
        size: const Size(375, 667),
        textScale: 2.0,
      );
      await _settle(tester);
      await _tapText(tester, '归档下载');
      await tester.pumpAndSettle();

      // 展开归档 + 2.0 字号后内容必然高于可用高：必须可滚且不溢出。
      expect(tester.takeException(), isNull, reason: '不得 RenderFlex overflow');
      final scrollView = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(SingleChildScrollView),
      );
      expect(scrollView, findsOneWidget);
      final position = tester
          .state<ScrollableState>(find.descendant(
            of: scrollView,
            matching: find.byType(Scrollable),
          ))
          .position;
      expect(position.axisDirection, AxisDirection.down);

      // 滚动到底后仍能命中磁力项与两个按钮。
      await tester.drag(scrollView, const Offset(0, -400));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('磁力下载'), findsOneWidget);
      expect(find.widgetWithText(TextButton, '取消'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(find.text('下载选项'), findsNothing);
      expect(find.byType(EhMagnetSeedSheet), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('375×667 + 2.0 字号下「确认」可命中并正常入队', (tester) async {
      final recorder = _Recorder()
        ..torrentLoader = (_) =>
            Future.value(Res<List<EhTorrentInfo>>([_newer]));
      await _openDownloadDialog(
        tester,
        _gallery(),
        hooks: recorder.hooks(),
        size: const Size(375, 667),
        textScale: 2.0,
      );
      await _settle(tester);

      expect(tester.takeException(), isNull);
      await _tapText(tester, '磁力下载');
      final confirm = find.widgetWithText(FilledButton, '确认');
      expect(confirm, findsOneWidget);
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(EhMagnetSeedSheet), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();
      expect(recorder.enqueuedMagnets.length, 1);
      expect(recorder.enqueuedMagnets.single.$2.hash, _newer.hash);
      await tester.pumpWidget(const SizedBox());
    });
  });
}

