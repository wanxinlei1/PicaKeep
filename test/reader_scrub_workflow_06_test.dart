// 06 §5.7.1：底部拖条的**专用直接定位**入口（scrubToPage）真实工作流测试。
//
// 这里刻意不用"假滑杆"：真实 CustomSlider 只接了 `onTapDown` /
// `onVerticalDragUpdate` 两个手势，并且都用 GestureDetector 的
// `localPosition.dx` 换算页码（见 lib/components/custom_slider.dart）。
// 所以本文件用真实指针事件按真实像素宽度驱动它，断言"每次 move 都落到最新目标、
// 且是直接定位而不是 target±1 预跳 + 300ms 动画"。
//
// 阅读器本身全部走生产实现：真实 ComicReadingPageLogic、真实 PageView /
// ScrollablePositionedList、真实 PNG 文件解码。图片只是任务自建的小 PNG，
// **高度逐页不同**，因此"屏上的像素高度"能唯一反推页码 —— 这是本文件不照抄
// reading_logic 映射算式的独立证据（只断言变量等于目标页码会自证其说）。
//
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/base.dart';
import 'package:picakeep/components/custom_slider.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_loader/original_reader_image_provider.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/image_pipeline/image_work_scheduler.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/foundation/local_favorites.dart' show FavoriteType;
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart' as reader;
import 'package:picakeep/tools/translations.dart';

import 'support/image_disk_quota_fixture.dart';

/// 每页一个真实 PNG，高度逐页不同：像素高度 → 页码，唯一对应。
int _pngHeight(int pageIndex) => 40 + pageIndex * 4;

/// 按真实 SDK 显示键采证；fileBuffers 只在原文件已经读成 ImmutableBuffer 后累加。
class _PageWork {
  _PageWork(this.provider);

  final OriginalReaderImageProvider provider;
  int sourceResolves = 0;
  int fileBuffers = 0;
  int decodes = 0;

  /// 本 fixture 真正发起过的 SDK 加载数，以及已经被 owner 监听器消费结局的次数。
  int loads = 0;
  int settled = 0;

  /// 会话退出时被真实取消、并由本文件的 owner 错误监听器消费的加载次数。
  ///
  /// 只统计"取消哨兵 + 本 provider 的 abort 已触发"这一条；其它错误一律原对象
  /// 原栈重抛回 SDK，不会被这里吞掉。
  int cancellations = 0;

  (int, int, int) get counts => (sourceResolves, fileBuffers, decodes);
}

/// 保留生产 obtainKey/loadImage 的完整路径，只包裹 SDK 的 decode 回调。
/// 门只延迟冷页的真实解码，不制造像素、不预热、不改变缓存容量。
class _ObservedOriginalProvider
    extends ImageProvider<OriginalReaderImageProvider> {
  _ObservedOriginalProvider(this.original, this.work, this.decodeGate);

  final OriginalReaderImageProvider original;
  final _PageWork work;
  final Completer<void>? decodeGate;

  @override
  Future<OriginalReaderImageProvider> obtainKey(
          ImageConfiguration configuration) =>
      original.obtainKey(configuration);

  @override
  ImageStreamCompleter loadImage(
      OriginalReaderImageProvider key, ImageDecoderCallback decode) {
    final completer = original.loadImage(key, (buffer, {getTargetSize}) async {
      work.fileBuffers++;
      if (decodeGate != null) await decodeGate!.future;
      work.decodes++;
      return decode(buffer, getTargetSize: getTargetSize);
    });
    _ownLoad(completer, original.abortSignal);
    return completer;
  }

  /// 本 fixture 发起的这次加载，必须由本 fixture 自己消费它的结局。
  ///
  /// 为什么不靠 SDK 缓存或控件监听：`MultiFrameImageStreamCompleter` 的
  /// codec-ready 失败走 `reportError(silent: true)`，而 `reportError` **只在至少
  /// 一个监听器正常返回时**才认为错误已被处理；`ImageCache` 的 pending 监听器没有
  /// error 回调，阅读器退出时控件又会 `_detach()`。两者都不算消费，于是这次真实
  /// 取消就变成"无人认领"的 `FlutterError`（B57 的 4 个失败正是这条链）。
  ///
  /// 这里不是过滤异常，而是补上真实归属，且不改变其它错误的既有待遇：
  /// - 取消哨兵（本 provider 的 abort 已触发）→ 计数并返回，算已消费；
  /// - 其它任何错误 → 原对象原栈重抛。SDK 对同一对象不会二次包装，`handled`
  ///   保持 false，于是照旧交给 `FlutterError`（控件在听时仍由控件消费）。
  ///
  /// 本文件的每一页都是单帧 PNG：首帧回调与 SDK 自己 `_codec?.dispose()` 在同一个
  /// 同步 turn 内完成，因此"首帧后解绑"不会漏掉后续错误；把监听器一直留到 teardown
  /// 反而会挡住 completer 释放 codec 与文件租约。
  void _ownLoad(ImageStreamCompleter completer, StreamImageAbortSignal? abort) {
    work.loads++;
    var attached = false;
    late final ImageStreamListener listener;
    // 结局一到就摘掉：这个监听器只在"这一次加载尚未收敛"的窗口内存在，
    // 不能变成让 completer 永远无法释放 codec/文件租约的长挂监听。
    void detach() {
      if (!attached) return;
      attached = false;
      completer.removeListener(listener);
    }

    listener = ImageStreamListener((ImageInfo info, bool _) {
      info.dispose();
      work.settled++;
      detach();
    }, onError: (Object error, StackTrace? stack) {
      work.settled++;
      detach();
      if (_isOwnCancellation(abort, error)) {
        work.cancellations++;
        return;
      }
      // 与"没有这个监听器"完全一致：让 SDK 自己继续上报这条真实失败。
      Error.throwWithStackTrace(error, stack ?? StackTrace.current);
    });
    // addListener 对已有图像的 completer 会同步回调；先置位再加，才不会有
    // "监听器已挂上、detach 却因未初始化而失效"的窗口。本 fixture 每次都是
    // 全新 completer，这条同步分支实际不会走到，此处只保证顺序本身自洽。
    attached = true;
    completer.addListener(listener);
  }

  /// 严格的取消判定：错误必须是本 provider 在**自己 abort 已触发**后抛出的取消
  /// 哨兵之一。
  ///
  /// 三个哨兵都只由同一条取消链产生，且前提都是 abort 已触发：
  /// 1) `_loadAsync`/`obtainKey`/`getNextFrame` 的 abort 检查 ——
  ///    `Original reader image cancelled`；
  /// 2) abort 绑定先 dispose 了 codec，随后 SDK 求帧撞到的已释放哨兵 ——
  ///    `Original reader codec has been disposed`；
  /// 3) 同一 abort 经 `_OriginalReaderAbortBinding` 取消了页源侧的
  ///    `ReaderPageCancellation`，在 `openOriginalFile`/`verifyCurrent` 的检查点
  ///    抛出 —— `Reader page load cancelled`（见 reader_page_source.dart:53）。
  ///
  /// 只看文本会把"任何 StateError"洗白；只看 abort 会把 abort 之前就发生的真实
  /// 失败洗白。所以两者必须同时成立。其它失败（含
  /// `Original source changed while this page was selected`）一律重抛。
  bool _isOwnCancellation(StreamImageAbortSignal? abort, Object error) {
    if (abort?.isAborted != true) return false;
    if (error is! StateError) return false;
    final message = error.message;
    return message == 'Original reader image cancelled' ||
        message == 'Original reader codec has been disposed' ||
        message == 'Reader page load cancelled';
  }
}

class _TrackingPageController extends PageController {
  _TrackingPageController({super.initialPage = 1});

  int jumps = 0;
  Object? failNextJump;

  @override
  void jumpToPage(int page) {
    jumps++;
    final error = failNextJump;
    failNextJump = null;
    if (error != null) throw error;
    super.jumpToPage(page);
  }
}

/// 首次 resolve 后**挂起**，直到测试放行才以取消错误结束的 provider。
///
/// 用来精确制造"取消先发生、失败回调后到"的真实顺序：`Image` 的
/// `errorBuilder` 只有在 error 真的到达之后才会执行，所以取消必须发生在
/// 这个窗口里，才能验证"取消不是失败"的静默契约。
class _CancelThenFailProvider
    extends ImageProvider<_CancelThenFailProvider> {
  _CancelThenFailProvider(this.release);

  final Completer<void> release;

  @override
  Future<_CancelThenFailProvider> obtainKey(ImageConfiguration configuration) =>
      Future<_CancelThenFailProvider>.value(this);

  @override
  ImageStreamCompleter loadImage(
      _CancelThenFailProvider key, ImageDecoderCallback decode) {
    return MultiFrameImageStreamCompleter(
      codec: () async {
        await release.future;
        // 与 `DioExceptionType.cancel` 同族的取消哨兵：终态、不自动重试。
        throw StateError('Image load aborted');
      }(),
      scale: 1.0,
      debugLabel: 'cancel-then-fail',
    );
  }
}

/// 立即以终态错误结束的 provider：用来证明"真实失败仍然显示重试"。
class _AlwaysFailingProvider extends ImageProvider<_AlwaysFailingProvider> {
  @override
  Future<_AlwaysFailingProvider> obtainKey(
          ImageConfiguration configuration) =>
      Future<_AlwaysFailingProvider>.value(this);

  @override
  ImageStreamCompleter loadImage(
      _AlwaysFailingProvider key, ImageDecoderCallback decode) {
    return MultiFrameImageStreamCompleter(
      codec: Future<ui.Codec>.error(
          StateError('deterministic terminal failure'),
          StackTrace.current),
      scale: 1.0,
      debugLabel: 'always-failing',
    );
  }
}

class _ScrubReadingData extends ReadingData {
  _ScrubReadingData(this.root, this.fixtureId, this.pages, this.type,
      {this.chapters = 1}) {
    instances.add(this);
  }

  /// 本次用例创建过的全部会话，包括用例中途替换 `logic.data` 的那一个。
  ///
  /// 退出账本必须覆盖**所有**真实会话：只检查 `mount` 里那一个会漏掉替换后的
  /// 会话，让"无人认领的加载"从缺口溜走。
  static final instances = <_ScrubReadingData>[];

  final Directory root;
  final String fixtureId;
  final int pages;
  final ComicType type;
  final int chapters;

  final workByPage = <(int, int), _PageWork>{};
  final decodeGates = <int, Completer<void>>{};

  /// 每次 `createOriginalImageProvider` 都按 **1-based** 页号追加一次。
  ///
  /// `workByPage` 用 `putIfAbsent` 只保留首次，看不到"同一窗口被重新登记"；
  /// 95 的用例靠这张追加表区分「provider 是否被创建」与「被创建了几次」——
  /// 预载窗口的登记与清理都只能通过"是否重新创建"观察。
  final createdPages = <int>[];

  /// 已发起、但还没有收敛结局（出图或报错）的加载，1-based 页号。
  ///
  /// 这是"本 fixture 发出的每个异步加载都必须有 owner 消费"的可见账本，
  /// 用于在退出时证明没有留下无人认领的进行中任务。
  List<int> get unsettledLoads => [
        for (final entry in workByPage.entries)
          if (entry.value.loads != entry.value.settled) entry.key.$2 + 1
      ]..sort();

  /// 被 owner 监听器消费掉的真实取消次数，用于区分"正常收敛"与"被丢弃"。
  int get consumedCancellations =>
      workByPage.values.fold(0, (sum, work) => sum + work.cancellations);

  /// 跨全部会话的退出账本（含用例中途替换掉的 `logic.data`）。
  static List<int> get allUnsettledLoads => [
        for (final session in instances) ...session.unsettledLoads,
      ]..sort();

  static int get allConsumedCancellations =>
      instances.fold(0, (sum, session) => sum + session.consumedCancellations);

  @override
  ImageProvider createOriginalImageProvider(int ep, int page, String url,
      {StreamImageAbortSignal? abortSignal,
      int priority = 0,
      int distance = 0,
      String? epochKey,
      VoidCallback? onEvicted}) {
    createdPages.add(page + 1);
    // 96：把排队优先级/距离/纪元键与"淘汰即静默取消"原样交给生产实现，
    // 夹具只观察页号；新参数带默认值，旧用例不传也不会改变行为。
    readerPriorityCalls.add((page: page, priority: priority, distance: distance));
    final original = super.createOriginalImageProvider(ep, page, url,
        abortSignal: abortSignal,
        priority: priority,
        distance: distance,
        epochKey: epochKey,
        onEvicted: onEvicted) as OriginalReaderImageProvider;
    final work = workByPage.putIfAbsent((ep, page), () => _PageWork(original));
    return _ObservedOriginalProvider(original, work, decodeGates[page]);
  }

  /// 96：生产代码每次创建 provider 时带来的排队参数（0-based 页号）。
  final readerPriorityCalls =
      <({int page, int priority, int distance})>[];

  List<String> get urls => List.generate(pages, (i) => '$i');

  File fileFor(int page) => File('${root.path}/$fixtureId-$page.png');

  @override
  String get id => fixtureId;
  @override
  String get downloadId => id;
  @override
  String get sourceKey => 'jm';
  @override
  String get title => '拖条工作流测试';
  @override
  ComicType get comicType => type;
  @override
  FavoriteType get favoriteType => FavoriteType.jm;
  @override
  bool get hasEp => chapters > 0;
  @override
  Map<String, String>? get eps =>
      hasEp ? {for (var i = 1; i <= chapters; i++) '$i': 'Chapter $i'} : null;
  @override
  bool get downloaded => false;
  @override
  Future<List<String>> loadEpNetwork(int ep) async => urls;
  @override
  String buildImageKey(int ep, int page, String url) => '$fixtureId-$ep-$page';
  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) =>
      fileFor(page).openRead();

  /// 连续模式的列表项高度由这里给出，避免零高度项让 jumpTo 的落位断言失真。
  @override
  Size? imageSize(int ep, int page, String url) =>
      Size(40, _pngHeight(page).toDouble());

  @override
  Future<ReaderPageSource> resolvePageSource(
      int ep, int page, String url) async {
    workByPage[(ep, page)]!.sourceResolves++;
    return FileReaderPageSource(
        file: fileFor(page),
        width: 40,
        height: _pngHeight(page),
        extension: '.png',
        mimeType: 'image/png',
        identity: ReaderPageIdentity(
            sourceKey: sourceKey,
            workId: id,
            downloadId: downloadId,
            episode: ep,
            page: page,
            sourceVersion: '$fixtureId-v1'));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory taskRoot;
  final pngByHeight = <int, List<int>>{};
  var fixtureSerial = 0;
  late ImageDiskQuota quota;
  final savedQuota = ImageDiskQuota.overrideForTesting;
  late List<String> savedSettings;
  late List<String> savedImplicit;
  late bool savedLogging;
  late String savedPixiv;
  late _ScrubReadingData data;
  late ComicReadingPage page;
  late ComicReadingPageLogic logic;
  var logicDisposed = false;

  /// 本用例是否真的通过 [mount] 建过阅读器。未 mount 的用例（96 的 V0
  /// 直接 pump 单个页控件）在 tearDown 里没有 logic 可清理。
  var mountedReader = false;

  setUpAll(() async {
    taskRoot = await Directory.systemTemp.createTemp('reader-scrub-06-');
    App.dataPath = taskRoot.path;
    App.cachePath = '${taskRoot.path}/cache';
    await Directory(App.cachePath).create(recursive: true);
    quota = installTaskDiskQuota(() => [App.cachePath]);
    // 95 的用例 A/C 需要第 50 页量级的目标页，故预制 64 页；前 12 页的
    // 键与高度不变，既有 21 项用例拿到的仍是同一批真实 PNG。
    for (var page = 0; page < 64; page++) {
      final height = _pngHeight(page);
      pngByHeight[height] = img.encodePng(img.Image(width: 40, height: height)
        ..clear(img.ColorRgb8(20 + page * 8, 90, 200 - page * 6)));
    }
  });
  tearDownAll(() async {
    try {
      await quota.drain();
      expect(taskRoot.uri.pathSegments.where((part) => part.isNotEmpty).last,
          startsWith('reader-scrub-06-'));
      if (await taskRoot.exists()) await taskRoot.delete(recursive: true);
    } finally {
      ImageDiskQuota.overrideForTesting = savedQuota;
    }
  });
  setUp(() {
    _ScrubReadingData.instances.clear();
    savedSettings = List.of(appdata.settings);
    savedImplicit = List.of(appdata.implicitData);
    savedLogging = LogManager.recordingEnabled;
    savedPixiv = appdata.pixivReaderPageMode;
    appdata.pixivReaderPageMode = '1';
    LogManager.recordingEnabled = false;
    appdata.settings[9] = '1';
    appdata.settings[28] = '0';
    appdata.settings[43] = '0';
    appdata.settings[49] = '0';
    appdata.settings[55] = '0';
    appdata.settings[readerImagePipelineSettingIndex] =
        const ReaderImagePipelineSettings(
                comic: ReaderDisplayMode.sharpFirst,
                illust: ReaderDisplayMode.sharpFirst)
            .encode();
    TapController.reset();
    TapController.lastScrollTime = DateTime(2023);
  });
  void disposeLogic() {
    // 不是每个用例都 mount 过阅读器（96 的 V0 直接 pump 单个页控件），
    // 所以未初始化时直接视为"无事可做"，避免 tearDown 抛 LateInitializationError。
    if (logicDisposed || !mountedReader) return;
    logicDisposed = true;
    logic.abortActiveImageLoads();
    logic.restoreReaderCacheLimits();
    TapController.reset();
    logic.clearPhotoViewControllers();
    logic.pageController.dispose();
    logic.scrollController.dispose();
    logic.focusNode.dispose();
    logic.dispose();
    StateController.remove<ComicReadingPageLogic>();
  }

  tearDown(() {
    disposeLogic();
    mountedReader = false;
    appdata.settings = savedSettings;
    appdata.implicitData = savedImplicit;
    appdata.pixivReaderPageMode = savedPixiv;
    LogManager.recordingEnabled = savedLogging;
    TapController.reset();
  });

  bool budgetsDrained() =>
      ReaderPageFileLease.activeLeaseCount == 0 &&
      !ImageWorkScheduler.shared.hasWork &&
      ImageWorkScheduler.shared.reservedBytes == 0 &&
      quota.pendingOperations == 0 &&
      quota.activeBytes == 0;

  /// 给"已经发出、已被真实取消"的加载一个有界收敛窗口。
  ///
  /// 这不是排空所有异步工作：循环只等到所有会话的 owner 账本上再没有未收敛的
  /// 加载（连续两轮为空，避免刚好落在新加载启动的间隙上），或帧/真实事件轮次
  /// 用尽。它不新增 sleep、不放宽任何业务断言；用尽后仍未收敛会在调用处的
  /// `allUnsettledLoads` 断言里以页号失败。
  Future<void> drainOwnedLoads(WidgetTester tester, {int frames = 120}) async {
    var quiet = 0;
    for (var i = 0; i < frames; i++) {
      if (_ScrubReadingData.allUnsettledLoads.isEmpty) {
        quiet++;
        if (quiet >= 2) return;
      } else {
        quiet = 0;
      }
      await tester.pump(const Duration(milliseconds: 16));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
    }
  }

  /// 屏上已解出像素的页（1-based，页号来自生产代码自己的失败诊断会话）。
  Finder pagePixels(int page) => find.descendant(
      of: find.byWidgetPredicate((widget) =>
          widget is reader.ReaderOriginalPageImage &&
          widget.failureDiagnostics?.page == page),
      matching: find.byWidgetPredicate(
          (widget) => widget is RawImage && widget.image != null));

  /// 当前已挂载（=当前屏/当前跨页）的页号，1-based，升序。
  List<int> mountedPages(WidgetTester tester) {
    final pages = <int>{};
    for (final widget in tester.widgetList<reader.ReaderOriginalPageImage>(
        find.byType(reader.ReaderOriginalPageImage))) {
      final page = widget.failureDiagnostics?.page;
      if (page != null) pages.add(page);
    }
    return pages.toList()..sort();
  }

  /// 真实解码要真实事件循环：pump 只推进假时钟，必须穿插 runAsync。
  Future<void> settlePixels(WidgetTester tester, int page,
      {int limit = 200}) async {
    for (var i = 0; i < limit; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
      if (pagePixels(page).evaluate().isNotEmpty &&
          !ImageWorkScheduler.shared.hasWork) {
        return;
      }
    }
    fail('第 $page 页的真实像素没有在 $limit 帧内就绪；'
        'mountedPages=${mountedPages(tester)}；'
        'pending=${PaintingBinding.instance.imageCache.pendingImageCount}');
  }

  /// 断言第 [page] 页此刻在屏上，且像素确实来自该页自己的 PNG。
  void expectPagePixels(WidgetTester tester, int page) {
    final images = tester.widgetList<RawImage>(pagePixels(page)).toList();
    expect(images, isNotEmpty, reason: '第 $page 页应有真实像素在屏上');
    for (final image in images) {
      expect(image.image!.height, _pngHeight(page - 1),
          reason: '第 $page 页的像素必须来自该页自己的文件（高度逐页不同）');
    }
  }

  Future<void> expectPageColor(WidgetTester tester, int page) async {
    expectPagePixels(tester, page);
    final image = tester.widgetList<RawImage>(pagePixels(page)).first.image!;
    final bytes = await tester
        .runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba));
    expect(bytes, isNotNull);
    expect(bytes!.buffer.asUint8List(bytes.offsetInBytes, 4),
        [20 + (page - 1) * 8, 90, 200 - (page - 1) * 6, 255],
        reason: '显示像素必须属于第 $page 页，不能沿用离开前的另一页');
  }

  Finder pageSlot(int page) => find.byWidgetPredicate((widget) =>
      widget is reader.ReaderOriginalPageImage &&
      widget.failureDiagnostics?.page == page);

  void expectWarmFrame(
      WidgetTester tester, int page, _PageWork work, (int, int, int) counts) {
    final slot = tester.widget<reader.ReaderOriginalPageImage>(pageSlot(page));
    expect(work.provider.imageKey, 'original-sdk:${slot.resourceKey}',
        reason: 'pending/读取/解码必须归属此帧这个 display key');
    final status =
        PaintingBinding.instance.imageCache.statusForKey(work.provider);
    expect(status.pending, isFalse, reason: 'warm 目标自身不能新增 SDK pending');
    expect(
        find.descendant(
            of: pageSlot(page),
            matching: find.byType(CircularProgressIndicator)),
        findsNothing,
        reason: 'warm 返回第一帧起不能出现 provider 槽空档');
    expect(work.counts, counts, reason: 'warm 返回不得额外解析/读取原件/解码目标');
    expectPagePixels(tester, page);
  }

  Future<void> expectContinuousTop(WidgetTester tester, int page) async {
    for (var frame = 0; frame < 40; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      final positions = logic.itemScrollListener.itemPositions.value
          .where((item) => item.index == page - 1);
      if (positions.length == 1 &&
          positions.single.itemLeadingEdge.abs() <= 1e-6 &&
          !logic.scrollController.position.isScrollingNotifier.value) {
        return;
      }
    }
    final position = logic.itemScrollListener.itemPositions.value
        .singleWhere((item) => item.index == page - 1);
    expect(position.itemLeadingEdge, closeTo(0, 1e-6),
        reason: '必须实际回到第 $page 页页首，index 相同不足以证明到位');
    expect(logic.scrollController.position.isScrollingNotifier.value, isFalse);
  }

  Finder sliderSurface() => find.descendant(
      of: find.byType(CustomSlider), matching: find.byType(GestureDetector));

  Rect sliderRect(WidgetTester tester) => tester.getRect(sliderSurface());

  /// 与 CustomSlider 一致的目标页码 → 像素位置换算（min=1、max=pages、
  /// divisions=pages-1，故每档恰好 1 页）。
  double xForPage(WidgetTester tester, int page,
      {required int pages, required bool reversed}) {
    final rect = sliderRect(tester);
    final gap = rect.width / (pages - 1);
    final offset = (page - 1) * gap;
    final x = rect.left + (reversed ? rect.width - offset : offset);
    return x.clamp(rect.left + 0.01, rect.right - 0.01).toDouble();
  }

  /// 开始一次真实拖动。
  ///
  /// CustomSlider 的连续拖动走 `onVerticalDragUpdate`，所以必须真的垂直移动超过
  /// 触摸 slop 才会被识别；识别之后每个 move 都用当前 `localPosition.dx` 直接
  /// 定位（不会攒到松手）。
  Future<TestGesture> beginScrub(WidgetTester tester,
      {required int pages, required bool reversed, int from = 1}) async {
    final rect = sliderRect(tester);
    final down = Offset(
        xForPage(tester, from, pages: pages, reversed: reversed),
        rect.center.dy);
    expect(rect.contains(down), isTrue, reason: 'down 必须落在滑杆实际 surface 内');
    final surface = tester.renderObject(sliderSurface());
    expect(
        tester
            .hitTestOnBinding(down)
            .path
            .any((entry) => entry.target == surface),
        isTrue,
        reason: '真实 hitTest 必须命中 CustomSlider 的手势 surface');
    final gesture = await tester.startGesture(down);
    await tester.pump();
    await gesture.moveBy(const Offset(0, -30));
    await tester.pump();
    await gesture.moveBy(const Offset(0, -1));
    expect(logic.index, from, reason: '真实滑杆必须接受 $from 页的竖向拖动');
    await tester.pump();
    return gesture;
  }

  Future<void> moveToPage(WidgetTester tester, TestGesture gesture, int page,
      {required int pages, required bool reversed}) async {
    final rect = sliderRect(tester);
    await gesture.moveTo(Offset(
        xForPage(tester, page, pages: pages, reversed: reversed),
        rect.center.dy + 12));
  }

  /// 真读者：真实页面 + 真实底部工具栏（含真实 CustomSlider）。
  Future<void> mount(
    WidgetTester tester, {
    String mode = '1',
    bool firstSingle = false,
    int pages = 8,
    int chapters = 1,
    int initialChapter = 1,
    // 打开时的目标页码（1-based）与 mount 结束时必须等到像素的页。默认值保持
    // 既有 21 项用例的行为完全不变。
    int initialPage = 1,
    int settlePage = 1,
    Size viewportSize = const Size(720, 900),
    PageController? controller,
    ComicType type = ComicType.jm,
  }) async {
    logicDisposed = false;
    mountedReader = true;
    appdata.settings[9] = mode;
    appdata.implicitData[1] = firstSingle ? '1' : '0';
    data = _ScrubReadingData(taskRoot, 'scrub-${fixtureSerial++}', pages, type,
        chapters: chapters);
    await tester.runAsync(() async {
      for (var index = 0; index < pages; index++) {
        await data.fileFor(index).writeAsBytes(pngByHeight[_pngHeight(index)]!);
      }
    });
    page = ComicReadingPage(data, initialPage, initialChapter);
    logic = StateController.find<ComicReadingPageLogic>();
    if (controller != null) {
      logic.pageController.dispose();
      logic.pageController = controller;
    }
    logic.urls = data.urls;
    logic.isLoading = false;
    logic.scrollManager = ScrollManager(logic);

    tester.view.physicalSize = viewportSize;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      disposeLogic();
      // 取消不是"忽略"：本 fixture 发出的每个加载都必须由 owner 监听器收敛。
      // 这里只给已经发出的取消一个有界收敛窗口，不新增 sleep、也不无限排空；
      // 先结算这笔账，避免"有人还挂着"被后面的预算断言先报成另一个症状。
      await drainOwnedLoads(tester);
      expect(_ScrubReadingData.allUnsettledLoads, isEmpty,
          reason: '退出后不得留下无人认领的进行中加载（已由 owner 消费的真实取消：'
              '${_ScrubReadingData.allConsumedCancellations} 次）；'
              '只有缺 owner 的页才会一直挂在这里');
      for (var i = 0; i < 300 && !budgetsDrained(); i++) {
        await tester.pump(const Duration(milliseconds: 16));
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
      }
      expect(budgetsDrained(), isTrue,
          reason: 'reader 退出后原件 lease、调度工作与磁盘预算必须在有界帧内收敛');
      await tester
          .runAsync(() => quota.drain().timeout(const Duration(seconds: 10)));
      expect(budgetsDrained(), isTrue);
      expect(tester.takeException(), isNull);
    });

    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: Scaffold(body: Builder(builder: (context) {
        return StateBuilder<ComicReadingPageLogic>(builder: (logic) {
          return Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (event) => TapController.onTapDown(event, context),
            onPointerMove: TapController.onPointerMove,
            onPointerUp: (event) => TapController.onTapUp(event, context),
            onPointerCancel: TapController.onTapCancel,
            child: Stack(children: [
              if (!logic.isLoading)
                page.buildComicView(logic, context, 'scrub'),
              page.buildBottomToolBar(logic, context, false),
            ]),
          );
        });
      })),
    ));
    await tester.pump();
    logic.tools = true;
    logic.update();
    // 打开工具栏会启动 150ms 的 SlideTransition。这里不能 pumpAndSettle：
    // 页内加载态有自己的 CircularProgressIndicator，无限动画会让 settle 挂死。
    // 用有界 pump 推进动画，再用真实解码循环等像素就绪。
    await settlePixels(tester, settlePage);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  testWidgets('单页：真实拖条连续正反大跳，每次 move 立即落到最新目标', (tester) async {
    await mount(tester, mode: '1', pages: 8);
    // 防"假覆盖"：先断言实际翻页方式就是单页，后续断言才有意义。
    expect(logic.readingMethod, ReadingMethod.leftToRight);
    expect(appdata.settings[9], '1');

    var indexWrites = 0;
    logic.addIndexChangeCallback((_) => indexWrites++);
    final gesture =
        await beginScrub(tester, pages: 8, reversed: false, from: 1);

    // 正反大跳，每次落在不同像素；每次 move 后不等松手就必须到位。
    final targets = [8, 2, 6, 3, 7, 1];
    for (final target in targets) {
      await moveToPage(tester, gesture, target, pages: 8, reversed: false);
      expect(logic.index, target, reason: '拖条每个 move 都必须立刻响应到 $target');
      // 同步断言：jumpToPage 是直接定位，当前这一帧就应该在目标槽位。
      expect(logic.pageController.page, closeTo(target.toDouble(), 1e-6),
          reason: '直接定位：第 $target 槽位不该等 300ms 动画');
      await tester.pump();
      await settlePixels(tester, target);
      expectPagePixels(tester, target);
    }
    expect(indexWrites, targets.length, reason: '每个新目标恰好写一次逻辑页码，同目标不会重复写');

    // 快速连续多个 move（中间不 pump）：每个 move 都单独生效，最终取最新目标。
    final rect = sliderRect(tester);
    await gesture.moveTo(Offset(
        xForPage(tester, 5, pages: 8, reversed: false), rect.center.dy + 12));
    expect(logic.index, 5, reason: '第 1 个 move 已生效');
    await gesture.moveTo(Offset(
        xForPage(tester, 2, pages: 8, reversed: false), rect.center.dy + 12));
    expect(logic.index, 2, reason: '第 2 个 move 已生效');
    await gesture.moveTo(Offset(
        xForPage(tester, 7, pages: 8, reversed: false), rect.center.dy + 12));
    expect(logic.index, 7, reason: '连续 move 取最新目标');
    await tester.pump();
    expect(logic.pageController.page, closeTo(7, 1e-6));
    await gesture.up();

    // 滑杆自身的显示值必须跟上（工具栏 StateBuilder 重建）。
    expect(tester.widget<CustomSlider>(find.byType(CustomSlider)).value, 7);
  });

  testWidgets('单页：同目标重复 move 去重，不重复写 index/预载/历史', (tester) async {
    final controller = _TrackingPageController();
    await mount(tester, mode: '1', pages: 8, controller: controller);
    expect(logic.readingMethod, ReadingMethod.leftToRight);
    var indexWrites = 0;
    logic.addIndexChangeCallback((_) => indexWrites++);
    final gesture =
        await beginScrub(tester, pages: 8, reversed: false, from: 1);

    await moveToPage(tester, gesture, 5, pages: 8, reversed: false);
    await tester.pump();
    expect(logic.index, 5);
    await settlePixels(tester, 5);
    final writesAfterFirst = indexWrites;
    final jumpsAfterFirst = controller.jumps;
    expect(writesAfterFirst, 1);
    expect(jumpsAfterFirst, 2, reason: '进入滑杆时首定位一次，目标第 5 页再定位一次');

    // 同一目标、同一像素 → 去重。
    for (var i = 0; i < 2; i++) {
      await moveToPage(tester, gesture, 5, pages: 8, reversed: false);
      await tester.pump();
      expect(logic.index, 5);
      expect(indexWrites, writesAfterFirst,
          reason: '同目标重复 move 不得再写 index（也就不再重复预载/写历史）');
      expect(controller.jumps, jumpsAfterFirst, reason: '已对齐且停稳时不得重复移动');
    }
    // 同一档位内的像素抖动 → 仍是同一目标，仍应去重。
    final rect = sliderRect(tester);
    final gap = rect.width / 7;
    await gesture.moveTo(Offset(
        xForPage(tester, 5, pages: 8, reversed: false) + gap * 0.3,
        rect.center.dy + 12));
    await tester.pump();
    expect(logic.index, 5);
    expect(indexWrites, writesAfterFirst, reason: '同一档位内的像素抖动不应重复定位');
    expect(controller.jumps, jumpsAfterFirst);

    // 换目标仍然立刻响应。
    await moveToPage(tester, gesture, 6, pages: 8, reversed: false);
    await tester.pump();
    expect(logic.index, 6);
    expect(indexWrites, writesAfterFirst + 1);
    await gesture.up();
  });

  testWidgets('单页：拖到 5 → 手动翻到 7 → 再拖回 5 仍必须定位 5', (tester) async {
    await mount(tester, mode: '1', pages: 8);
    expect(logic.readingMethod, ReadingMethod.leftToRight);
    var indexWrites = 0;
    logic.addIndexChangeCallback((_) => indexWrites++);
    final gesture =
        await beginScrub(tester, pages: 8, reversed: false, from: 1);

    await moveToPage(tester, gesture, 5, pages: 8, reversed: false);
    await tester.pump();
    await settlePixels(tester, 5);
    expect(logic.index, 5);

    // 用户手动翻页：走通用入口，真实产生 onPageChanged。
    logic.mouseScroll = true;
    logic.jumpToPage(7);
    await tester.pump();
    await settlePixels(tester, 7);
    expect(logic.index, 7);
    expect(logic.pageController.page, closeTo(7, 1e-6));
    final writesAfterManual = indexWrites;

    // 再拖回同一个页码 5：外部已离开目标，去重必须失效。
    await moveToPage(tester, gesture, 5, pages: 8, reversed: false);
    await tester.pump();
    expect(logic.index, 5, reason: '手动翻走后再拖回同一页必须重新定位');
    expect(logic.pageController.page, closeTo(5, 1e-6));
    expect(indexWrites, greaterThan(writesAfterManual));
    await gesture.up();
  });

  testWidgets('单页：实际拖到 5.2 后第二指针 scrub 5 必须精确回位并取消旧拖动', (tester) async {
    await mount(tester, mode: '1', pages: 8);
    expect(logic.readingMethod, ReadingMethod.leftToRight);
    var slider = await beginScrub(tester, pages: 8, reversed: false);
    await moveToPage(tester, slider, 5, pages: 8, reversed: false);
    await slider.up();
    await tester.pump();
    await settlePixels(tester, 5);

    final drag = await tester.startGesture(const Offset(500, 350), pointer: 31);
    await drag.moveBy(const Offset(-30, 0));
    await tester.pump();
    await drag.moveBy(const Offset(-140, 0));
    await tester.pump();
    expect(logic.pageController.page, greaterThan(5.1));
    expect(logic.pageController.page, lessThan(5.4));
    expect(logic.index, 5, reason: '真实半页拖动尚未越过 onPageChanged 的中点');
    expect(logic.pageController.position.isScrollingNotifier.value, isTrue);

    // footer 的另一个指针走真实 CustomSlider，不调用生产跳页 helper 造位移。
    slider = await beginScrub(tester, pages: 8, reversed: false, from: 5);
    expect(logic.pageController.page, closeTo(5, 1e-6),
        reason: 'page.round()==5 不代表已在第 5 槽位');
    expect(logic.pageController.position.isScrollingNotifier.value, isFalse,
        reason: 'scrub 必须取消之前仍在活动的 PageView drag');
    await drag.up();
    await slider.up();
    for (var frame = 0; frame < 30; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(logic.pageController.page, closeTo(5, 1e-6),
          reason: '旧 drag/ballistic 不得把最新 scrub 目标带去第 6 页');
      expect(logic.index, 5);
    }
    await expectPageColor(tester, 5);
  });

  testWidgets('换章后同页码必须重新定位', (tester) async {
    await mount(tester, mode: '1', pages: 8, chapters: 2);
    expect(logic.readingMethod, ReadingMethod.leftToRight);
    expect(logic.order, 1);
    var gesture = await beginScrub(tester, pages: 8, reversed: false, from: 1);

    await moveToPage(tester, gesture, 6, pages: 8, reversed: false);
    await tester.pump();
    await settlePixels(tester, 6);
    expect(logic.index, 6);
    expect(logic.order, 1);
    await gesture.up();
    await tester.pump();

    // 真实换章：order+1、回到第 1 页、重建 PageController、隐藏工具栏。
    final controllerBefore = logic.pageController;
    logic.jumpToNextChapter();
    expect(logic.order, 2);
    expect(logic.index, 1);
    expect(logic.isLoading, isTrue);
    expect(logic.urls, isEmpty);
    expect(logic.tools, isFalse);
    expect(logic.pageController, isNot(same(controllerBefore)));
    logic.urls = data.urls;
    logic.isLoading = false;
    logic.update();
    // 换章重建了 PageView；同样用有界 pump，避免页内加载动画让 settle 挂死。
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    logic.tools = true;
    logic.update();
    await settlePixels(tester, 1);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(logic.index, 1);

    // 同一页码 6，但已换章：必须重新定位，不能被上一章的去重状态挡掉。
    gesture = await beginScrub(tester, pages: 8, reversed: false, from: 1);
    await moveToPage(tester, gesture, 6, pages: 8, reversed: false);
    await tester.pump();
    expect(logic.index, 6, reason: '换章后同页码必须重新定位');
    expect(logic.pageController.page, closeTo(6, 1e-6));
    await settlePixels(tester, 6);
    expectPagePixels(tester, 6);
    await gesture.up();
  });

  testWidgets('已附着视图替换和跳转失败后，相同 scrub 目标仍能重新定位', (tester) async {
    final original = _TrackingPageController();
    await mount(tester, mode: '1', pages: 8, controller: original);
    var slider = await beginScrub(tester, pages: 8, reversed: false);
    await moveToPage(tester, slider, 5, pages: 8, reversed: false);
    await slider.up();
    await tester.pump();
    await settlePixels(tester, 5);

    final replacement = _TrackingPageController(initialPage: 5);
    logic.pageController = replacement;
    logic.update();
    await tester.pump();
    expect(original.hasClients, isFalse);
    expect(replacement.hasClients, isTrue);
    addTearDown(original.dispose);
    slider = await beginScrub(tester, pages: 8, reversed: false, from: 5);
    expect(replacement.jumps, 1, reason: '不能把上一控制器的同目标记录沿用到替换后的视图');
    await slider.up();
    await tester.pump();

    logic.data = _ScrubReadingData(taskRoot, data.fixtureId, 8, ComicType.jm);
    slider = await beginScrub(tester, pages: 8, reversed: false, from: 5);
    expect(replacement.jumps, 2, reason: '数据会话替换后也必须允许同页重新定位');
    await slider.up();
    await tester.pump();

    // 控制器保持真实附着，单次注入失败只改变时序，不模拟实际滚动结果。
    replacement.jumpToPage(6);
    await tester.pump();
    await settlePixels(tester, 6);
    final error = StateError('one scrub jump failed');
    replacement.failNextJump = error;
    expect(() => logic.scrubToPage(5), throwsA(same(error)));
    final jumpsAfterFailure = replacement.jumps;
    expect(logic.index, 6);
    expect(replacement.page, closeTo(6, 1e-6));
    slider = await beginScrub(tester, pages: 8, reversed: false, from: 5);
    expect(replacement.jumps, jumpsAfterFailure + 1);
    expect(replacement.page, closeTo(5, 1e-6));
    expect(logic.index, 5);
    await slider.up();
    await tester.pump();
    await settlePixels(tester, 5);
    await expectPageColor(tester, 5);
  });

  for (final mode in ['1', '4']) {
    testWidgets('模式 $mode：scrub 目标夹在 1..N，不进入相邻章节哨兵', (tester) async {
      await mount(tester, mode: mode, pages: 8, chapters: 3, initialChapter: 2);
      expect(
          logic.readingMethod,
          mode == '4'
              ? ReadingMethod.topToBottomContinuously
              : ReadingMethod.leftToRight);
      for (final requested in [-100, 100, 0, 9]) {
        final target = requested < 1 ? 1 : 8;
        logic.scrubToPage(requested);
        await tester.pump();
        expect(logic.index, target);
        expect(logic.order, 2);
        expect(logic.isLoading, isFalse);
        if (mode == '4') {
          await expectContinuousTop(tester, target);
        } else {
          expect(logic.pageController.page, closeTo(target.toDouble(), 1e-6));
        }
      }
    });
  }

  testWidgets('双页：1-based 页码折叠到真实跨页，目标页必须真的在屏上', (tester) async {
    final controller = _TrackingPageController();
    await mount(tester,
        mode: '5', pages: 8, firstSingle: false, controller: controller);
    // 防 ComicType 强制单页造成的假覆盖：这里必须真的是双页。
    expect(logic.readingMethod, ReadingMethod.twoPage);
    expect(logic.readingMethod.isTwoPage, isTrue);
    expect(logic.singlePageForFirstScreen, isFalse);

    final gesture =
        await beginScrub(tester, pages: 8, reversed: false, from: 1);
    for (final target in [4, 3, 8, 1]) {
      final jumpsBefore = controller.jumps;
      await moveToPage(tester, gesture, target, pages: 8, reversed: false);
      expect(logic.index, target);
      if (target == 3) {
        expect(controller.jumps, jumpsBefore,
            reason: '4→3 属于同一真实跨页，只更新 index，不能重复移动');
      }
      await tester.pump();
      await settlePixels(tester, target);
      expect(logic.index, target);
      final visible = mountedPages(tester);
      expect(visible, contains(target),
          reason: '双页下拖到第 $target 页，它必须在屏上；实际 $visible');
      expect(visible.length, 2, reason: '非首屏单页模式每个跨页固定两张图；实际 $visible');
      expect(visible[1], visible[0] + 1, reason: '跨页必须是相邻两页；实际 $visible');
      expectPagePixels(tester, target);
    }
    await gesture.up();
  });

  testWidgets('双页首屏单页：第 1 页单独占一屏，其后的跨页正确', (tester) async {
    await mount(tester, mode: '5', pages: 8, firstSingle: true);
    expect(logic.readingMethod, ReadingMethod.twoPage);
    expect(logic.singlePageForFirstScreen, isTrue);

    final gesture =
        await beginScrub(tester, pages: 8, reversed: false, from: 1);
    await moveToPage(tester, gesture, 1, pages: 8, reversed: false);
    await tester.pump();
    await settlePixels(tester, 1);
    expect(logic.index, 1);
    var visible = mountedPages(tester);
    expect(visible, [1], reason: '首屏单页：第 1 页必须单独一屏；实际 $visible');

    for (final target in [2, 5, 8]) {
      await moveToPage(tester, gesture, target, pages: 8, reversed: false);
      await tester.pump();
      await settlePixels(tester, target);
      expect(logic.index, target);
      visible = mountedPages(tester);
      expect(visible, contains(target), reason: '实际 $visible');
      // 末页在首屏单页模式下会单独成屏，所以只要求"至多两张、且相邻"。
      expect(visible.length, lessThanOrEqualTo(2), reason: '实际 $visible');
      if (visible.length == 2) {
        expect(visible[1], visible[0] + 1, reason: '实际 $visible');
      }
    }
    await gesture.up();
  });

  testWidgets('双页反向：滑杆镜像像素仍定位到同一页码', (tester) async {
    await mount(tester, mode: '6', pages: 8, firstSingle: false);
    expect(logic.readingMethod, ReadingMethod.twoPageReversed);
    expect(appdata.settings[9], '6');

    final gesture = await beginScrub(tester, pages: 8, reversed: true, from: 1);
    for (final target in [8, 2, 5]) {
      await moveToPage(tester, gesture, target, pages: 8, reversed: true);
      await tester.pump();
      await settlePixels(tester, target);
      expect(logic.index, target);
      final visible = mountedPages(tester);
      expect(visible, contains(target), reason: '反向拖条实际 $visible');
    }
    await gesture.up();
  });

  testWidgets('单页反向：从右向左模式下滑杆镜像像素', (tester) async {
    await mount(tester, mode: '2', pages: 8);
    expect(logic.readingMethod, ReadingMethod.rightToLeft);
    final gesture = await beginScrub(tester, pages: 8, reversed: true, from: 1);
    for (final target in [7, 2, 4]) {
      await moveToPage(tester, gesture, target, pages: 8, reversed: true);
      await tester.pump();
      await settlePixels(tester, target);
      expect(logic.index, target);
      expect(logic.pageController.page, closeTo(target.toDouble(), 1e-6));
      expectPagePixels(tester, target);
    }
    await gesture.up();
  });

  testWidgets('纵向单页：拖条直接定位仍按 1-based 页号', (tester) async {
    await mount(tester, mode: '3', pages: 8);
    expect(logic.readingMethod, ReadingMethod.topToBottom);
    final gesture =
        await beginScrub(tester, pages: 8, reversed: false, from: 1);
    await moveToPage(tester, gesture, 6, pages: 8, reversed: false);
    await tester.pump();
    expect(logic.index, 6);
    expect(logic.pageController.page, closeTo(6, 1e-6));
    await settlePixels(tester, 6);
    expectPagePixels(tester, 6);
    await gesture.up();
  });

  testWidgets('连续模式：拖条直接跳到列表项，且同目标去重', (tester) async {
    await mount(tester, mode: '4', pages: 8);
    expect(logic.readingMethod, ReadingMethod.topToBottomContinuously);
    expect(logic.pageController.hasClients, isFalse,
        reason: '连续模式没有 PageView，拖条必须走 itemScrollController');
    expect(logic.itemScrollController.isAttached, isTrue);

    var indexWrites = 0;
    logic.addIndexChangeCallback((_) => indexWrites++);
    final gesture =
        await beginScrub(tester, pages: 8, reversed: false, from: 1);

    await moveToPage(tester, gesture, 5, pages: 8, reversed: false);
    await tester.pump();
    expect(logic.index, 5);
    await expectContinuousTop(tester, 5);
    final writes = indexWrites;
    await settlePixels(tester, 5);
    expectPagePixels(tester, 5);

    // 同目标重复 move → 去重。
    await moveToPage(tester, gesture, 5, pages: 8, reversed: false);
    await tester.pump();
    expect(logic.index, 5);
    expect(indexWrites, writes);

    await moveToPage(tester, gesture, 2, pages: 8, reversed: false);
    await tester.pump();
    expect(logic.index, 2);
    expect(indexWrites, greaterThan(writes));
    await gesture.up();
  });

  testWidgets('连续模式：scrub 5 后在同页真实手滚 200px，再 scrub 5 必须回到页首', (tester) async {
    await mount(tester, mode: '4', pages: 8);
    expect(logic.readingMethod, ReadingMethod.topToBottomContinuously);
    var slider = await beginScrub(tester, pages: 8, reversed: false);
    await moveToPage(tester, slider, 5, pages: 8, reversed: false);
    await slider.up();
    await expectContinuousTop(tester, 5);
    await settlePixels(tester, 5);

    await tester.timedDragFrom(const Offset(360, 400), const Offset(0, -200),
        const Duration(milliseconds: 700));
    await tester.pump(const Duration(seconds: 1));
    expect(logic.index, 5, reason: '同一张长图内的手滚不会更改逻辑页码');
    final before = logic.itemScrollListener.itemPositions.value
        .singleWhere((item) => item.index == 4);
    expect(before.itemLeadingEdge, lessThan(-.1), reason: '必须先证明真实页首已经离开视口顶部');
    var writes = 0;
    logic.addIndexChangeCallback((_) => writes++);
    slider = await beginScrub(tester, pages: 8, reversed: false, from: 5);
    await expectContinuousTop(tester, 5);
    expect(logic.index, 5);
    expect(writes, 0, reason: '重新移动到页首，不应无意义重写相同逻辑页码');
    await slider.up();
    await expectPageColor(tester, 5);
  });

  for (final target in [1, 8]) {
    testWidgets('中间章${target == 1 ? '首' : '尾'}：同目标 footer 拖动不改变章节',
        (tester) async {
      await mount(tester,
          mode: '4',
          pages: 8,
          chapters: 3,
          initialChapter: 2,
          viewportSize: const Size(720, 1224));
      expect(logic.readingMethod, ReadingMethod.topToBottomContinuously);
      var slider = await beginScrub(tester, pages: 8, reversed: false);
      await moveToPage(tester, slider, target, pages: 8, reversed: false);
      await slider.up();
      await expectContinuousTop(tester, target);
      await settlePixels(tester, target);
      expect(logic.order, 2);
      expect(logic.index, target);
      if (target == 8) {
        expect(logic.scrollController.offset,
            closeTo(logic.scrollController.position.maxScrollExtent, 1e-6),
            reason: '最后一页恰好填满视口，必须同时页首对齐且位于真实章尾');
      } else {
        expect(logic.scrollController.offset,
            closeTo(logic.scrollController.position.minScrollExtent, 1e-6));
      }
      // 与生产滚动通知显示相邻章按钮的状态一致，不直接注入 fAB/release 进度。
      logic.showFloatingButton(0);
      logic.showFloatingButton(target == 8 ? 1 : -1);
      await tester.pump();
      expect(logic.showFloatingButtonValue, target == 8 ? 1 : -1);
      expect(logic.photoViewController.scale, 1);

      slider =
          await beginScrub(tester, pages: 8, reversed: false, from: target);
      expect(TapController.fingers, 1,
          reason: 'footer down 必须经过完整 reader 父 Listener');
      expect(logic.canPullContinuousChapter, isFalse,
          reason: '同目标被去重前也必须失效刚建立的章节手势');
      await slider.moveBy(Offset(0, target == 8 ? -240 : 240));
      await tester.pump();
      expect(logic.fABValue, 0, reason: 'toolbar 拖动不能积累章节 release 进度');
      expect(logic.order, 2);
      await slider.up();
      await tester.pump(const Duration(milliseconds: 300));
      expect(logic.order, 2, reason: '中间章首/尾 slider 拖动后松手均不能换章');
      expect(logic.index, target);
    });
  }

  testWidgets('通用跳页/章节入口不回归：预跳+动画、微任务、章节重置都保留', (tester) async {
    await mount(tester, mode: '1', pages: 8, chapters: 2);
    expect(logic.readingMethod, ReadingMethod.leftToRight);

    // 通用 jumpToPage 调 PageController 扩展，触摸时同步预跳 target-1，
    // 随后执行 300ms 动画；只有 logic.jumpByDeviceType 才推迟到微任务。
    logic.mouseScroll = false;
    logic.jumpToPage(6);
    expect(logic.index, 6, reason: '通用入口仍立即写逻辑页码');
    expect(logic.pageController.page, closeTo(5, 1e-6),
        reason: '通用入口必须同步预跳到 target-1');
    await tester.pump();
    expect(logic.pageController.page, closeTo(5, 1e-6));
    await tester.pump(const Duration(milliseconds: 100));
    final midway = logic.pageController.page!;
    expect(midway, greaterThan(5.0));
    expect(midway, lessThan(6.0), reason: '动画途中，不是直接定位');
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(logic.pageController.page, closeTo(6, 1e-6));

    // 鼠标设备的通用 jumpToPage 仍同步直接跳。
    logic.mouseScroll = true;
    logic.jumpToPage(3);
    expect(logic.pageController.page, closeTo(3, 1e-6),
        reason: 'PageController 扩展的鼠标路径必须同步移动');
    await tester.pump();
    expect(logic.pageController.page, closeTo(3, 1e-6));

    // jumpByDeviceType 的微任务时机保留（章节边界依赖它）。
    logic.jumpByDeviceType(4);
    expect(logic.pageController.page, closeTo(3, 1e-6),
        reason: 'jumpByDeviceType 仍走 Future.microtask，不立即移动');
    await tester.pump();
    expect(logic.pageController.page, closeTo(4, 1e-6));

    // 章节入口保留。
    final controllerBefore = logic.pageController;
    logic.jumpToNextChapter();
    expect(logic.order, 2);
    expect(logic.index, 1);
    expect(logic.isLoading, isTrue);
    expect(logic.urls, isEmpty);
    expect(logic.tools, isFalse);
    expect(logic.pageController, isNot(same(controllerBefore)));

    // 上一章入口保留。
    logic.urls = data.urls;
    logic.isLoading = false;
    logic.update();
    await settlePixels(tester, 1);
    for (var frame = 0; frame < 20; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    logic.jumpToLastChapter();
    expect(logic.order, 1);
    expect(logic.index, 1);
    expect(logic.isLoading, isTrue);
  });

  testWidgets('warm 目标离开再拖回逐帧无空档；cold gate 必须 pending 后显示正确像素', (tester) async {
    await mount(tester, mode: '1', pages: 8);
    expect(logic.readingMethod, ReadingMethod.leftToRight);
    final imageCache = PaintingBinding.instance.imageCache;
    final gesture =
        await beginScrub(tester, pages: 8, reversed: false, from: 1);

    // 先通过真实拖条冷读第 5 页，建立普通 SDK keepAlive，不主动 precache。
    await moveToPage(tester, gesture, 5, pages: 8, reversed: false);
    await tester.pump();
    await settlePixels(tester, 5);
    await expectPageColor(tester, 5);
    final warm = data.workByPage[(logic.order, 4)]!;
    final counts = warm.counts;
    expect(counts, (1, 1, 1), reason: '原文件必须恰好真实解析、读取和解码一次');
    final displayKey =
        tester.widget<reader.ReaderOriginalPageImage>(pageSlot(5)).resourceKey;

    // 真正离开目标，必须卸载第 5 页；不能拿尚挂载的当前页冒充 warm 返回。
    await moveToPage(tester, gesture, 2, pages: 8, reversed: false);
    await tester.pump();
    await settlePixels(tester, 2);
    await expectPageColor(tester, 2);
    expect(pageSlot(5), findsNothing);
    expect(imageCache.statusForKey(warm.provider).keepAlive, isTrue,
        reason: '只复用生产默认预算内留下的真实 SDK 暖条目');
    expect(warm.counts, counts);

    await moveToPage(tester, gesture, 5, pages: 8, reversed: false);
    expect(logic.index, 5);
    expect(logic.pageController.page, closeTo(5, 1e-6));
    for (var frame = 0; frame < 8; frame++) {
      await tester
          .pump(frame == 0 ? Duration.zero : const Duration(milliseconds: 16));
      expect(
          tester
              .widget<reader.ReaderOriginalPageImage>(pageSlot(5))
              .resourceKey,
          displayKey);
      expectWarmFrame(tester, 5, warm, counts);
      await expectPageColor(tester, 5);
    }

    // 全新第 8 页的 decode 门建立在真实文件缓冲之后，明确证明 pending → 像素。
    final gate = Completer<void>();
    data.decodeGates[7] = gate;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    await moveToPage(tester, gesture, 8, pages: 8, reversed: false);
    await tester.pump();
    final cold = data.workByPage[(logic.order, 7)]!;
    for (var frame = 0; frame < 150 && cold.fileBuffers == 0; frame++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(cold.counts, (1, 1, 0), reason: 'cold 门前已读原件，门未放行就不能调用真实 decode');
    final coldSlot = tester.widget<reader.ReaderOriginalPageImage>(pageSlot(8));
    expect(cold.provider.imageKey, 'original-sdk:${coldSlot.resourceKey}');
    for (var frame = 0; frame < 3; frame++) {
      expect(imageCache.statusForKey(cold.provider).pending, isTrue,
          reason: 'cold 目标自己的 SDK key 应处于真实 pending');
      expect(pagePixels(8), findsNothing);
      expect(
          find.descendant(
              of: pageSlot(8),
              matching: find.byType(CircularProgressIndicator)),
          findsWidgets);
      await tester.pump(const Duration(milliseconds: 16));
    }
    gate.complete();
    await settlePixels(tester, 8);
    expect(imageCache.statusForKey(cold.provider).pending, isFalse);
    expect(cold.counts, (1, 1, 1));
    await expectPageColor(tester, 8);
    expect(warm.counts, counts, reason: 'cold 新页工作不能错误归入 warm 目标');
    await gesture.up();
  });

  testWidgets('Pixiv 读独立 prefs 值、不写全局 settings[9]', (tester) async {
    // Pixiv 阅读模式走独立 prefs `pixiv_reader_page_mode`（默认 '1' 单页），
    // 与公共 settings[9] 完全隔离：settings[9] 写 '5'（双页）也不影响 Pixiv，
    // readingMethod 仍来自独立值 '1'（leftToRight），settings[9] 保持用户值 '5'。
    // 双页断言必须先读 logic.readingMethod。
    appdata.pixivReaderPageMode = '1';
    await mount(tester, mode: '5', pages: 8, type: ComicType.pixiv);
    expect(appdata.settings[9], '5', reason: 'Pixiv 不写公共 settings[9]');
    expect(logic.readingMethod, ReadingMethod.leftToRight,
        reason: 'Pixiv readingMethod 取独立 prefs=1，而非 settings[9]=5');

    final gesture =
        await beginScrub(tester, pages: 8, reversed: false, from: 1);
    await moveToPage(tester, gesture, 4, pages: 8, reversed: false);
    await tester.pump();
    await settlePixels(tester, 4);
    expect(logic.index, 4);
    expect(mountedPages(tester), [4], reason: '实际是单页，一屏一页');
    expectPagePixels(tester, 4);
    await gesture.up();
  });

  testWidgets('拖条期间 touch/mouse 走同一条直接定位路径', (tester) async {
    await mount(tester, mode: '1', pages: 8);
    expect(logic.readingMethod, ReadingMethod.leftToRight);
    for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
      final rect = sliderRect(tester);
      final gesture = await tester.startGesture(
          Offset(
              xForPage(tester, 1, pages: 8, reversed: false), rect.center.dy),
          kind: kind);
      await tester.pump();
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump();
      for (final target in [6, 2]) {
        await gesture.moveTo(Offset(
            xForPage(tester, target, pages: 8, reversed: false),
            rect.center.dy + 12));
        await tester.pump();
        expect(logic.index, target, reason: '$kind 拖条必须同样直接响应');
        expect(logic.pageController.page, closeTo(target.toDouble(), 1e-6),
            reason: '$kind 拖条不得走动画');
      }
      await gesture.up();
      await tester.pump();
    }
  });

  // ---- 95 计划（P0-1 / P0-2 / P0-3）-------------------------------------
  //
  // 三个用例都要求 `settings[28] = '2'` 真的开出预载窗口。注意本文件只用
  // `runAsync` 推进真实 IO：不调 runAsync 的 `pump` 里，预载的加载不可能
  // 收敛，因此"已提交但未收敛"既等于"登记仍在表里"，也让后续断言可复跑。

  testWidgets('连续模式：带历史进度打开时首挂直接落在目标项，不构建第 1 页', (tester) async {
    // P0-1（G1）。本用例刻意不走 comic_reading_page 里"首挂后用 microtask
    // 追 initialPage"的兜底，整个树由 buildComicView 直接搭出，所以"首帧
    // 不构建第 1 页"只可能来自 initialScrollIndex 本身。
    appdata.settings[28] = '2';
    await mount(tester,
        mode: '4',
        pages: 60,
        chapters: 2,
        initialPage: 50,
        settlePage: 50);
    expect(logic.readingMethod, ReadingMethod.topToBottomContinuously);
    expect(logic.readerInitialPage, 50, reason: '字段存 1-based 目标页码，不做 -1');
    expect(logic.index, 50);

    final created = data.createdPages;
    expect(created, contains(50), reason: '目标页必须由首挂构建，且已真的出像素');
    expect(created, isNot(contains(1)),
        reason: '连续模式首挂不得先构建第 1 页（这正是"从第 1 页开始请求"的来源）；'
            '实际创建过的页：$created');
    expect(created.where((page) => page <= 30), isEmpty,
        reason: '首挂只应铺开目标项附近的视口邻项，不能从列表头一路铺过来；'
            '实际创建过的页：$created');

    // 换章会重建列表：首挂目标必须同步归 1，否则新章节会打开到旧页码。
    logic.jumpToNextChapter();
    expect(logic.readerInitialPage, 1,
        reason: '换章/刷新/切模式都必须把首挂目标同步归 1');
  });

  testWidgets('拖条连续 move：静止后只提交一个 count 窗口，不沿经过的页累积', (tester) async {
    // P0-2（G2）。拖条的连续 onChanged 每个 move 都写一次 index；若每次都
    // 追加后向窗口，经过的 2..9 页会全部进入 8 连接 FIFO。防抖后只保留
    // 最后一份窗口，且到期时**直接提交**——静止后没有下一帧，post-frame
    // 永远不会执行（旧实现的红就在这里）。
    appdata.settings[28] = '2';
    await mount(tester, mode: '1', pages: 12);
    expect(logic.readingMethod, ReadingMethod.leftToRight);

    for (var page = 1; page <= 10; page++) {
      logic.scrubToPage(page);
      expect(logic.index, page, reason: '每个 move 仍必须立即定位到第 $page 页');
    }

    // 关键前提：先跑一帧把可见页 10 建出来，再以一次真实的 move 结束拖动。
    // 此后用例再也不跑帧——静止的阅读器不会自己产生下一帧，所以"提交"只能
    // 由防抖计时器自己完成；只靠 post-frame 的实现在这里必然一个窗口都提交
    // 不了（这正是本次修复要消除的"静止时不提交"）。
    await tester.pump();
    expect(logic.index, 10);
    final beforeLastMove = data.createdPages.length;
    logic.scrubToPage(11);
    expect(logic.index, 11);
    final lastMoveBaseline = data.createdPages.length;
    expect(lastMoveBaseline, beforeLastMove,
        reason: '最后一次 move 不得在调用内同步创建 provider（否则不构成静止提交）');

    // 用一条真实计时器把假时钟推进（`pump` 只在 Zone 里还存在计时器时才真的
    // 花费时间），期间**没有任何帧**。该计时器只属于本用例的时钟推进手段。
    final clockTick = Timer(const Duration(milliseconds: 400), () {});
    try {
      await tester.pump(const Duration(milliseconds: 160));
    } finally {
      clockTick.cancel();
    }
    expect(logic.index, 11);
    final created = data.createdPages.sublist(lastMoveBaseline);
    final preload = List<int>.of(
        created.where((page) => page != logic.index))
      ..sort();
    // 预载窗口只包含 11（第 12 页不存在：本 fixture 只有 12 页），因此这里
    // 断言的"恰好 2"是计划里的窗口大小；窗口被页长截断时按实际可达页断言。
    final expectedPreload = [
      for (var page = logic.index + 1; page <= logic.index + 2; page++)
        if (page <= 12) page
    ];
    expect(preload, isNotEmpty, reason: 'A 静止后窗口必须提交（不能是 0）。实际：$created');
    expect(preload, expectedPreload,
        reason: 'A count=2：静止后只允许提交当前页之后的窗口，且不能沿路径累积。'
            '本次新增创建：$created，逻辑页码 ${logic.index}');

    // 再跑一帧：窗口不得被重复创建或继续累积。
    await tester.pump(const Duration(milliseconds: 200));
    final after = data.createdPages.sublist(lastMoveBaseline);
    final preloadAfter = List<int>.of(
        after.where((page) => page != logic.index))
      ..sort();
    expect(preloadAfter, expectedPreload,
        reason: 'B 再跑一帧也不得重复创建或累积窗口。实际：$after');
  });

  testWidgets('预载窗口离开再回来必须重新登记：旧窗口登记已被清理', (tester) async {
    // P0-3（G3）。登记表 `_originalPreloads` 是私有实现细节，不能直接读；
    // 这里用它唯一可观察的行为等价物：旧 key 若仍在表里，回到同一窗口会被
    // containsKey 跳过、不再创建 provider；只有旧 key 真被移除，同一窗口
    // 才会重新创建（detach 只摘监听，不取消传输）。
    appdata.settings[28] = '2';
    await mount(tester, mode: '1', pages: 60);
    expect(logic.readingMethod, ReadingMethod.leftToRight);
    int creations(int page) =>
        data.createdPages.where((created) => created == page).length;

    logic.scrubToPage(10);
    await tester.pump(const Duration(milliseconds: 200));
    expect(logic.index, 10);
    // 先证明旧登记确实建立且此刻仍挂着，否则后面是空表假绿。
    expect(creations(11), 1, reason: '第 10 页之后的后向窗口（11、12）必须提交');
    expect(creations(12), 1);
    final page11 = data.workByPage[(logic.order, 10)];
    expect(page11, isNotNull, reason: '第 11 页的预载 provider 必须已创建');
    expect(page11!.loads, greaterThan(0), reason: '预载必须真的发起加载');
    expect(page11.loads, greaterThan(page11.settled),
        reason: '加载仍在进行中，所以登记不可能已经自行摘除（否则后面是空表假绿）');

    logic.scrubToPage(50);
    await tester.pump(const Duration(milliseconds: 200));
    expect(logic.index, 50);
    expect(creations(51), 1, reason: '新窗口（51、52）必须提交');
    expect(creations(52), 1);

    logic.scrubToPage(10);
    await tester.pump(const Duration(milliseconds: 200));
    expect(logic.index, 10);
    expect(creations(11), 2,
        reason: '回到同一窗口必须重新登记；仍为 1 说明旧 key 还留在登记表里没被清理');
    expect(creations(12), 2);
  });

  // ---- 96 计划：取消静默化（V0，硬门槛）--------------------------------
  //
  // 契约：**取消不是失败**。被取消 / 被按距离淘汰的页必须回落到与加载中
  // 同款的占位，绝不出现「图片暂时无法打开，请重试」+ 重试按钮；真实失败
  // 仍然要显示重试（否则等于把错误吞掉）。
  //
  // 这里用真实的 `ReaderOriginalPageImage`，只把 `loadProvider` 换成一个
  // "永远不出图"的 provider，让页面稳定停在加载中，再对它执行取消。

testWidgets('V0 取消后失败到达：显示占位、不显示重试', (tester) async {
    final routeAbort = StreamImageAbortSignal();
    final releaseFail = Completer<void>();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: reader.ReaderOriginalPageImage(
        resourceKey: 'v0-resource',
        abortSignal: routeAbort,
        loadProvider: (abort) => _CancelThenFailProvider(releaseFail),
      )),
    ));
    // provider 在 `_start` 里同步安装，但首帧 `_configuration` 仍为 null，
    // 要等 `didChangeDependencies` 才会真正 resolve；多跑两帧 + 一个事件轮，
    // 保证已进入"加载中"而不是停在未开始状态。
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.pump();
    expect(find.text('重试'.tl), findsNothing, reason: '取消前不得处于失败态');

    // **先取消**：模拟本页被按距离淘汰。此时失败回调尚未到达。
    final state = tester.state(find.byType(reader.ReaderOriginalPageImage));
    expect(state, isA<reader.ReaderPageAbortHandle>(),
        reason: '页控件 State 必须实现 ReaderPageAbortHandle（淘汰链依赖它）');
    (state as reader.ReaderPageAbortHandle).cancelPage();
    await tester.pump();

    // 再让失败回调到达——这正是旧实现把它渲染成「加载失败 + 重试」的时刻。
    releaseFail.complete();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }

    expect(find.text('重试'.tl), findsNothing,
        reason: '取消不是失败：不得出现重试按钮');
    expect(find.text('图片暂时无法打开，请重试'.tl), findsNothing,
        reason: '取消不是失败：不得出现失败文案');
    expect(find.byType(CircularProgressIndicator), findsWidgets,
        reason: '取消后必须回落到与加载中同款的占位（不是永久空白）');
    expect(routeAbort.isAborted, isFalse,
        reason: '单页取消只动本页专职信号，不能波及共享路由信号');
    expect(tester.takeException(), isNull);
  });

  testWidgets('V0b 真实失败仍显示重试（取消静默化没有吞掉错误）', (tester) async {
    final routeAbort = StreamImageAbortSignal();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: reader.ReaderOriginalPageImage(
        resourceKey: 'v0b-resource',
        abortSignal: routeAbort,
        // 终态错误（不会被自动重试）→ 必须进入失败态。
        loadProvider: (abort) => _AlwaysFailingProvider(),
      )),
    ));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
    expect(find.text('重试'.tl), findsWidgets,
        reason: '真实失败不能被"取消静默化"洗成占位');
  });
}

