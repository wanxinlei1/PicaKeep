import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/favorite_fill_glyph.dart';
import 'package:picakeep/components/operation_feedback.dart';

void main() {
  testWidgets('root overlay operation feedback does not block page taps',
      (tester) async {
    late BuildContext context;
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(builder: (value) {
          context = value;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => taps++,
            child: const SizedBox.expand(),
          );
        }),
      ),
    ));
    final ticket = beginOperationFeedback(
      context,
      '正在准备下载…',
      kind: OperationFeedbackKind.download,
      rootOverlay: true,
    );
    await tester.pump();
    await tester.tap(find.text('正在准备下载…'));
    expect(taps, 1);
    ticket.cancel();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'accepted operations settle independently and navigation invalidates',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const Scaffold(body: SizedBox());
    })));
    final tickets = List.generate(
        5,
        (i) => beginOperationFeedback(context, '等待 $i',
            kind: OperationFeedbackKind.download));
    await tester.pump();
    expect(find.text('另有 2 项操作'), findsOneWidget);
    tickets[4].finish('已在下载队列中', status: OperationFeedbackStatus.existing);
    tickets[3].finish('部分收藏夹失败', status: OperationFeedbackStatus.partial);
    await tester.pump();
    expect(find.text('部分收藏夹失败'), findsOneWidget);
    expect(tickets[0].isCurrent, isTrue);
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('新页'))));
    await tester.pump(const Duration(milliseconds: 150));
    tickets[0].finish('旧结果');
    await tester.pumpAndSettle();
    expect(find.text('旧结果'), findsNothing);
    expect(tickets[0].isCurrent, isFalse);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('identity invalidation and cancel never publish success',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const Scaffold();
    })));
    var current = true;
    final ticket = beginOperationFeedback(context, '正在收藏',
        identityIsCurrent: () => current);
    current = false;
    ticket.finish('不应成功');
    await tester.pump();
    expect(find.text('不应成功'), findsNothing);
    final cancelled = beginOperationFeedback(context, '等待取消');
    cancelled.cancel();
    cancelled.finish('假成功');
    await tester.pump();
    expect(find.text('假成功'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('update 只原地改等待中文案：不结算、不排保留计时；cancel 后忽略（120 号 S2 收尾）',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const Scaffold();
    })));
    final ticket = beginOperationFeedback(context, '正在获取作品信息…（0/2）',
        kind: OperationFeedbackKind.localFavorite);
    await tester.pump();
    expect(find.text('正在获取作品信息…（0/2）'), findsOneWidget);

    ticket.update('正在获取作品信息…（1/2）');
    await tester.pump();
    expect(find.text('正在获取作品信息…（0/2）'), findsNothing);
    expect(find.text('正在获取作品信息…（1/2）'), findsOneWidget);

    // 等待态不排保留计时：10s 后仍在（进度提示要一直显示到 enrich 结束）。
    await tester.pump(const Duration(seconds: 10));
    expect(find.text('正在获取作品信息…（1/2）'), findsOneWidget);

    ticket.cancel();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.textContaining('正在获取作品信息'), findsNothing);
    // 已 cancel（settled）后 update 必须被忽略，不得复活已关闭的提示。
    ticket.update('不应再显示');
    await tester.pump();
    expect(find.text('不应再显示'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('120 终审 should-3：等待态原地 update 只换文案、不重播缩放脉冲；进入终态仍重播',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const Scaffold();
    })));
    final ticket = beginOperationFeedback(context, '正在获取作品信息…（0/2）',
        kind: OperationFeedbackKind.localFavorite);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('正在获取作品信息…（0/2）'), findsOneWidget);
    expect(_completionScale(tester), 1.0,
        reason: '等待态首帧静止（不进入完成脉冲）');

    ticket.update('正在获取作品信息…（1/2）');
    await tester.pump();
    await tester.pump(favoriteFillDuration * .5);
    expect(find.text('正在获取作品信息…（1/2）'), findsOneWidget);
    expect(find.text('正在获取作品信息…（0/2）'), findsNothing);
    expect(_completionScale(tester), 1.0,
        reason: '等待态原地改文案只换字，不播 160ms 完成缩放脉冲');

    // waiting → 终态仍按既有语义重播一次完成脉冲（排除的只是等待态原地更新）。
    ticket.finish('已添加到本地收藏');
    await tester.pump();
    await tester.pump(favoriteFillDuration * .5);
    expect(_completionScale(tester), greaterThan(1.0),
        reason: '等待态进入终态仍重播一次完成脉冲');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('capsule fades and slides in over 180ms instead of popping',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const Scaffold();
    })));
    showOperationFeedback(context, '已添加到本地收藏',
        kind: OperationFeedbackKind.localFavorite);

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    final mid = _entranceOpacity(tester);
    expect(mid, greaterThan(0.0));
    expect(mid, lessThan(1.0));
    // The exit side must be untouched while the entrance is still running.
    expect(_exitOpacity(tester), 1.0);
    expect(_exitSizeFactor(tester), 1.0);

    await tester.pump(const Duration(milliseconds: 90));
    expect(find.text('已添加到本地收藏'), findsOneWidget);
    expect(_entranceOpacity(tester), 1.0);
    await tester.pumpWidget(const SizedBox());
  });

  // 045 第八轮回归：胶囊阴影外溢，祖先链上不能有任何矩形裁剪，
  // 否则阴影会被裁出方角（此前 SizeTransition 自带的 ClipRect 就是元凶）。
  testWidgets('capsule shadow is not clipped by any ancestor', (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const Scaffold();
    })));
    showOperationFeedback(context, '已添加到本地收藏',
        kind: OperationFeedbackKind.localFavorite);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    final decorated = find.ancestor(
        of: find.text('已添加到本地收藏'),
        matching: find.byWidgetPredicate((w) =>
            w is DecoratedBox &&
            w.decoration is ShapeDecoration &&
            ((w.decoration as ShapeDecoration).shadows?.isNotEmpty ?? false)));
    expect(decorated, findsOneWidget);
    expect(find.ancestor(of: decorated, matching: find.byType(ClipRect)),
        findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('retention expiry plays the exit before the entry disappears',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const Scaffold();
    })));
    showOperationFeedback(context, '已加入网络收藏');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    expect(find.text('已加入网络收藏'), findsOneWidget);

    // Retention for a plain success is 2s: the entry is still fully settled
    // one frame before it, and must not vanish on expiry alone.
    await tester.pump(const Duration(milliseconds: 1980));
    expect(find.text('已加入网络收藏'), findsOneWidget);
    expect(_exitOpacity(tester), 1.0);

    // The exit then runs for 240ms, so land partway through it: the entry must
    // still be on screen, but with its opacity and width already collapsing.
    // Asserting both pins the transition without locking in exact pixels.
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 24));
    expect(find.text('已加入网络收藏'), findsOneWidget);
    final midExit = _exitOpacity(tester);
    expect(midExit, lessThan(0.95));
    expect(midExit, greaterThan(0.05));
    expect(_exitSizeFactor(tester), lessThan(0.95));

    // ... and it is gone once the full 240ms has elapsed.
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.text('已加入网络收藏'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('reduced motion skips every transition', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const Scaffold();
    })));
    showOperationFeedback(context, '已添加到本地收藏',
        kind: OperationFeedbackKind.localFavorite);

    // A single frame is enough: the entrance must already be fully settled.
    await tester.pump();
    expect(_entranceOpacity(tester), 1.0);
    expect(find.text('已添加到本地收藏'), findsOneWidget);

    // ... and the exit removes the entry without waiting out 240ms.
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('已添加到本地收藏'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('disposing mid-exit releases the controllers without throwing',
      (tester) async {
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      context = c;
      return const Scaffold();
    })));
    showOperationFeedback(context, '已加入网络收藏');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));

    // Enter the exit window, then tear the whole tree down inside it. A
    // leaked Ticker or a controller disposed by the wrong owner surfaces here.
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('已加入网络收藏'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A23 轻提示配色跟随主题模式
  // ───────────────────────────────────────────────────────────────────────────

  group('A23 轻提示配色跟随主题模式', () {
    /// 每个用例先 pump 一棵带 theme/darkTheme 的树，再走真实入口
    /// `showOperationFeedback` 触发胶囊。颜色断言取的是**胶囊自己的** Material：
    /// MaterialApp 与 Scaffold 自身也是 Material，按类型直接取会拿错节点，
    /// 必须用 `find.ancestor(of: 文案)` 再取最近的祖先（`.first`）。
    Future<ColorScheme> pumpCapsule(
      WidgetTester tester,
      ThemeMode mode, {
      OperationFeedbackStatus status = OperationFeedbackStatus.success,
    }) async {
      late BuildContext context;
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(
            colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
            useMaterial3: true),
        darkTheme: ThemeData(
            colorScheme: ColorScheme.fromSeed(
                seedColor: Colors.blue, brightness: Brightness.dark),
            useMaterial3: true),
        themeMode: mode,
        home: Builder(builder: (c) {
          context = c;
          return const Scaffold(body: SizedBox());
        }),
      ));
      showOperationFeedback(context, '已收藏搜索词',
          kind: OperationFeedbackKind.tag, status: status);
      await tester.pump();
      // 走完 180ms 入场，避免在 transform 中途取节点。
      await tester.pump(const Duration(milliseconds: 200));
      return Theme.of(context).colorScheme;
    }

    Material capsuleMaterial(WidgetTester tester) =>
        tester.widget<Material>(find
            .ancestor(of: find.text('已收藏搜索词'), matching: find.byType(Material))
            .first);

    /// 该组件用全局 `_hosts`，不清宿主会串到下一个用例。
    Future<void> disposeCapsule(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets('浅色模式胶囊底色是纯白，不是反色深灰', (tester) async {
      final scheme = await pumpCapsule(tester, ThemeMode.light);
      final capsule = capsuleMaterial(tester);

      expect(scheme.surfaceContainerLowest, const Color(0xFFFFFFFF),
          reason: '前提：当前 Flutter 版本的浅色 surfaceContainerLowest 就是纯白');
      expect(capsule.color, const Color(0xFFFFFFFF),
          reason: '用户诉求「想要白色的时候是白色」：浅色下必须是纯白');
      expect(capsule.color, scheme.surfaceContainerLowest);
      expect(capsule.color, isNot(scheme.inverseSurface),
          reason: 'inverseSurface 在浅色下是深灰，正是本次要修掉的反色语义');
      await disposeCapsule(tester);
    });

    testWidgets('浅色模式文字与图标取 onSurface，不再取 onInverseSurface', (tester) async {
      final scheme = await pumpCapsule(tester, ThemeMode.light);

      final label = tester.widget<Text>(find.text('已收藏搜索词'));
      expect(label.style?.color, scheme.onSurface);
      expect(label.style?.color, isNot(scheme.onInverseSurface));

      // kind: tag 的成功态图标是 label_outline。
      final icon = tester.widget<Icon>(find.byIcon(Icons.label_outline).first);
      expect(icon.color, scheme.onSurface);
      await disposeCapsule(tester);
    });

    testWidgets('深色模式胶囊底色是 surfaceContainerHigh，不再是近白反色', (tester) async {
      final scheme = await pumpCapsule(tester, ThemeMode.dark);
      final capsule = capsuleMaterial(tester);

      expect(capsule.color, scheme.surfaceContainerHigh);
      expect(capsule.color, isNot(scheme.inverseSurface),
          reason: 'inverseSurface 在深色下是近白，锁住「深色不许反成白」');
      expect(capsule.color!.computeLuminance(),
          greaterThan(scheme.surface.computeLuminance()),
          reason: '深色胶囊必须比页面底色亮，否则会沉进背景');

      final label = tester.widget<Text>(find.text('已收藏搜索词'));
      expect(label.style?.color, scheme.onSurface);
      await disposeCapsule(tester);
    });

    testWidgets('两种模式都带 1px outlineVariant 边框，且不做 elevation tint',
        (tester) async {
      for (final mode in <ThemeMode>[ThemeMode.light, ThemeMode.dark]) {
        final scheme = await pumpCapsule(tester, mode);
        final capsule = capsuleMaterial(tester);
        final shape = capsule.shape! as StadiumBorder;

        expect(shape.side.color, scheme.outlineVariant, reason: '$mode 边框色');
        expect(shape.side.width, 1.0, reason: '$mode 边框宽度');
        expect(capsule.surfaceTintColor, Colors.transparent,
            reason: '$mode 禁止 elevation tint 把纯白压灰');
        await disposeCapsule(tester);
      }
    });

    testWidgets('失败态仍取 errorContainer，两种模式都不跟着漂移', (tester) async {
      for (final mode in <ThemeMode>[ThemeMode.light, ThemeMode.dark]) {
        final scheme = await pumpCapsule(tester, mode,
            status: OperationFeedbackStatus.failed);

        expect(capsuleMaterial(tester).color, scheme.errorContainer,
            reason: '$mode 失败态底色');
        final label = tester.widget<Text>(find.text('已收藏搜索词'));
        expect(label.style?.color, scheme.onErrorContainer,
            reason: '$mode 失败态文字色');
        await disposeCapsule(tester);
      }
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A24 收藏图标填充动效（D 方案：收缩 → 过冲 → 圆环）
  // ───────────────────────────────────────────────────────────────────────────

  group('A24 收藏图标填充动效', () {
    late BuildContext context;

    Future<void> pumpHost(WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(
            colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
            useMaterial3: true),
        home: Builder(builder: (c) {
          context = c;
          return const Scaffold(body: SizedBox());
        }),
      ));
    }

    ({double fill, double iconScale, double ring}) motion(
            WidgetTester tester) =>
        tester.widget<FavoriteFillGlyph>(find.byType(FavoriteFillGlyph)).motion;

    Future<void> disposeAll(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets('收藏成功按 D 方案推进：fill 0→1，圆环走满', (tester) async {
      await pumpHost(tester);
      final ticket =
          beginOperationFeedback(context, '正在收藏', favoriteTarget: true);
      await tester.pump();
      // 等待态还没有图标对，仍走单图标（more_horiz）。
      expect(find.byType(FavoriteFillGlyph), findsNothing);

      ticket.finish('已加入网络收藏');
      await tester.pump();
      final start = motion(tester);
      expect(start.fill, 0, reason: '起步是空心');
      expect(start.iconScale, 1, reason: 't=0 尚未收缩');
      expect(start.ring, -1, reason: '收缩段不画圆环');

      // 相对时长取值：以后只改 `favoriteFillDuration` 就不用再动测试。
      await tester.pump(favoriteFillDuration * .6);
      final mid = motion(tester);
      expect(mid.fill, greaterThan(0));
      expect(mid.fill, lessThan(1));
      expect(mid.ring, greaterThanOrEqualTo(0));

      await tester.pump(favoriteFillDuration);
      final end = motion(tester);
      expect(end.fill, 1, reason: '末态实心');
      expect(end.ring, 1, reason: '圆环走满后完全透明');
      expect(end.iconScale, 1, reason: '回落到原始大小');
      await disposeAll(tester);
    });

    testWidgets('D 方案曲线节点与实验室一致：收缩段 0.7、过冲峰值 1.15', (tester) async {
      // 直接锁纯函数，避开假时钟 100ms 步进带来的落点漂移。
      // 注意 `shrinkEnd = .3` 是开区间：t == .3 已进入"过冲+填充"段。
      final shrink = favoriteFillMotion(.3 - 1e-9);
      expect(shrink.iconScale, moreOrLessEquals(.7, epsilon: 1e-6));
      expect(shrink.fill, 0);
      expect(shrink.ring, -1);

      final atShrinkEnd = favoriteFillMotion(.3);
      expect(atShrinkEnd.iconScale, moreOrLessEquals(.7, epsilon: 1e-9));
      expect(atShrinkEnd.ring, 0, reason: '圆环从 0 开始长');

      final overshoot = favoriteFillMotion(.3 + .7 * .6);
      expect(overshoot.iconScale, moreOrLessEquals(1.15, epsilon: 1e-9));

      final settled = favoriteFillMotion(1);
      expect(settled.iconScale, 1);
      expect(settled.fill, 1);
      expect(settled.ring, 1);
      expect(favoriteFillMotion(0).fill, 0);
      expect(favoriteFillMotion(0).ring, -1);
    });

    testWidgets('圆环尺寸 = 8 + 24 × 进度，末帧 32', (tester) async {
      await pumpHost(tester);
      final ticket =
          beginOperationFeedback(context, '正在收藏', favoriteTarget: true);
      await tester.pump();
      ticket.finish('已加入网络收藏');
      await tester.pump();
      await tester.pump(favoriteFillDuration * 1.2);

      final ring = motion(tester).ring;
      expect(ring, 1);
      final ringBox = tester.widget<Container>(find
          .descendant(
              of: find.byType(FavoriteFillGlyph),
              matching: find.byType(Container))
          .first);
      expect(ringBox.constraints?.maxWidth, 8 + 24 * ring);
      expect(ringBox.constraints?.maxWidth, 32);
      await disposeAll(tester);
    });

    testWidgets('取消收藏只淡出：不出圆环、不缩放', (tester) async {
      await pumpHost(tester);
      final ticket =
          beginOperationFeedback(context, '正在取消收藏', favoriteTarget: false);
      await tester.pump();
      ticket.finish('已取消网络收藏');
      await tester.pump();

      final start = motion(tester);
      expect(start.fill, 1, reason: '取消前是实心');
      expect(start.ring, -1, reason: '取消不该有庆祝感');
      expect(start.iconScale, 1);

      await tester.pump(favoriteFillDuration * .6);
      final mid = motion(tester);
      expect(mid.fill, greaterThan(0));
      expect(mid.fill, lessThan(1));
      expect(mid.ring, -1);
      expect(mid.iconScale, 1, reason: '取消收藏不做收缩/过冲');

      // 圆环层根本不存在。
      expect(
          find.descendant(
              of: find.byType(FavoriteFillGlyph),
              matching: find.byType(Container)),
          findsNothing);
      await disposeAll(tester);
    });

    testWidgets('非收藏 kind 仍走单图标，老路径零变化', (tester) async {
      await pumpHost(tester);
      showOperationFeedback(context, '已复制', kind: OperationFeedbackKind.tag);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(FavoriteFillGlyph), findsNothing);
      expect(find.byIcon(Icons.label_outline), findsOneWidget);
      await disposeAll(tester);
    });

    testWidgets('existing + 已收藏方向直接显示实心书签且不播', (tester) async {
      await pumpHost(tester);
      showOperationFeedback(context, '此作品已收藏',
          status: OperationFeedbackStatus.existing, favoriteTarget: true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // 静态实心书签走单图标，不进动效路径——existing 不该有庆祝感。
      expect(find.byType(FavoriteFillGlyph), findsNothing);
      expect(find.byIcon(Icons.bookmark), findsOneWidget);
      await disposeAll(tester);
    });

    testWidgets('existing 但未声明方向时仍走信息图标（「当前未收藏」不得显示实心）', (tester) async {
      await pumpHost(tester);
      // 真实调用点：base_online_comic_page 的「当前未收藏，无需取消」。
      showOperationFeedback(context, '当前未收藏，无需取消',
          status: OperationFeedbackStatus.existing);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(FavoriteFillGlyph), findsNothing);
      expect(find.byIcon(Icons.info_outline), findsOneWidget);
      expect(find.byIcon(Icons.bookmark), findsNothing);
      await disposeAll(tester);
    });

    testWidgets('一次性提示（begin+finish 同步）带方向时首帧起播', (tester) async {
      await pumpHost(tester);
      // 生产上五源「已加入网络收藏」走的就是这条：同步 begin+finish，
      // 胶囊首次挂载时已是终态，只能靠 042 的首帧主动起播。
      showOperationFeedback(context, '已加入网络收藏', favoriteTarget: true);
      await tester.pump();

      expect(find.byType(FavoriteFillGlyph), findsOneWidget);
      final start = motion(tester);
      expect(start.fill, lessThan(.5), reason: '首帧应从头开始，而不是直接实心');
      expect(start.ring, lessThan(0), reason: '收缩段不画圆环');

      await tester.pump(favoriteFillDuration * 1.2);
      final end = motion(tester);
      expect(end.fill, 1);
      expect(end.ring, 1);
      await disposeAll(tester);
    });

    testWidgets('一次性取消收藏提示只淡出，没有圆环', (tester) async {
      await pumpHost(tester);
      showOperationFeedback(context, '已取消网络收藏', favoriteTarget: false);
      await tester.pump();

      expect(motion(tester).fill, 1, reason: '从实心开始淡出');
      expect(motion(tester).ring, -1);

      await tester.pump(favoriteFillDuration * .6);
      final mid = motion(tester);
      expect(mid.fill, lessThan(1));
      expect(mid.fill, greaterThan(0));
      expect(mid.ring, -1, reason: '取消不该有庆祝感');

      await tester.pump(favoriteFillDuration);
      expect(motion(tester).fill, 0);
      await disposeAll(tester);
    });

    testWidgets('减少动态下一次性提示直接呈现终态、不播', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await pumpHost(tester);
      showOperationFeedback(context, '已加入网络收藏', favoriteTarget: true);
      await tester.pump();

      expect(motion(tester).fill, 1, reason: '无过渡，直接实心');
      await disposeAll(tester);
    });

    testWidgets('本地收藏用珊瑚橙、在线收藏用玫红，图标配对正确', (tester) async {
      await pumpHost(tester);
      showOperationFeedback(context, '已添加到本地收藏',
          kind: OperationFeedbackKind.localFavorite, favoriteTarget: true);
      await tester.pump();
      var glyph =
          tester.widget<FavoriteFillGlyph>(find.byType(FavoriteFillGlyph));
      expect(localFavoriteFillColor, const Color(0xFFFF7043));
      expect(glyph.fillColor, localFavoriteFillColor);
      expect(glyph.emptyIcon, Icons.folder_outlined);
      expect(glyph.filledIcon, Icons.folder);
      await disposeAll(tester);

      // disposeAll 已经拆掉整棵树，必须重新建树拿新的 context。
      await pumpHost(tester);
      showOperationFeedback(context, '已加入网络收藏', favoriteTarget: true);
      await tester.pump();
      glyph = tester.widget<FavoriteFillGlyph>(find.byType(FavoriteFillGlyph));
      expect(favoriteFillColor, const Color(0xFFFF3B5C));
      expect(glyph.fillColor, favoriteFillColor);
      expect(glyph.emptyIcon, Icons.bookmark_border);
      expect(glyph.filledIcon, Icons.bookmark);
      await disposeAll(tester);
    });
  });
}

/// Opacity of the capsule's entrance fade.
///
/// `find.byType(FadeTransition)` also matches framework-internal fades, so the
/// capsule's own nodes carry keys and are looked up by key instead.
double _entranceOpacity(WidgetTester tester) =>
    _fade(tester, const ValueKey('operation-feedback-entrance-opacity'));

/// Opacity of the capsule's exit fade (1.0 until the exit starts).
double _exitOpacity(WidgetTester tester) =>
    _fade(tester, const ValueKey('operation-feedback-exit-opacity'));

double _fade(WidgetTester tester, Key key) {
  final finder = find.byKey(key);
  expect(finder, findsOneWidget);
  return tester.widget<FadeTransition>(finder).opacity.value;
}

double _exitSizeFactor(WidgetTester tester) {
  final finder = find.byKey(const ValueKey('operation-feedback-exit-size'));
  expect(finder, findsOneWidget);
  // 045 第八轮：退出收缩改为不裁剪的 Align(widthFactor:)。
  return tester.widget<Align>(finder).widthFactor!;
}

/// 胶囊完成脉冲的当前缩放（`operation-feedback-completion-scale`）。
///
/// 静止（等待态 / 脉冲未启动）为 1.0；收藏路径脉冲峰值为 1.05、老路径为 1.1。
double _completionScale(WidgetTester tester) {
  final finder =
      find.byKey(const ValueKey('operation-feedback-completion-scale'));
  expect(finder, findsOneWidget);
  return tester.widget<Transform>(finder).transform.getMaxScaleOnAxis();
}
