/// 「下载目录选择引导」页（71 号计划 §6.2 / §6.7 G 组）。
///
/// 覆盖点：
/// - G1：A 路径 5 步 / B 路径 6 步都能走完，完成时把路径交给注入的
///   `applyPath` 并 `Navigator.pop` 回调用方；
/// - G2：`initialStep: 4`（设置对话框入口）直接落在「怎么选」；
/// - G2b：`initialStep: 1`（70 号导入指引入口）落在「你的漫画现在在哪」；
/// - G4：首步系统返回先弹「退出引导？」确认，取消留在引导、确认才退出；
/// - G5：360dp + 1.8 倍字号不溢出。
///
/// 这里不注入真实写入：`applyPath` 是引导页给测试/上层流程的注入点，生产
/// 路径（`applyDownloadRootFromGuide` → 写 settings + 重开库）不在 widget
/// 测试里跑，由 N 组单独覆盖持久化阶段。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

const _openHostKey = ValueKey('guide-test-open');
const _nextKey = ValueKey('guide-next');
const _finishKey = ValueKey('guide-finish');
const _exitCancelKey = ValueKey('guide-exit-cancel');
const _exitConfirmKey = ValueKey('guide-exit-confirm');

const _whyTitle = '为什么必须选公共目录';
const _whereTitle = '你的漫画现在在哪';
const _migrateTitle = '让旧 app 自己迁移出来';
const _chooseWhereTitle = '选哪里：推荐公共目录';
const _howToChooseTitle = '怎么选：三种方式';
const _submitTitle = '提交：选择并应用';

/// 引导页外面套一个宿主页，用 push 进入（G1 断言完成后能 pop 回宿主）。
Widget _host({
  int initialStep = 0,
  void Function(String path)? applyPath,
  double textScale = 1,
}) {
  return MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
      ),
      child: child!,
    ),
    home: Scaffold(
      body: Center(
        child: Builder(
          builder: (pageContext) => ElevatedButton(
            key: _openHostKey,
            onPressed: () => Navigator.of(pageContext).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => DownloadDirectoryGuidePage(
                  initialStep: initialStep,
                  applyPath: applyPath,
                ),
              ),
            ),
            child: const Text('打开引导'),
          ),
        ),
      ),
    ),
  );
}

Future<void> _openGuide(
  WidgetTester tester, {
  int initialStep = 0,
  void Function(String path)? applyPath,
  double textScale = 1,
}) async {
  await tester.pumpWidget(
    _host(
      initialStep: initialStep,
      applyPath: applyPath,
      textScale: textScale,
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(_openHostKey));
  await tester.pumpAndSettle();
}

Future<void> _next(WidgetTester tester) async {
  await tester.tap(find.byKey(_nextKey));
  await tester.pumpAndSettle();
}

/// 点第 1 步的 A/B 选项卡片（内容区可滚动，先滚到可见再点）。
Future<void> _tapChoice(WidgetTester tester, String optionKey) async {
  final finder = find.byKey(ValueKey(optionKey));
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// 当前可见的步骤圆点数量（A 路径 5 个 / B 路径 6 个）。
int _dotCount(WidgetTester tester) {
  var count = 0;
  while (find.byKey(ValueKey('guide-step-dot-$count')).evaluate().isNotEmpty) {
    count++;
  }
  return count;
}

/// 让「媒体库隔离」状态里的真实文件存在性检查跑完。
///
/// `testWidgets` 的 fake async 区里真实 IO 不会自己完成，需要 runAsync 让出
/// 事件循环再 pump 回来。G 组不关心状态文案，只是避免测试尾留一个未完成的
/// setState 续体。
Future<void> _flushIo(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late String savedDownloadDir;

  setUp(() {
    savedDownloadDir = appdata.settings[22];
    // 第 5 步的输入框初值取自当前配置；给一个稳定的假路径便于断言。
    appdata.settings[22] = '/storage/emulated/0/PicaKeepGuideTest';
  });

  tearDown(() {
    appdata.settings[22] = savedDownloadDir;
  });

  testWidgets('G1 A 路径（漫画已在公共目录）：5 步走到提交，完成回调拿到路径并 pop 回宿主',
      (tester) async {
    String? applied;
    await _openGuide(tester, applyPath: (path) => applied = path);

    expect(find.text(_whyTitle), findsOneWidget);
    expect(find.byKey(const ValueKey('guide-back')), findsNothing,
        reason: '首步没有「返回」');
    expect(_dotCount(tester), 5, reason: 'A 路径可见步骤数为 5');

    await _next(tester);
    expect(find.text(_whereTitle), findsOneWidget);
    expect(find.byKey(const ValueKey('guide-back')), findsOneWidget);

    // 默认 A：下一步直接到「选哪里」，不会出现迁移步骤。
    await _next(tester);
    expect(find.text(_chooseWhereTitle), findsOneWidget);
    expect(find.text(_migrateTitle), findsNothing);

    await _next(tester);
    expect(find.text(_howToChooseTitle), findsOneWidget);

    await _next(tester);
    expect(find.text(_submitTitle), findsOneWidget);
    expect(find.byKey(_finishKey), findsOneWidget);
    await _flushIo(tester);

    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();

    expect(applied, '/storage/emulated/0/PicaKeepGuideTest',
        reason: '完成时应把填写的路径交给应用动作');
    expect(find.text(_submitTitle), findsNothing, reason: '成功后应关闭引导页');
    expect(find.byKey(_openHostKey), findsOneWidget, reason: '应回到宿主页');
    expect(tester.takeException(), isNull);
  });

  testWidgets('G1 B 路径（漫画还在旧 app 私有目录）：6 步，含迁移步骤，完成 pop',
      (tester) async {
    String? applied;
    await _openGuide(tester, applyPath: (path) => applied = path);

    await _next(tester);
    expect(find.text(_whereTitle), findsOneWidget);
    expect(_dotCount(tester), 5);

    await _tapChoice(tester, 'guide-path-b');
    expect(_dotCount(tester), 6, reason: '选 B 后多出「让旧 app 自己迁移出来」一步');
    await _next(tester);
    expect(find.text(_migrateTitle), findsOneWidget);
    // 只教「让旧 app 自己迁移」，并明确不教手动搬 / 禁止清数据重装。
    expect(find.textContaining('为什么不要手动搬'), findsOneWidget);
    expect(find.textContaining('清数据重装'), findsOneWidget);

    await _next(tester);
    expect(find.text(_chooseWhereTitle), findsOneWidget);
    await _next(tester);
    expect(find.text(_howToChooseTitle), findsOneWidget);
    await _next(tester);
    expect(find.text(_submitTitle), findsOneWidget);
    await _flushIo(tester);

    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();
    expect(applied, isNotNull);
    expect(find.byKey(_openHostKey), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('G2 initialStep: 4（设置对话框入口）直接落在「怎么选」', (tester) async {
    await _openGuide(tester, initialStep: 4);

    expect(find.text(_howToChooseTitle), findsOneWidget);
    expect(find.text(_whyTitle), findsNothing);
    expect(find.text(_chooseWhereTitle), findsNothing);
    // 「怎么选」在 A 路径里是第 4 个可见步（下标 3）。圆点外框含 3px 左右
    // margin：选中 18 + 6 = 24，未选中 6 + 6 = 12。
    expect(
      tester.getSize(find.byKey(const ValueKey('guide-step-dot-3'))).width,
      24,
      reason: '当前步的圆点应加宽高亮',
    );
    expect(
      tester.getSize(find.byKey(const ValueKey('guide-step-dot-2'))).width,
      12,
      reason: '非当前步的圆点保持细条',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('G2b initialStep: 1（70 号导入指引入口）落在「你的漫画现在在哪」',
      (tester) async {
    await _openGuide(tester, initialStep: 1);

    expect(find.text(_whereTitle), findsOneWidget);
    expect(find.text(_whyTitle), findsNothing);
    expect(find.byKey(const ValueKey('guide-path-a')), findsOneWidget);
    expect(find.byKey(const ValueKey('guide-path-b')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('G4 首步系统返回：先确认退出；取消留在引导，确认才 pop 回宿主',
      (tester) async {
    await _openGuide(tester);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('退出引导？'), findsOneWidget);

    await tester.tap(find.byKey(_exitCancelKey));
    await tester.pumpAndSettle();
    expect(find.text('退出引导？'), findsNothing);
    expect(find.text(_whyTitle), findsOneWidget, reason: '取消后留在引导页');

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_exitConfirmKey));
    await tester.pumpAndSettle();

    expect(find.text(_whyTitle), findsNothing);
    expect(find.byKey(_openHostKey), findsOneWidget, reason: '确认后关闭引导页');
    expect(tester.takeException(), isNull);
  });

  testWidgets('非首步系统返回只回上一步，不弹退出确认', (tester) async {
    await _openGuide(tester);
    await _next(tester);
    expect(find.text(_whereTitle), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('退出引导？'), findsNothing);
    expect(find.text(_whyTitle), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('G5 360dp + 1.8 倍字号：A/B 两条路径都能走且不溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    String? applied;
    await _openGuide(
      tester,
      textScale: 1.8,
      applyPath: (path) => applied = path,
    );
    expect(tester.takeException(), isNull);

    // 先走 A 路径，到第 2 步后切 B 再切回 A，确认动态步骤数不炸布局。
    await _next(tester);
    expect(tester.takeException(), isNull);
    await _tapChoice(tester, 'guide-path-b');
    expect(tester.takeException(), isNull);
    await _tapChoice(tester, 'guide-path-a');
    expect(tester.takeException(), isNull);

    await _next(tester);
    expect(find.text(_chooseWhereTitle), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _next(tester);
    expect(find.text(_howToChooseTitle), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _next(tester);
    expect(find.text(_submitTitle), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _flushIo(tester);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();
    expect(applied, isNotNull);
    expect(tester.takeException(), isNull);
  });
}
