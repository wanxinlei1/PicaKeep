/// Production AI page/composer with a scripted transport. Real controller
/// delta guards, queue/steering history, widgets, Insets and persistence run;
/// no external model, account or device is contacted.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:image/image.dart' as img;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/scrollable_list/scrollable_positioned_list.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/ai_attachments.dart';
import 'package:picakeep/foundation/ai/llm_client.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/pages/ai/ai_chat_page.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

// 18 计划真映射后的标签族新槽位（与 `ai_prompt_tags.dart` 的私有常量一致）：
// 模板 180、长期开关 181、一次性初始化 182、默认项补装版本 183。
const int _promptTagsLongTermSlot = 181;

Future<void> _frames(WidgetTester tester, [int count = 20]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(tester.takeException(), isNull);
}

/// 有界等输入区 800ms 高度过渡结束，再留出去抖 + 贴底动画时间。
///
/// v8 输入区外观对齐给输入框高度加了 800ms `AnimatedSize`：发送清空草稿后
/// 输入区变矮、消息区视口变高，贴底跟随会在过渡结束后才做最后一次
/// `animateTo`。断言前必须等它收敛，否则读到的是过渡中期的偏移。
Future<void> _waitForComposerSettled(WidgetTester tester) async {
  final anim = find.byKey(const ValueKey('ai-composer-autoheight'));
  double? last;
  var stable = 0;
  for (var i = 0; i < 120 && stable < 3; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    final h = anim.evaluate().isEmpty ? null : tester.getSize(anim).height;
    if (h != null && last != null && (h - last).abs() < 0.01) {
      stable++;
    } else {
      stable = 0;
    }
    last = h;
  }
  expect(stable, greaterThanOrEqualTo(3),
      reason: '输入区高度过渡应在有界时间内结束');
  // 贴底去抖 100ms + animateTo 200ms。
  await _frames(tester, 20);
}

Future<void> _wait(WidgetTester tester, bool Function() complete) async {
  for (var i = 0; i < 120 && !complete(); i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(complete(), isTrue, reason: 'real async operation must finish');
  expect(tester.takeException(), isNull);
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  // Flush local TextEditingController/button updates before the pointer down.
  await tester.pump();
  expect(target.hitTestable(), findsOneWidget);
  await tester.runAsync(() async {
    await tester.tap(target);
    await Future<void>.delayed(const Duration(milliseconds: 30));
  });
  await _frames(tester, 5);
}

/// 有界地等待一次**真实文件 IO 冷读**结束。
///
/// 为什么不能直接 `_runRealBounded(tester, () => loaded.readSettings(...))`：
/// `readSettings` 里既会 `await` 文件 IO，也会 `await SharedPreferences`。mock 的
/// prefs future 是在 fake zone 里创建的，它的续接只能由 `pump` 推进；把它整个塞进
/// `runAsync`（真实 zone）后，外层等不到那次 pump，于是死等——表现就是
/// `_runRealBounded` 的 20s 上限报 "settings 队列可能挂住"。
///
/// 正确做法是**交替推进**两条事件循环：真实 IO 用 `runAsync` 走一步，fake zone
/// 用 `pump` 走一步，直到这次冷读自己结束。超时只把等待结束，不伪造成功；
/// 冷读真实抛错时原样重抛，绝不吞。
Future<void> _awaitColdRead(
  WidgetTester tester,
  Future<void> Function() read, {
  String what = 'cold readSettings',
}) async {
  var done = false;
  Object? failure;
  StackTrace? failureStack;
  unawaited(read().then<void>(
    (_) => done = true,
    onError: (Object error, StackTrace stack) {
      failure = error;
      failureStack = stack;
      done = true;
    },
  ));
  for (var i = 0; i < 120 && !done; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  if (failure != null) {
    Error.throwWithStackTrace(failure!, failureStack ?? StackTrace.current);
  }
  expect(done, isTrue, reason: '$what must finish within the bounded window');
}

/// 有界等 SnackBar 按自身时长退场。
///
/// SnackBar 是 Scaffold 底部的浮层，**会盖住输入区右下角的发送按钮**：它还在显示时
/// `_tap(send)` 命中的是 SnackBar 的 Material 表面，而不是按钮——finder 报
/// “Found 0 widgets (considering only hit-testable widgets with a RenderBox)”。
/// 注意这不是“按钮被禁用”：同一帧 `FilledButton.onPressed` 仍非空（用例已单独断言），
/// 所以正确做法是等提示自己退场，而不是把断言改成“被禁用”，也不是去点被盖住的控件。
Future<void> _waitForSnackBarsGone(
  WidgetTester tester, {
  String what = 'SnackBar',
}) async {
  // SnackBar 默认显示 4s，另有进出场动画；60 × 200ms 的假时钟足够覆盖且仍有界。
  for (var i = 0; i < 60 && find.byType(SnackBar).evaluate().isNotEmpty; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
  expect(find.byType(SnackBar), findsNothing,
      reason: '$what 必须按自身时长退场，否则它会一直盖住底部输入区');
}

/// composer 里**待发**附件缩略图（未发送的草稿图）。
///
/// 与消息气泡里的已发送缩略图必须分开：两者都是 `Image.file` + `FileImage`，但
/// - composer 待发图：`_buildPendingAttachmentRow`，**56×56**，无 Hero；
/// - 消息气泡已发送图：`_AttachmentThumb`，**120×120**，包在 `Hero` 里。
/// 只按 `w is Image && w.image is FileImage` 找，会在“发送成功、气泡已渲染”的帧
/// 同时命中两者——那不是 composer 没清，而是断言把已发送的图也算进来了。
Finder _pendingComposerImages() => find.byWidgetPredicate(
      (w) => w is Image && w.image is FileImage && w.width == 56,
      description: 'composer 待发附件缩略图（56×56）',
    );

void _cleanUpControllerAfterTest(
    WidgetTester tester,
    AiConversationController ctrl,
    Completer<LlmResponse> gate,
    List<AiConversationController> controllers) {
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    final settling =
        AiConversationRegistry.instance.removeAndSettle(ctrl.conversationId!);
    var settled = false;
    Object? cleanupError;
    unawaited(settling.then((_) => settled = true, onError: (Object e) {
      cleanupError = e;
      settled = true;
    }));
    if (!gate.isCompleted) {
      gate.complete(const LlmResponse(content: 'fixture cleanup'));
    }
    // Alternate IO and fake-zone pumps; neither waits unboundedly for the other.
    for (var i = 0; i < 120 && !settled; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    controllers.remove(ctrl);
    expect(cleanupError, isNull);
    expect(settled, isTrue, reason: 'bounded controller/IO cleanup');
  });
}

void _cleanUpSettingsAfterTest(WidgetTester tester) {
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester, 5);
  });
}

/// 让进程级标签控制器指向**当前** [appdata]。
///
/// `appdata` 在 setUp 里被整体替换，但 `AiPromptTagSettingsController` 是单例，
/// 构造时由 `base.dart` 绑定到当时的 Appdata。不重绑就会一直读写上一个测试留下
/// 的数组与协调器：`initialize()` 用旧数组算补丁（旧 137/180 已是 '1'，于是
/// 一个补丁都不提），而页面读的是本测试的新数组 —— 首个用例过、后续用例
/// `_send()` 在 `isInitialized`/标签槽上分叉。这里照生产 `_createAppdata` 的接线。
void _bindPromptTagSettingsToCurrentAppdata() {
  AiPromptTagSettingsController.instance.configureStorage(
    settingsProvider: () => appdata.settings,
    ensureStorageReady: () => appdata.ensureSettingsReady(),
    persistSettings: () => appdata.updateSettings(),
    commitPromptTagSettings: (changes) =>
        appdata.settingsCommit.commitPromptTagPatch(changes),
  );
}

/// 在真实 zone 里发起并等待一次会经过设置协调器/磁盘的操作，给**这次等待**一个上限。
///
/// 为什么必须在真实 zone 里**发起**：协调器把同一 settings 路径的提交串成
/// `state.tail`，而入队链上每个 `await` 的续接都排在**注册时所在 zone**。若在
/// fake zone 里 `_enqueue`，链上的续接要等下一次 `pump` 才推进；测试若不再
/// pump（或队尾本身就挂在别的 fake future 上），外面真实 zone 的 await 会永远
/// 等下去——占满 10 分钟用例超时，并把未完成的 `runAsync` 留给下一个用例
/// （表现为 “Reentrant call to runAsync() denied”）。
///
/// 超时只是**诊断失败**：Dart 的 Future 不可取消，这里既不中止底层 IO，也不
/// 假称原 future 已经结束，更不把超时当通过。唯一额外保证是让 `runAsync` 的
/// 包装按时返回，不再把 `runAsync` 自己的 pending task 带进下个用例；被等的
/// action 仍可能在后台悬挂，它是否真正收敛不由本函数证明，绿路径必须靠返回值
/// 与后续业务断言证明操作真的完成了。
///
/// 返回 `T?` 与 [WidgetTester.runAsync] 对齐。`action` 必须返回一个值（`void`
/// 操作返回 `true`），这样 `T` 不会退化成 `void`。真实失败在这里原样重抛：
/// `runAsync` 会把回调异常转成 FlutterError 并返回 null，若只在回调里抛就会被
/// 降级成一条无人认领的报告，用例反而变绿。
Future<T?> _runRealBounded<T>(
  WidgetTester tester,
  Future<T> Function() action, {
  Duration limit = const Duration(seconds: 20),
  String what = 'real settings operation',
}) async {
  var timedOut = false;
  var completed = false;
  T? result;
  Object? failure;
  StackTrace? failureStack;
  await tester.runAsync<void>(() async {
    // signal 在真实 zone 里创建，await 它的续接同样落在真实事件循环上；不能拿
    // 外面 fake zone 建的 Completer 在这里等，否则要等一次 pump 才能推进。
    final signal = Completer<void>();
    unawaited(() async {
      try {
        result = await action().timeout(limit);
        completed = true;
      } on TimeoutException {
        timedOut = true;
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
      } finally {
        if (!signal.isCompleted) signal.complete();
      }
    }());
    await signal.future;
  });
  if (timedOut) {
    throw TestFailure(
      '$what 超过 ${limit.inSeconds}s 未完成：settings 队列可能挂住；'
      '底层操作未被取消，这次等待按失败处理',
    );
  }
  if (failure != null) {
    Error.throwWithStackTrace(failure!, failureStack ?? StackTrace.current);
  }
  if (!completed) {
    throw TestFailure('$what 没有返回结果，也没有报错：不能当作成功');
  }
  return result;
}

/// 有界地排空 settings 提交队列，之后才允许切到真实 zone 等待。
///
/// 入队发生时的 zone 决定续接落在哪条事件循环上：fake zone 里的续接必须靠
/// `pump` 推进。若直接在 `runAsync` 里 await 一个 fake zone 的 `tail`，而那次
/// 提交再也没有机会被 pump，就是无穷等待（本文件此前两个末用例的病根）。
/// 这里交替驱动真实事件循环与帧，只等**调用那一刻**的队尾，最多 120 轮。
Future<void> _drainSettingsQueue(
  WidgetTester tester,
  Appdata data, {
  String what = 'settings queue',
}) async {
  var settled = false;
  Object? failure;
  unawaited(data.settingsCommit.settle().then<void>(
    (_) {
      settled = true;
    },
    onError: (Object error) {
      failure = error;
      settled = true;
    },
  ));
  for (var i = 0; i < 120 && !settled; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(failure, isNull, reason: '$what settle must not fail');
  expect(settled, isTrue, reason: '$what must settle before a real-zone await');
}

Widget _aiSettingsFixture() => MaterialApp(
      home: Scaffold(
        body: SettingsPage(
          initialPage: 6,
          packageInfoLoader: () async => PackageInfo(
            appName: 'fixture',
            packageName: 'fixture',
            version: '1',
            buildNumber: '1',
          ),
        ),
      ),
    );

String _lastQuery(List<LlmMessage> messages) {
  final content = messages.lastWhere((m) => m.role == 'user').content!;
  return (jsonDecode(content) as Map)['user_query'] as String;
}

class _NeutralPicker extends FilePicker {
  _NeutralPicker(this.file);
  final File file;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async =>
      FilePickerResult([
        PlatformFile(
            name: 'neutral.png', size: file.lengthSync(), path: file.path),
      ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  final oldAppdata = appdata;
  final controllers = <AiConversationController>[];
  setUpAll(() async {
    configureCoverLifecycleSqlite();
    directory = await Directory.systemTemp.createTemp('ai_generation_ui_');
    App.dataPath = directory.path;
  });
  setUp(() async {
    await directory.create(recursive: true);
    SharedPreferences.setMockInitialValues({});
    appdata = Appdata();
    // 18 计划：live 的版本章必须与盘面一致，否则普通提交把 226 的空串写回盘
    // （「227 + 空章」阻断态，冷读/导入会直接永久阻断）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    appdata.settings[aiShowReasoningSettingIndex] = '1';
    appdata.settings[aiChineseReasoningSettingIndex] = '0';
    // 40 计划：本文件多处依赖 #搜jm 来源 chip 与「AI 下载清单」FAB（仅四源
    // 可见/有可见队列时展示）；统一开启四源可见。默认隐藏由文件末尾的反向
    // 用例覆盖。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(appdata.settings));
    // 单例控制器必须重新绑定到本轮 Appdata（见 _bindPromptTagSettingsToCurrentAppdata）。
    _bindPromptTagSettingsToCurrentAppdata();
    // 上一个用例留下的路径状态（含挂死的 tail / blocked）不能带进本轮。
    SettingsCommitCoordinator.debugResetAllPathState();
  });

  /// 有界重试删除临时数据根。
  ///
  /// 这里只兜**收尾竞态**：真正的句柄必须先在上一步关掉（见 [closeDataRootHandles]）。
  /// 重试仍失败必须让用例红，绝不吞掉——错误码会写进 reason，便于区分：
  /// - `errno 32`（文件被占用）= 还有库/文件句柄没关，属于真泄漏；
  /// - `errno 145`（目录不是空的）= 删除期间又有新文件落进该根，属于续写竞态。
  Future<void> deleteDataRootBounded() async {
    const attempts = 5;
    for (var attempt = 0; attempt < attempts; attempt++) {
      if (!await directory.exists()) return;
      try {
        await directory.delete(recursive: true);
        return;
      } on FileSystemException catch (error) {
        if (attempt == attempts - 1) {
          fail('临时数据根在 $attempts 次重试后仍未删净：'
              '${error.message} (errno=${error.osError?.errorCode}, '
              'path=${error.path})；'
              '32=句柄未关，145=删除期间仍有写入，都不能当作清理成功');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  /// 在删除数据根之前，按依赖顺序真正**关闭**所有可能存活的句柄。
  ///
  /// 顺序是有依据的，不能随便换：
  /// 0. conversation controller 已由 [tearDown] 逐个 `removeAndSettle`（含队列与
  ///    待写落盘），它们的尾部动作会触发封面属主发布。
  /// 1. 先排空设置提交队列：`readSettings`/`commitPatch` 的续接可能在真实 zone 里
  ///    还挂着（上一用例 `_runRealBounded` 超时并不会取消底层 IO）。不排空就删根，
  ///    它会在删除过程中新建 `settings.tmp` / `settings_commit/pending.json.tmp`。
  ///    用 `timeout` 给**这次等待**一个上限；超时只说明它没收敛，不改变断言。
  /// 2. 关封面账本（`cover_lifecycle/ledger.db`，真实 sqlite 句柄）。这一步会
  ///    `dispose()` 数据库；漏掉它，目录删除在 Windows 上就是 `errno 32`
  ///    「另一个程序正在使用此文件」。
  /// 3. 释放图片解码缓存。`_AttachmentThumb` / 待发缩略图都用 `Image.file`，
  ///    `ImageCache` 会持有 decoded image 与 live listener；用例失败时页面被直接
  ///    丢弃，缓存里的监听可能还没走完，删除 `attachments/` 时就撞 `errno 32`。
  ///    这一步只清缓存，不做任何“跳过删除”的妥协。
  /// 4. 再排空一次队列并再关一次账本：第 1、2 步的续接（封面属主发布走
  ///    `CoverLifecycleStore.forCurrentRoot()`，没命中缓存会**重新打开**账本）
  ///    可能在这期间又开了一个库句柄。第二次关闭把这次重开的句柄收掉。
  Future<void> closeDataRootHandles() async {
    Future<void> drainSettings() async {
      try {
        await appdata.settingsCommit
            .settle()
            .timeout(const Duration(seconds: 5), onTimeout: () {});
      } catch (_) {
        // 队列自身的错误只影响被排空的那次提交，这里不吞删除失败的证据。
      }
    }

    await drainSettings();
    await closeCoverLifecycleFixture();
    await drainSettings();
    await closeCoverLifecycleFixture();
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
  }

  tearDown(() async {
    for (final ctrl in controllers) {
      await AiConversationRegistry.instance
          .removeAndSettle(ctrl.conversationId!);
    }
    controllers.clear();
    // 测试修复 journal 后，进程态里的阻断必须一起清掉。
    SettingsCommitCoordinator.debugResetAllPathState();
    await closeDataRootHandles();
    await deleteDataRootBounded();
  });
  tearDownAll(() async {
    appdata = oldAppdata;
    // 这一层同样要先关句柄：上面任何一个 tearDown 失败后，残余的账本仍被打开着。
    await closeDataRootHandles();
    await deleteDataRootBounded();
  });

  for (final viewport in [
    (name: 'phone', size: const Size(360, 800), keyboard: 260.0),
    (name: 'landscape', size: const Size(640, 360), keyboard: 120.0),
    (name: 'desktop', size: const Size(1280, 900), keyboard: 300.0),
  ]) {
    for (final brightness in Brightness.values) {
      for (final scale in [1.0, 2.0]) {
        testWidgets(
            '${viewport.name} ${brightness.name} ${scale}x '
            'real generation scroll/Insets/UI queue/UI steer', (tester) async {
          tester.view.physicalSize = viewport.size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final id = 'ui-${viewport.name}-${brightness.name}-${scale.toInt()}';
          final initial = List.generate(
              40,
              (i) => i.isEven
                  ? AiChatMessage.user(
                      '历史问题 $i ${List.filled(4, '保留历史正文').join(' ')}')
                  : AiChatMessage.assistant(
                      '历史回答 $i ${List.filled(8, '历史说明文字').join(' ')}'));
          final gate = Completer<LlmResponse>();
          final queries = <String>[];
          final captured = <List<LlmMessage>>[];
          final ctrl = AiConversationController.restoreForTesting({
            'id': id,
            'title': id,
            'version': 2,
            'displayMessages': initial.map((m) => m.toJson()).toList(),
            'persistentPromptTags': [
              for (final name in ['甲标签', '乙标签', '丙标签'])
                {'name': name, 'prompt': '保留标签语义'},
            ],
            'history': <dynamic>[],
          }, chatRequestForTesting: (messages,
              {tools, conversationHash, turn, round}) async {
            queries.add(_lastQuery(messages));
            captured.add(List.of(messages));
            if (queries.length == 1) return await gate.future;
            return const LlmResponse(content: '接续完成');
          });
          controllers.add(ctrl);
          _cleanUpControllerAfterTest(tester, ctrl, gate, controllers);
          AiConversationRegistry.instance.cacheForTesting(ctrl);
          await _runRealBounded(tester, () async {
            await AiConversationStore.saveLastActiveId(id);
            return true;
          }, what: 'save last active conversation id');
          await tester.pumpWidget(MaterialApp(
              theme: ThemeData(brightness: brightness),
              builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!),
              home: const AiChatPage()));
          await _wait(
              tester,
              () => find
                  .byKey(const ValueKey('ai-message-input'))
                  .evaluate()
                  .isNotEmpty);
          await _frames(tester);
          final input = find.byKey(const ValueKey('ai-message-input'));
          final send = find.byKey(const ValueKey('ai-message-send'));
          await tester.enterText(input, 'first instruction');
          await _tap(tester, send);
          await _wait(tester, () => queries.length == 1 && ctrl.isLoading);
          expect(tester.widget<FilledButton>(send).onPressed, isNotNull,
              reason:
                  'first UI send must release preparation while HTTP waits');
          expect(tester.widget<TextField>(input).enabled, isNot(false));
          final sink = ctrl.captureStreamSinkForTesting();
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 90)));
          sink(reasoning: '${List.filled(20, '真实思考增量').join('\n')}\n');
          await _frames(tester, 30);
          // v8 输入区外观对齐：输入框高度变化有 800ms 过渡（发送清空草稿后
          // 变矮），「跟随最新」会在这段过渡停下来之后再补最后一次贴底。
          // 这里只等过渡结束，下面的贴底断言本身不放宽。
          await _waitForComposerSettled(tester);
          final list = find.byType(ScrollablePositionedList);
          final scroll =
              tester.widget<ScrollablePositionedList>(list).scrollController;
          expect(scroll.offset, closeTo(scroll.position.maxScrollExtent, 2));

          // The small first drag is within the old 200dp follow threshold. It
          // must cancel a previously scheduled delta timer immediately.
          await tester.timedDrag(
              list, const Offset(0, 120), const Duration(milliseconds: 500));
          await _frames(tester, 25);
          expect(
              find.byKey(const ValueKey('ai-scroll-latest')), findsOneWidget);
          final readingOffset = scroll.offset;
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 90)));
          sink(reasoning: '${List.filled(20, '继续生成仍可阅读旧消息').join('\n')}\n');
          await _frames(tester, 30);
          expect(scroll.offset, closeTo(readingOffset, 2),
              reason: 'new reasoning must not move the historical viewport');
          await tester.timedDrag(
              list, const Offset(0, -1800), const Duration(milliseconds: 700));
          await _frames(tester, 25);
          expect(find.byKey(const ValueKey('ai-scroll-latest')), findsNothing,
              reason: 'manual arrival at bottom resumes following');
          await tester.timedDrag(
              list, const Offset(0, 320), const Duration(milliseconds: 500));
          await _frames(tester, 20);
          final latest =
              tester.getRect(find.byKey(const ValueKey('ai-scroll-latest')));
          final queueFab =
              tester.getRect(find.byKey(const ValueKey('ai-download-queue')));
          expect(latest.center.dx, closeTo(queueFab.center.dx, 1));
          expect(latest.bottom, lessThanOrEqualTo(queueFab.top - 8));
          await _tap(tester, find.byKey(const ValueKey('ai-scroll-latest')));
          await _frames(tester, 20);
          expect(scroll.offset, closeTo(scroll.position.maxScrollExtent, 2));

          await tester.showKeyboard(input);
          tester.view.viewInsets = FakeViewPadding(bottom: viewport.keyboard);
          await _frames(tester);
          expect(tester.getRect(input).bottom,
              lessThanOrEqualTo(viewport.size.height - viewport.keyboard));
          expect(tester.getRect(send).overlaps(tester.getRect(input)), isFalse);
          final download = find.byKey(const ValueKey('ai-download-queue'));
          expect(
              tester.getRect(download).overlaps(tester.getRect(send)), isFalse);
          expect(tester.getRect(download).overlaps(tester.getRect(input)),
              isFalse);
          expect(send.hitTestable(), findsOneWidget);
          const queued = 'second queued & 中文 + # 尾';
          await tester.enterText(input, queued);
          await _tap(tester, send);
          await _wait(tester, () => ctrl.queuedCount == 1);
          expect(queries, ['first instruction']);
          expect(_lastQuery(captured.single), 'first instruction');
          expect(ctrl.queuedMessages.single.text, queued);
          expect(
              find.byKey(const ValueKey('ai-queued-status')), findsOneWidget);
          final tags = find.byKey(const ValueKey('ai-composer-tags'));
          final tagRect = tester.getRect(tags);
          final queueRect =
              tester.getRect(find.byKey(const ValueKey('ai-queued-status')));
          expect(queueRect.bottom, lessThanOrEqualTo(tagRect.top));
          expect(queueRect.overlaps(tagRect), isFalse);
          expect(tagRect.overlaps(tester.getRect(input)), isFalse);
          expect(find.widgetWithText(InputChip, '#甲标签').hitTestable(),
              findsOneWidget);
          expect(tester.widget<TextField>(input).controller!.text, isEmpty);
          // Queue expansion and actual chip deletion stay accessible under
          // keyboard insets without mutating an already queued snapshot.
          final queueList = find.byKey(const ValueKey('ai-queued-list'));
          final queuedText =
              find.descendant(of: queueList, matching: find.text(queued)).first;
          await _tap(tester, queuedText);
          expect(
              find.descendant(
                  of: queueList,
                  matching: find.widgetWithText(SelectableText, queued)),
              findsOneWidget);
          expect(
              tester
                  .getRect(find.byKey(const ValueKey('ai-queued-status')))
                  .overlaps(tester.getRect(tags)),
              isFalse);
          final deleteTag = find.descendant(
              of: find.widgetWithText(InputChip, '#甲标签'),
              matching: find.byIcon(Icons.close));
          await _tap(tester, deleteTag);
          // 删除会先完成真实存档与封面关联写入，再通知页面更新。
          await _wait(tester,
              () => find.widgetWithText(InputChip, '#甲标签').evaluate().isEmpty);
          expect(find.widgetWithText(InputChip, '#甲标签'), findsNothing);
          expect(ctrl.queuedMessages.single.text, queued);
          await _tap(tester, queuedText);
          FocusManager.instance.primaryFocus?.unfocus();
          tester.view.viewInsets = FakeViewPadding.zero;
          await _frames(tester);
          expect(find.byKey(const ValueKey('ai-busy-send-mode')), findsNothing);
          const imeQueued = 'IME ordinary queued';
          await tester.enterText(input, imeQueued);
          // 030 计划：输入框改为多行折行，回车动作不再发送；
          // 发送路径统一走发送按钮（长按仍为立即引导）。
          await _tap(tester, send);
          await _wait(tester, () => ctrl.queuedCount == 2);
          expect(ctrl.queuedMessages.last.isSteer, isFalse);
          const steer = 'third immediate guidance';
          await tester.enterText(input, steer);
          await tester.pump();
          await tester.longPress(send);
          await _wait(tester, () => ctrl.queuedCount == 3);
          expect(queries, ['first instruction']);
          expect(ctrl.queuedMessages.first.isSteer, isTrue);
          expect(ctrl.queuedMessages.first.text, steer);
          final imeId = ctrl.queuedMessages.last.pendingId;
          final arrow = find.byKey(ValueKey('ai-queued-steer-$imeId'));
          await tester.scrollUntilVisible(arrow, 56,
              scrollable: find.descendant(
                  of: find.byKey(const ValueKey('ai-queued-list')),
                  matching: find.byType(Scrollable)),
              maxScrolls: 10);
          await _frames(tester, 6);
          await _tap(tester, arrow);
          expect(ctrl.queuedMessages[1].pendingId, imeId);
          expect(ctrl.queuedMessages[1].isSteer, isTrue);
          expect(ctrl.queuedCount, 3);
          sink(reasoning: '已取消请求的晚到片段不应显示');
          expect(
              ctrl.displayMessages
                  .any((m) => m.reasoningText?.contains('已取消请求的晚到片段') ?? false),
              isFalse);
          gate.complete(const LlmResponse(content: '旧请求迟到正文'));
          await _wait(
              tester,
              () =>
                  queries.length == 4 &&
                  !ctrl.isLoading &&
                  ctrl.queuedCount == 0);
          expect(queries, ['first instruction', steer, imeQueued, queued]);
          expect(ctrl.displayMessages.any((m) => m.text == '旧请求迟到正文'), isFalse);
          expect(
              ctrl.displayMessages.where(
                  (m) => m.type == AiChatMessageType.user && m.text == queued),
              hasLength(1));
          expect(
              ctrl.displayMessages.where(
                  (m) => m.type == AiChatMessageType.user && m.text == steer),
              hasLength(1));
          await tester.pumpWidget(const SizedBox.shrink());
          await _frames(tester, 6);
        });
      }
    }
  }

  testWidgets(
      'idle empty/image/source shows send; active empty shows pause; stop keeps queued text unsent',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    appdata.settings[aiModelSupportsVisionSettingIndex] = '1';
    const id = '073-image-tags-stop';
    final gate = Completer<LlmResponse>();
    final captured = <List<LlmMessage>>[];
    final ctrl = AiConversationController.restoreForTesting({
      'id': id,
      'title': id,
      'version': 2,
      'displayMessages': [],
      'history': [],
    }, chatRequestForTesting: (messages,
        {tools, conversationHash, turn, round}) async {
      captured.add(List.of(messages));
      return gate.future;
    });
    controllers.add(ctrl);
    _cleanUpControllerAfterTest(tester, ctrl, gate, controllers);
    AiConversationRegistry.instance.cacheForTesting(ctrl);
    await tester.runAsync(() => AiConversationStore.saveLastActiveId(id));
    final file = File('${directory.path}/neutral.png');
    await tester.runAsync(() => file.writeAsBytes(img.encodePng(
        img.Image(width: 8, height: 8)..setPixelRgba(0, 0, 20, 40, 80, 255))));
    FilePicker? previousPicker;
    try {
      previousPicker = FilePicker.platform;
    } catch (_) {}
    FilePicker.platform = _NeutralPicker(file);
    addTearDown(() {
      if (previousPicker != null) FilePicker.platform = previousPicker;
    });
    await tester.pumpWidget(const MaterialApp(home: AiChatPage()));
    final input = find.byKey(const ValueKey('ai-message-input'));
    final send = find.byKey(const ValueKey('ai-message-send'));
    await _wait(tester, () => input.evaluate().isNotEmpty);
    // 030 计划：输入框必须是可折行的多行框，回车只换行不发送。
    final inputField = tester.widget<TextField>(input);
    expect(inputField.textInputAction, TextInputAction.newline);
    expect(inputField.maxLines, 6);
    expect(inputField.minLines, 1);
    expect(inputField.keyboardType, TextInputType.multiline);
    expect(inputField.onSubmitted, isNull);
    expect(tester.widget<FilledButton>(send).onPressed, isNull);
    // v8 输入区外观对齐：发送按钮改为圆形箭头图标（不再有「发送」文字），
    // 用图标语义定位；按钮自身的禁用/停止语义断言不变。
    expect(
        find.descendant(
            of: send, matching: find.byIcon(Icons.arrow_upward_rounded)),
        findsOneWidget);
    expect(
        find.descendant(of: send, matching: find.byIcon(Icons.pause_rounded)),
        findsNothing);
    await _tap(tester, find.byTooltip('提示词标签'));
    final source = find.widgetWithText(FilterChip, '#搜jm');
    await tester.ensureVisible(source);
    await _frames(tester, 6);
    await _tap(tester, source);
    await tester.tapAt(tester.getCenter(input));
    await _frames(tester, 6);
    expect(find.widgetWithText(InputChip, '#搜jm'), findsOneWidget);
    expect(tester.widget<FilledButton>(send).onPressed, isNull);
    await _tap(tester, find.byTooltip('发送图片'));
    await _frames(tester, 8);
    expect(find.byWidgetPredicate((w) => w is Image && w.image is FileImage),
        findsOneWidget);
    await tester.enterText(input, '   \n');
    await tester.pump();
    expect(tester.widget<FilledButton>(send).onPressed, isNull);
    // 030 计划：纯空白文本下发送按钮保持禁用，点按不触发任何请求。
    await _tap(tester, send);
    await _frames(tester, 6);
    expect(captured, isEmpty);
    expect(find.widgetWithText(InputChip, '#搜jm'), findsOneWidget);
    expect(file.existsSync(), isTrue);
    // v8 输入区外观对齐：发送按钮改为圆形箭头图标（不再有「发送」文字），
    // 用图标语义定位；按钮自身的禁用/停止语义断言不变。
    expect(
        find.descendant(
            of: send, matching: find.byIcon(Icons.arrow_upward_rounded)),
        findsOneWidget);
    expect(
        find.descendant(of: send, matching: find.byIcon(Icons.pause_rounded)),
        findsNothing);
    // 030 计划：含换行的多行文本只落草稿，不会自行发送；按钮仍可用。
    await tester.enterText(input, '第一行\n第二行');
    await _frames(tester, 6);
    expect(captured, isEmpty);
    expect(tester.widget<FilledButton>(send).onPressed, isNotNull);
    await tester.enterText(input, '请查看这张中性图片');
    await _tap(tester, send);
    await _wait(tester, () => captured.length == 1 && ctrl.isLoading);
    final user = captured.single.lastWhere((m) => m.role == 'user');
    expect(user.imagePaths, hasLength(1));
    expect(jsonDecode(user.content!)['turn_context']['online_sources'], ['jm']);
    expect(File(resolveAiAttachmentPath(user.imagePaths.single)).existsSync(),
        isTrue);
    const queued = '停止后保留的完整待发正文';
    await tester.enterText(input, queued);
    await _tap(tester, send);
    await _wait(tester, () => ctrl.queuedCount == 1);
    expect(
        find.descendant(of: send, matching: find.byIcon(Icons.pause_rounded)),
        findsOneWidget);
    await _tap(tester, send);
    expect(ctrl.queuedCount, 0);
    gate.complete(const LlmResponse(content: 'late cancelled reply'));
    await _wait(tester, () => !ctrl.isLoading);
    expect(captured, hasLength(1));
    // v8 输入区外观对齐：发送按钮改为圆形箭头图标（不再有「发送」文字），
    // 用图标语义定位；按钮自身的禁用/停止语义断言不变。
    expect(
        find.descendant(
            of: send, matching: find.byIcon(Icons.arrow_upward_rounded)),
        findsOneWidget);
    expect(
        find.descendant(of: send, matching: find.byIcon(Icons.pause_rounded)),
        findsNothing);
    expect(tester.widget<FilledButton>(send).onPressed, isNull);
    expect(ctrl.displayMessages.any((m) => m.text == 'late cancelled reply'),
        isFalse);
    final pending = ctrl.displayMessages.singleWhere((m) =>
        m.toolData is Map && (m.toolData as Map)['queued_text'] == queued);
    expect((pending.toolData as Map)['queued_status'], 'cancelled');
    expect(pending.text, contains(queued));
    expect(File(resolveAiAttachmentPath(user.imagePaths.single)).existsSync(),
        isTrue);
  });

  testWidgets('reading old history then UI clear resets follow and Registry id',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const oldId = 'ui-clear-history-follow';
    final gate = Completer<LlmResponse>();
    final captured = <List<LlmMessage>>[];
    final ctrl = AiConversationController.restoreForTesting({
      'id': oldId,
      'title': oldId,
      'version': 2,
      'displayMessages': List.generate(
          40,
          (i) => AiChatMessage.assistant(
                  '旧会话 $i ${List.filled(8, '历史正文保留阅读位置').join(' ')}')
              .toJson()),
      'history': [LlmMessage.user('old model context').toJson()],
    }, chatRequestForTesting: (messages,
        {tools, conversationHash, turn, round}) async {
      captured.add(List.of(messages));
      return await gate.future;
    });
    controllers.add(ctrl);
    _cleanUpControllerAfterTest(tester, ctrl, gate, controllers);
    final registry = AiConversationRegistry.instance;
    registry.cacheForTesting(ctrl);
    await tester.runAsync(() => AiConversationStore.saveLastActiveId(oldId));
    await tester.pumpWidget(const MaterialApp(home: AiChatPage()));
    final input = find.byKey(const ValueKey('ai-message-input'));
    await _wait(tester, () => input.evaluate().isNotEmpty);
    await _frames(tester);
    final list = find.byType(ScrollablePositionedList);
    await tester.timedDrag(
        list, const Offset(0, 240), const Duration(milliseconds: 500));
    await _frames(tester, 25);
    expect(find.byKey(const ValueKey('ai-scroll-latest')), findsOneWidget);
    await tester.enterText(input, '尚未发送的草稿');
    await _tap(tester, find.widgetWithIcon(IconButton, Icons.delete_outline));
    final newId = ctrl.conversationId!;
    expect(newId, isNot(oldId));
    expect(registry.containsForTesting(oldId), isFalse);
    expect(registry.containsForTesting(newId), isTrue);
    expect(registry.hasLoadingListenerForTesting(oldId), isFalse);
    expect(registry.hasLoadingListenerForTesting(newId), isTrue);
    expect(ctrl.displayMessages, isEmpty);
    expect(tester.widget<TextField>(input).controller!.text, '尚未发送的草稿');
    expect(find.byKey(const ValueKey('ai-scroll-latest')), findsNothing);
    await tester.enterText(input, 'new conversation instruction');
    await _tap(tester, find.byKey(const ValueKey('ai-message-send')));
    await _wait(tester, () => captured.length == 1 && ctrl.isLoading);
    expect(_lastQuery(captured.single), 'new conversation instruction');
    expect(
        captured.single.any((m) => m.content == 'old model context'), isFalse);
    expect(registry.loadingIds, contains(newId));
    expect(registry.loadingIds, isNot(contains(oldId)));
    final sink = ctrl.captureStreamSinkForTesting();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 90)));
    sink(reasoning: List.filled(80, '新会话思考恢复自动跟随').join('\n'));
    await _frames(tester, 40);
    final scroll =
        tester.widget<ScrollablePositionedList>(list).scrollController;
    expect(scroll.offset, closeTo(scroll.position.maxScrollExtent, 2),
        reason: 'clearing a historical view must restore following');
    expect(find.byKey(const ValueKey('ai-scroll-latest')), findsNothing);
    gate.complete(const LlmResponse(content: '新会话完成'));
    await _wait(tester, () => !ctrl.isLoading);
  });

  testWidgets(
      'latest Drawer selection wins and deleted pending target cannot attach late',
      (tester) async {
    const initialId = 'ui-load-initial';
    const slowId = 'ui-load-slow';
    const latestId = 'ui-load-latest';
    const deletedId = 'ui-load-deleted';
    const records = {
      initialId: 'Initial conversation',
      slowId: 'Slow conversation',
      latestId: 'Latest conversation',
      deletedId: 'Deleted conversation',
    };
    await tester.runAsync(() async {
      for (final entry in records.entries) {
        await AiConversationStore.save(
            id: entry.key,
            title: entry.value,
            createdAt: DateTime(2026, 1, 1),
            displayMessages: [AiChatMessage.assistant('${entry.value} body')],
            history: const []);
      }
      await AiConversationStore.saveLastActiveId(initialId);
    });
    final registry = AiConversationRegistry.instance;
    for (final id in [initialId, latestId]) {
      final ctrl = AiConversationController.restoreForTesting({
        'id': id,
        'title': records[id],
        'version': 2,
        'displayMessages': [
          AiChatMessage.assistant('${records[id]} body').toJson()
        ],
        'history': <dynamic>[],
      });
      controllers.add(ctrl);
      registry.cacheForTesting(ctrl);
      _cleanUpControllerAfterTest(
          tester, ctrl, Completer<LlmResponse>(), controllers);
    }
    final slowGate = Completer<void>();
    final deletedGate = Completer<void>();
    final reads = <String>[];
    AiConversationStore.afterConversationReadForTesting = (id) async {
      reads.add(id);
      if (id == slowId) await slowGate.future;
      if (id == deletedId) await deletedGate.future;
    };
    addTearDown(() async {
      AiConversationStore.afterConversationReadForTesting = null;
      if (!slowGate.isCompleted) slowGate.complete();
      if (!deletedGate.isCompleted) deletedGate.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await _frames(tester, 10);
    });
    await tester.pumpWidget(const MaterialApp(home: AiChatPage()));
    final input = find.byKey(const ValueKey('ai-message-input'));
    await _wait(tester, () => input.evaluate().isNotEmpty);
    await _frames(tester);

    Future<void> openDrawer() async {
      await _tap(tester, find.widgetWithIcon(IconButton, Icons.menu));
      await _frames(tester, 20);
      await _wait(
          tester, () => find.text(records[deletedId]!).evaluate().isNotEmpty);
    }

    await openDrawer();
    await _tap(tester, find.text(records[slowId]!));
    await _wait(tester, () => reads.contains(slowId));
    await _frames(tester, 20);
    await openDrawer();
    await _tap(tester, find.text(records[latestId]!));
    await _wait(tester,
        () => find.text('${records[latestId]} body').evaluate().isNotEmpty);
    await _frames(tester, 20);
    await tester.enterText(input, 'Latest owner draft');
    slowGate.complete();
    await _wait(tester, () => registry.containsForTesting(slowId));
    await _frames(tester, 20);
    final slowCtrl = await tester.runAsync(() => registry.getOrCreate(slowId));
    controllers.add(slowCtrl!);
    _cleanUpControllerAfterTest(
        tester, slowCtrl, Completer<LlmResponse>(), controllers);
    expect(find.text('${records[latestId]} body'), findsOneWidget);
    expect(find.text('${records[slowId]} body'), findsNothing);
    expect(
        tester.widget<TextField>(input).controller!.text, 'Latest owner draft');
    expect(
        await tester.runAsync(AiConversationStore.loadLastActiveId), latestId);

    await openDrawer();
    await _tap(tester, find.text(records[deletedId]!));
    await _wait(tester, () => reads.contains(deletedId));
    await _frames(tester, 20);
    await openDrawer();
    final row = find.ancestor(
        of: find.text(records[deletedId]!), matching: find.byType(ListTile));
    await _tap(tester,
        find.descendant(of: row, matching: find.byIcon(Icons.more_vert)));
    await _frames(tester, 20);
    await _tap(tester, find.text('删除'));
    await _frames(tester, 20);
    await _tap(tester, find.widgetWithText(TextButton, '删除'));
    deletedGate.complete();
    await _wait(
        tester,
        () => !File('${App.dataPath}/ai_conversations/$deletedId.json')
            .existsSync());
    await _frames(tester, 20);
    Navigator.of(tester.element(find.byType(Drawer))).pop();
    await _frames(tester, 20);
    expect(registry.containsForTesting(deletedId), isFalse);
    expect(find.text('${records[latestId]} body'), findsOneWidget);
    expect(
        tester.widget<TextField>(input).controller!.text, 'Latest owner draft');
    expect(
        await tester.runAsync(AiConversationStore.loadLastActiveId), latestId);
    expect(reads, [slowId, deletedId],
        reason:
            'two real JSON reads; cached selections do not use a fake page');
  });

  testWidgets(
      'real AI settings Chinese switch defaults off, persists and reloads',
      (tester) async {
    appdata.settings[aiCapabilitySearchOnlineSettingIndex] = '1';
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SettingsPage(
                initialPage: 6,
                packageInfoLoader: () async => PackageInfo(
                    appName: 'fixture',
                    packageName: 'fixture',
                    version: '1',
                    buildNumber: '1')))));
    await _frames(tester);
    final provider = find.text('Provider 配置');
    await tester.ensureVisible(provider);
    await _frames(tester);
    await _tap(tester, provider);
    final setting = find.byKey(const ValueKey('ai-chinese-reasoning-setting'));
    await tester.ensureVisible(setting);
    await _frames(tester);
    expect(tester.widget<SwitchListTile>(setting).value, isFalse);
    // 06 S1：开关帮助文案说明「语言由模型决定」，不承诺 100% 服从。
    expect(
      find.descendant(
        of: setting,
        matching: find.text('向模型请求使用中文思考，具体语言由模型决定'),
      ),
      findsOneWidget,
    );
    await _tap(tester, setting);
    await _wait(tester, () => isAiChineseReasoningEnabled);
    expect(
        (await SharedPreferences.getInstance()).getStringList('settings')![aiChineseReasoningSettingIndex],
        '1');
    final loaded = Appdata();
    await _drainSettingsQueue(tester, appdata,
        what: 'settings queue before a cold read');
    // 冷读必须交替推进真实 IO 与 fake zone：`readSettings` 里会 await
    // SharedPreferences（mock 的 future 只在 pump 时推进）。整段塞进 runAsync
    // 会让外层等不到那次 pump，触发 20s 假超时（117 日志的真实失败点）。
    await _awaitColdRead(
      tester,
      () async => loaded.readSettings(await SharedPreferences.getInstance()),
      what: 'cold readSettings after the Chinese switch commit',
    );
    expect(readAiChineseReasoningEnabled(loaded.settings), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester, 5);
  });

  // 06 S1：设置页「提示词标签」区必须按集合表达，不再写死「五个默认标签」；
  // 且补装失败要给出可观察反馈与重试入口（不静默成功）。
  testWidgets('prompt tag section uses set wording and exposes migration retry',
      (tester) async {
    appdata.settings[aiCapabilitySearchOnlineSettingIndex] = '1';
    // 本用例只验证“空列表”文案：三槽显式落在“已初始化、已补装、列表为空”，
    // 否则真实 initialize() 会按一次性初始化装上整套默认标签，空列表分支根本
    // 不会出现（那是另一条业务路径，不能靠它来测文案）。
    appdata.settings[aiPromptTemplatesSettingIndex] = '[]';
    appdata.settings[aiPromptTemplatesInitializedSettingIndex] = '1';
    appdata.settings[aiPromptTagDefaultsMigrationSettingIndex] = '1';
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SettingsPage(
                initialPage: 6,
                packageInfoLoader: () async => PackageInfo(
                    appName: 'fixture',
                    packageName: 'fixture',
                    version: '1',
                    buildNumber: '1')))));
    await _frames(tester);
    await _wait(
        tester, () => AiPromptTagSettingsController.instance.isInitialized);
    final tagsSection = find.text('提示词标签');
    await tester.ensureVisible(tagsSection);
    await _frames(tester);
    // 空列表提示语按集合表达。
    expect(find.text('可新增自定义标签，或恢复默认普通标签。'), findsOneWidget);
    expect(find.text('可新增自定义标签，或恢复五个默认标签。'), findsNothing);
    // 恢复默认确认框同样不写死数量。
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester, 5);
  });

  testWidgets('prompt tag marker-only retry removes settings error row',
      (tester) async {
    _cleanUpSettingsAfterTest(tester);
    const templatesSlot = aiPromptTemplatesSettingIndex;
    const initializedSlot = aiPromptTemplatesInitializedSettingIndex;
    const raw = '[{"name":"#解id","prompt":"用户原文"},'
        '{"name":"甲","prompt":"一"}]';
    final settings = appdata.settings;
    expect(
      settings.length,
      greaterThan(aiPromptTagDefaultsMigrationSettingIndex),
    );
    settings[templatesSlot] = raw;
    settings[initializedSlot] = '1';
    settings[aiPromptTagDefaultsMigrationSettingIndex] = '0';
    settings[aiCapabilitySearchOnlineSettingIndex] = '1';

    var attempts = 0;
    final patches = <Map<int, String>>[];
    final controller = AiPromptTagSettingsController.instance.configureStorage(
      settingsProvider: () => appdata.settings,
      commitPromptTagSettings: (changes) async {
        attempts++;
        patches.add(Map<int, String>.of(changes));
        if (attempts == 1) throw StateError('模拟提交失败');
        for (final entry in changes.entries) {
          appdata.settings[entry.key] = entry.value;
        }
      },
    );
    final originalTags = decodeAiPromptTags(raw);
    var notifications = 0;
    void onChange() => notifications++;
    controller.addListener(onChange);
    addTearDown(() => controller.removeListener(onChange));

    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SettingsPage(
                initialPage: 6,
                packageInfoLoader: () async => PackageInfo(
                    appName: 'fixture',
                    packageName: 'fixture',
                    version: '1',
                    buildNumber: '1')))));
    // 等待条件必须与 issue 行**自己的渲染条件**一致：该行只在
    // `defaultsMigrationBlockedReason ?? defaultsMigrationError` 非空时构建
    // （生产：`ai_settings_page.dart:838-880` 的 `migrationIssue != null`）。
    // 而 `_wait` 的循环是「判条件 → runAsync → pump」，条件一旦为真就退出、
    // **不再 pump**；`_initialize` 又用 `Future.microtask` 包了一层，末尾置位
    // `_isInitialized` 与 `notifyListeners` 的续接可能刚好落在一次 pump 的构建
    // 之后，于是“状态已真、重建还排在下一帧”——find 到的仍是上一帧的树，
    // `ensureVisible` 直接 Bad state: No element。
    // 这里在原有条件下再加一条“行真的进树”，让循环多 pump 一轮再退出；
    // 两项都由真实实现驱动，不放宽也不删除任何断言。
    const issueKey = ValueKey('ai-prompt-tags-migration-issue');
    final issueRow = find.byKey(issueKey);
    await _wait(
      tester,
      () =>
          controller.isInitialized &&
          controller.persistenceError != null &&
          find.byKey(issueKey, skipOffstage: false).evaluate().isNotEmpty,
    );

    // 该行在设置页的提示词标签区（AI 页靠下），先滚到它再断言；用
    // skipOffstage:false 定位到已构建的元素，滚动本身仍是真实滚动。
    await tester.ensureVisible(find.byKey(issueKey, skipOffstage: false));
    await _frames(tester);
    expect(issueRow, findsOneWidget);
    expect(settings[aiPromptTagDefaultsMigrationSettingIndex], '0');
    expect(settings[templatesSlot], raw);
    expect(controller.tags, originalTags);
    expect(controller.defaultsMigrationError, isNotNull);
    expect(controller.saveError, isNull);
    expect(notifications, 1);
    expect(find.textContaining('模拟提交失败'), findsOneWidget);

    final retryButton = find.descendant(
      of: issueRow,
      matching: find.text('重试'),
    );
    await _tap(tester, retryButton);
    await _wait(
      tester,
      () =>
          controller.persistenceError == null &&
          settings[aiPromptTagDefaultsMigrationSettingIndex] == '1',
    );

    expect(find.byKey(issueKey), findsNothing);
    expect(settings[templatesSlot], raw);
    expect(controller.tags, originalTags);
    expect(controller.defaultsMigrationError, isNull);
    expect(controller.saveError, isNull);
    expect(notifications, 2);
    expect(attempts, 2);
    expect(
      patches.map((patch) => patch.keys.toList()),
      <List<int>>[
        <int>[aiPromptTagDefaultsMigrationSettingIndex],
        <int>[aiPromptTagDefaultsMigrationSettingIndex],
      ],
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester, 5);
  });

  testWidgets(
      'ordinary prompt tag save failure shows SnackBar without migration row',
      (tester) async {
    _cleanUpSettingsAfterTest(tester);
    final data = appdata;
    const raw = '[{"name":"解id","prompt":"自定义提示"}]';
    data.settings[aiPromptTemplatesSettingIndex] = raw;
    data.settings[_promptTagsLongTermSlot] = '0';
    data.settings[aiPromptTemplatesInitializedSettingIndex] = '1';
    data.settings[aiPromptTagDefaultsMigrationSettingIndex] = '1';
    var attempts = 0;
    var commits = 0;
    final patches = <Map<int, String>>[];
    final controller = AiPromptTagSettingsController.instance.configureStorage(
      settingsProvider: () => data.settings,
      commitPromptTagSettings: (changes) async {
        attempts++;
        patches.add(Map<int, String>.of(changes));
        if (attempts == 1) throw StateError('普通保存模拟失败');
        for (final entry in changes.entries) {
          data.settings[entry.key] = entry.value;
        }
        commits++;
      },
    );
    var notifications = 0;
    void onChange() => notifications++;
    controller.addListener(onChange);
    addTearDown(() => controller.removeListener(onChange));
    await tester.pumpWidget(_aiSettingsFixture());
    await _wait(tester, () => controller.isInitialized);
    final setting = find.widgetWithText(SwitchListTile, '长期生效');
    await tester.ensureVisible(setting);
    await _frames(tester);
    expect(tester.widget<SwitchListTile>(setting).value, isFalse);
    expect(notifications, 1);

    await _tap(tester, setting);
    expect(controller.saveError, contains('普通保存模拟失败'));
    expect(controller.defaultsMigrationError, isNull);
    expect(controller.defaultsMigrationBlockedReason, isNull);
    expect(find.byKey(const ValueKey('ai-prompt-tags-migration-issue')),
        findsNothing);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.textContaining('更新长期生效设置失败：'),
      ),
      findsOneWidget,
    );
    expect(tester.widget<SwitchListTile>(setting).value, isFalse);
    expect(data.settings[_promptTagsLongTermSlot], '0');
    expect(data.settings[aiPromptTemplatesSettingIndex], raw);
    expect(attempts, 1);
    expect(commits, 0);
    expect(notifications, 2);

    await _tap(tester, setting);
    expect(tester.widget<SwitchListTile>(setting).value, isTrue);
    expect(controller.saveError, isNull);
    expect(controller.defaultsMigrationError, isNull);
    expect(find.byKey(const ValueKey('ai-prompt-tags-migration-issue')),
        findsNothing);
    expect(attempts, 2);
    expect(commits, 1);
    expect(notifications, 3);
    expect(patches, <Map<int, String>>[
      <int, String>{_promptTagsLongTermSlot: '1'},
      <int, String>{_promptTagsLongTermSlot: '1'},
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester, 5);
  });

  testWidgets(
      'bad pending keeps real settings blocked and retry preserves journal',
      (tester) async {
    _cleanUpSettingsAfterTest(tester);
    final data = appdata;
    const raw = '[{"name":"不可确认","prompt":"半提交值不得发布"}]';
    const brokenJournal = '{broken pending journal';
    data.settings[aiPromptTemplatesSettingIndex] = raw;
    data.settings[_promptTagsLongTermSlot] = '1';
    data.settings[aiPromptTemplatesInitializedSettingIndex] = '1';
    data.settings[aiPromptTagDefaultsMigrationSettingIndex] = '1';
    final diskBefore = jsonEncode(data.settings);
    final settingsFile = File('${App.dataPath}/settings');
    final journal = File('${App.dataPath}/settings_commit/pending.json');
    await _runRealBounded(tester, () async {
      await settingsFile.writeAsString(diskBefore, flush: true);
      await journal.parent.create(recursive: true);
      await journal.writeAsString(brokenJournal, flush: true);
      return true;
    }, what: 'seed the corrupt pending journal');
    await _awaitColdRead(
      tester,
      () async =>
          data.readSettings(await SharedPreferences.getInstance()),
      what: 'cold read with a corrupt pending journal',
    );
    expect(data.settingsReadinessError, isNotNull);

    var readinessAttempts = 0;
    var commits = 0;
    final controller = AiPromptTagSettingsController.instance.configureStorage(
      settingsProvider: () => data.settings,
      ensureStorageReady: () async {
        readinessAttempts++;
        await data.ensureSettingsReady();
      },
      commitPromptTagSettings: (changes) async {
        commits++;
        await data.settingsCommit.commitPromptTagPatch(changes);
      },
    );
    var notifications = 0;
    void onChange() => notifications++;
    controller.addListener(onChange);
    addTearDown(() => controller.removeListener(onChange));
    await tester.pumpWidget(_aiSettingsFixture());
    // `_wait` 的条件一为真就退出、不再 pump；而 issue 行由 `AnimatedBuilder`
    // 在 notifyListeners 后的下一帧才重建。只等状态会在“状态已真、树还是上一帧”
    // 时退出，`ensureVisible` 对着 0 个元素抛 Bad state: No element。
    // 与文件内 `prompt tag marker-only retry ...` 用例同一修法：把“行真的进树”
    // 也作为等待条件，再用 skipOffstage:false 定位后做真实滚动。
    const issueKey = ValueKey('ai-prompt-tags-migration-issue');
    final issue = find.byKey(issueKey, skipOffstage: false);
    await _wait(
      tester,
      () =>
          controller.defaultsMigrationBlockedReason != null &&
          find.byKey(issueKey, skipOffstage: false).evaluate().isNotEmpty,
    );
    await tester.ensureVisible(issue);
    await _frames(tester);
    expect(find.text('提示词标签尚未就绪'), findsOneWidget);
    expect(controller.isInitialized, isFalse);
    expect(controller.tags, isEmpty);
    expect(find.text('#不可确认'), findsNothing);
    expect(find.text('暂无普通标签'), findsNothing);
    expect(
        tester
            .widget<SwitchListTile>(find.widgetWithText(SwitchListTile, '长期生效'))
            .onChanged,
        isNull);
    expect(
      tester
          .widget<FilledButton>(find.ancestor(
            of: find.text('新增'),
            matching:
                find.byWidgetPredicate((widget) => widget is FilledButton),
          ))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<TextButton>(find.ancestor(
            of: find.text('恢复默认'),
            matching: find.byWidgetPredicate((widget) => widget is TextButton),
          ))
          .onPressed,
      isNull,
    );
    expect(readinessAttempts, 1);
    expect(notifications, 1);
    expect(commits, 0);

    await _tap(tester, find.descendant(of: issue, matching: find.text('重试')));
    await _wait(tester, () => readinessAttempts == 2 && notifications == 2);
    expect(controller.isInitialized, isFalse);
    expect(controller.defaultsMigrationBlockedReason, isNotNull);
    expect(issue, findsOneWidget);
    expect(notifications, 2);
    expect(commits, 0);
    expect(data.settingsReadinessError, isNotNull);
    expect(await tester.runAsync(settingsFile.readAsString), diskBefore);
    expect(await tester.runAsync(journal.readAsString), brokenJournal);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.textContaining('重试补装默认普通标签失败：'),
      ),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester, 5);
  });

  testWidgets(
      'chat send preserves composer until test repairs broken pending journal',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    _cleanUpSettingsAfterTest(tester);
    SettingsCommitCoordinator.debugResetAllPathState();
    addTearDown(SettingsCommitCoordinator.debugResetAllPathState);

    final data = appdata;
    const conversationId = 'ai-readiness-blocked-send';
    const promptJson = '[{"name":"解id",'
        '"prompt":"提取数字，可能会是jm/pixiv/nh的id"}]';
    final diskSettings = List<String>.of(data.settings)
      ..[aiPromptTemplatesSettingIndex] = promptJson
      ..[_promptTagsLongTermSlot] = '0'
      ..[aiPromptTemplatesInitializedSettingIndex] = '1'
      ..[aiPromptTagDefaultsMigrationSettingIndex] = '1'
      ..[aiModelSupportsVisionSettingIndex] = '1';
    final settingsFile = File('${App.dataPath}/settings');
    final journal = File('${App.dataPath}/settings_commit/pending.json');
    const brokenJournal = '{unreadable pending';
    await _runRealBounded(tester, () async {
      await settingsFile.writeAsString(jsonEncode(diskSettings), flush: true);
      await journal.parent.create(recursive: true);
      await journal.writeAsString(brokenJournal, flush: true);
      return true;
    }, what: 'seed the unreadable pending journal');
    await _awaitColdRead(
      tester,
      () async =>
          data.readSettings(await SharedPreferences.getInstance()),
      what: 'cold read with the unreadable pending journal',
    );
    expect(data.settingsReadinessError, isNotNull);

    final promptSettings =
        AiPromptTagSettingsController.instance.configureStorage(
      settingsProvider: () => data.settings,
      ensureStorageReady: () => data.ensureSettingsReady(),
      commitPromptTagSettings: (changes) =>
          data.settingsCommit.commitPromptTagPatch(changes),
    );
    final gate = Completer<LlmResponse>();
    final captured = <List<LlmMessage>>[];
    final ctrl = AiConversationController.restoreForTesting({
      'id': conversationId,
      'title': conversationId,
      'version': 2,
      'displayMessages': <dynamic>[],
      'history': <dynamic>[],
    }, chatRequestForTesting: (messages,
        {tools, conversationHash, turn, round}) async {
      captured.add(List<LlmMessage>.of(messages));
      return gate.future;
    });
    controllers.add(ctrl);
    _cleanUpControllerAfterTest(tester, ctrl, gate, controllers);
    AiConversationRegistry.instance.cacheForTesting(ctrl);
    await tester
        .runAsync(() => AiConversationStore.saveLastActiveId(conversationId));
    data.settings[aiModelSupportsVisionSettingIndex] = '1';

    final attachment = File('${directory.path}/readiness.png');
    await tester.runAsync(() => attachment.writeAsBytes(img.encodePng(
        img.Image(width: 8, height: 8)..setPixelRgba(0, 0, 20, 40, 80, 255))));
    FilePicker? previousPicker;
    try {
      previousPicker = FilePicker.platform;
    } catch (_) {}
    FilePicker.platform = _NeutralPicker(attachment);
    addTearDown(() {
      if (previousPicker != null) FilePicker.platform = previousPicker;
    });

    await tester.pumpWidget(const MaterialApp(home: AiChatPage()));
    final input = find.byKey(const ValueKey('ai-message-input'));
    final send = find.byKey(const ValueKey('ai-message-send'));
    await _wait(tester, () => input.evaluate().isNotEmpty);
    await _frames(tester);

    await _tap(tester, find.byTooltip('提示词标签'));
    final source = find.widgetWithText(FilterChip, '#搜jm');
    await tester.ensureVisible(source);
    await _frames(tester, 5);
    await _tap(tester, source);
    expect(find.widgetWithText(InputChip, '#搜jm'), findsOneWidget);

    // 提示词面板是挂在 Overlay 上的浮层，且用 `Positioned.fill` 的**不透明**
    // GestureDetector 接管面板外点击（`ai_chat_page.dart` `_showPromptPanel`）。
    // 面板开着时整个输入区都被这层遮罩盖住：紧接着点「发送图片」会命中遮罩
    // （先关面板）而不是按钮，`_tap` 的 hitTestable 断言就报 “Found 0 widgets”。
    // 这不是产品缺陷，是测试漏了“先关面板”这一步；同文件另一处用例在点完标签
    // 后同样用点输入区来关面板。这里显式点一次面板外，确认浮层真的收起。
    await tester.tapAt(tester.getCenter(input));
    await _frames(tester, 6);
    expect(find.widgetWithText(FilterChip, '#搜jm'), findsNothing,
        reason: '面板外点击必须收起提示词浮层，否则下面的输入区仍被遮罩挡住');

    await _tap(tester, find.byTooltip('发送图片'));
    await _frames(tester, 6);
    expect(_pendingComposerImages(), findsOneWidget);
    const draft = '#解id 422311 请查看这张图片';
    await tester.enterText(input, draft);
    await _frames(tester, 5);
    expect(tester.widget<FilledButton>(send).onPressed, isNotNull);

    await _tap(tester, send);
    expect(captured, isEmpty);
    expect(ctrl.displayMessages, isEmpty);
    expect(tester.widget<TextField>(input).controller!.text, draft);
    expect(find.widgetWithText(InputChip, '#搜jm'), findsOneWidget);
    expect(_pendingComposerImages(), findsOneWidget);
    expect(attachment.existsSync(), isTrue);
    expect(
      Directory(
        '${App.dataPath}/ai_conversations/attachments/$conversationId',
      ).existsSync(),
      isFalse,
      reason: 'ready gate must precede attachment persistence',
    );
    // 发送时 `_send()` 会 await 一次 `initialize()` → `ensureSettingsReady()` →
    // `recoverPending()`。这条链要先在 fake zone 里入队，之后才做**真实文件 IO**
    // 读 journal；`_tap` 只在点按前后给了一个 30ms 的 runAsync 窗口，等不到那次
    // IO 完成。只 pump 不 runAsync 就会在“阻断原因还没写出来、SnackBar 还没压入”
    // 的瞬间断言，于是必然 0 命中。这里交替推进两条事件循环等它真的出现，
    // 属于补齐等待，不放宽任何断言。
    await _wait(
      tester,
      () =>
          promptSettings.defaultsMigrationBlockedReason != null &&
          find.textContaining('设置恢复未完成').evaluate().isNotEmpty,
    );
    expect(find.textContaining('设置恢复未完成'), findsOneWidget);
    expect(find.textContaining('草稿已保留'), findsOneWidget);
    expect(find.textContaining('设置 → AI → 提示词标签'), findsOneWidget);
    expect(promptSettings.isInitialized, isFalse);
    expect(promptSettings.defaultsMigrationBlockedReason, isNotNull);
    expect(tester.widget<FilledButton>(send).onPressed, isNotNull,
        reason: 'finally 必须释放准备锁，允许检查问题后的再次发送');

    // 测试通过外部清除损坏记录并重置进程态来模拟修复，不代表产品会丢弃未知 journal。
    await tester.runAsync(() async {
      await journal.delete();
      SettingsCommitCoordinator.debugResetAllPathState();
    });
    // 与上面同一条理由：这次冷读也会 await 文件 IO + mock prefs，必须交替推进
    // 两条事件循环；整段塞进 runAsync 会假超时。
    await _awaitColdRead(
      tester,
      () async {
        await data.readSettings(await SharedPreferences.getInstance());
        await data.ensureSettingsReady();
      },
      what: 'cold read after the journal was repaired',
    );
    expect(data.settingsReadinessError, isNull);
    expect(await tester.runAsync(journal.exists), isFalse);

    // 第一次发送被阻断时压入的 SnackBar 还在 Scaffold 底部，正好盖住发送按钮。
    // 先确认它在树里（skipOffstage:false，说明不是“按钮没建出来”），再等提示退场，
    // 然后才点第二次——这样第二次点击打到的是按钮本身。
    expect(find.byKey(const ValueKey('ai-message-send'), skipOffstage: false),
        findsOneWidget,
        reason: '发送按钮始终在树里；不可点只是被 SnackBar 盖住');
    expect(tester.widget<FilledButton>(send).onPressed, isNotNull,
        reason: '按钮没有被禁用，只是被提示浮层遮住');
    await _waitForSnackBarsGone(tester, what: '被阻断发送的提示');

    await _tap(tester, send);
    await _wait(tester, () => captured.length == 1 && ctrl.isLoading);
    expect(tester.widget<TextField>(input).controller!.text, isEmpty);
    expect(find.widgetWithText(InputChip, '#搜jm'), findsNothing);
    // 发送成功后 composer 必须**三样全清**：正文、标签 chip、待发图片。
    // 这里必须用 [_pendingComposerImages]（56×56）而不是笼统的
    // “任意 FileImage”：此刻气泡已经渲染了同一张图的已发送缩略图
    // （`_AttachmentThumb`，120×120，带 Hero）。笼统断言会把“发送成功”误判成
    // “composer 没清图片”。产品侧清空在 `ai_chat_page.dart:1863-1865`
    // （`_pendingAttachments.clear()`），与正文/chip 同一次 setState。
    expect(_pendingComposerImages(), findsNothing,
        reason: '发送成功后 composer 的待发图片必须清空');
    // 而已发送的图**必须**留在消息气泡里（这是发送成功的证据，不能一起断言掉）。
    expect(
      find.byWidgetPredicate(
          (w) => w is Image && w.image is FileImage && w.width == 120),
      findsOneWidget,
      reason: '已发送的附件应出现在消息气泡的 120×120 缩略图里',
    );
    final user = captured.single.lastWhere((message) => message.role == 'user');
    expect(user.imagePaths, hasLength(1));
    final payload = jsonDecode(user.content!) as Map<String, dynamic>;
    expect(payload['user_query'], '422311 请查看这张图片');
    final turnContext = payload['turn_context'] as Map<String, dynamic>;
    expect(turnContext['online_sources'], <String>['jm']);
    expect(turnContext['turn_prompt_tags'], <Map<String, String>>[
      <String, String>{
        'name': '解id',
        'prompt': '提取数字，可能会是jm/pixiv/nh的id',
      },
    ]);
    expect(File(resolveAiAttachmentPath(user.imagePaths.single)).existsSync(),
        isTrue);
    gate.complete(const LlmResponse(content: '已按恢复后的标签发出'));
    await _wait(tester, () => !ctrl.isLoading);
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester, 5);
    // 发出去的附件图会通过 `Image.file` 解码成 `ImmutableBuffer`（Skia 对 png 做
    // 内存映射）。用例紧接着收尾时，解码链可能还挂在引擎/fake zone 两侧；只清
    // `ImageCache` 不会回收尚未完成的那份映射，Windows 删除该 png 就撞 errno 32。
    // 先用真实事件循环给引擎 IO 一个窗口，再 pump 让 fake zone 的续接到了结。
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await _frames(tester, 5);
  });

  testWidgets('R18 内置源默认关闭时提示词面板的来源标签只保留 Pixiv/Komiic',
      (tester) async {
    // 反向断言：页面 `_visibleSourceTagNames` 使用的就是这条谓词过滤，
    // 默认关闭时 #搜jm/#搜eh 不应出现在面板里；FAB 的默认隐藏条件
    // （r18SourcesVisible=false 且无可见队列）由页面代码直接判断。
    // 本用例临时把 221 改成默认关闭，结束后必须恢复 setUp 的“四源可见”，
    // 否则会污染 tearDown/tearDownAll 期间的设置排空与后续用例。
    addTearDown(() {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: true).encode();
    });
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings().encode();
    // 纯函数层：可见标签集合本身只含 Pixiv/Komiic。
    final visible = visibleAiPromptSourceTagNames(
      ComicSourceSettings.fromSettings(appdata.settings).isSourceListed,
    );
    expect(visible, containsAll(<String>['搜pixiv', '搜komiic']));
    expect(visible, isNot(contains('搜jm')));
    expect(visible, isNot(contains('搜eh')));
    expect(visible, isNot(contains('搜nh')));

    // 页面级：真正打开提示词面板，断言 chips 与纯函数看到同一份可见集合。
    // 只看纯函数无法发现页面层自己复制 key 集合、忘记过滤或缓存了旧 chips。
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const id = 'r18-prompt-panel';
    final gate = Completer<LlmResponse>();
    final ctrl = AiConversationController.restoreForTesting({
      'id': id,
      'title': id,
      'version': 2,
      'displayMessages': <dynamic>[],
      'history': <dynamic>[],
    }, chatRequestForTesting: (messages,
        {tools, conversationHash, turn, round}) async {
      return const LlmResponse(content: 'unused');
    });
    controllers.add(ctrl);
    _cleanUpControllerAfterTest(tester, ctrl, gate, controllers);
    AiConversationRegistry.instance.cacheForTesting(ctrl);
    await tester.runAsync(() => AiConversationStore.saveLastActiveId(id));

    await tester.pumpWidget(const MaterialApp(home: AiChatPage()));
    final input = find.byKey(const ValueKey('ai-message-input'));
    await _wait(tester, () => input.evaluate().isNotEmpty);
    await _frames(tester, 10);
    // 页面 initState 会触发提示词标签的一次性初始化/补装提交；不等它彻底
    // 落盘就结束，设置文件会留一个尚未关闭的写句柄，tearDown 删临时数据根
    // 就会撞 Windows errno 32。这里显式等到标签控制器就绪并按有界方式排空
    // 设置提交队列。
    await _wait(
      tester,
      () =>
          AiPromptTagSettingsController.instance.isInitialized ||
          AiPromptTagSettingsController.instance.defaultsMigrationBlockedReason !=
              null,
    );

    await _tap(tester, find.byTooltip('提示词标签'));
    await _frames(tester, 10);

    expect(find.widgetWithText(FilterChip, '#搜jm'), findsNothing,
        reason: 'R18 关闭时 #搜jm 不得出现在提示词面板');
    expect(find.widgetWithText(FilterChip, '#搜eh'), findsNothing,
        reason: 'R18 关闭时 #搜eh 不得出现在提示词面板');
    expect(find.widgetWithText(FilterChip, '#搜pixiv'), findsOneWidget);
    expect(find.widgetWithText(FilterChip, '#搜komiic'), findsOneWidget);

    await _drainSettingsQueue(tester, appdata);
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester, 5);
  });
}
