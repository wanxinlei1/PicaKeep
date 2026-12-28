import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_activity.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_spec.dart';
import 'package:picakeep/foundation/cover_motion/cover_ready_overlay.dart';
import 'package:picakeep/foundation/cover_motion/cover_ready_transition.dart';

/// 只用于身份比较的图片 provider；测试的图片层由 `imageBuilderWithSyncInfo`
/// 直接给出，不会真正解析 provider。
class _StubProvider extends ImageProvider<_StubProvider> {
  _StubProvider(this.id);

  final int id;

  @override
  Future<_StubProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<_StubProvider>(this);

  @override
  ImageStreamCompleter loadImage(
          _StubProvider key, ImageDecoderCallback decode) =>
      throw UnimplementedError('stub provider 不应被真正解析');
}

final _ready = ValueNotifier<bool>(true);

Widget _overlay({
  required int epoch,
  required Object scopeKey,
  required ImageProvider<Object> provider,
  int? overlayEpoch,
}) =>
    MaterialApp(
      home: Scaffold(
        body: CoverMotionCardActivity(
          readyAllowed: _ready,
          previouslySeen: false,
          presentationScopeKey: scopeKey,
          presentationEpoch: epoch,
          child: CoverMotionReadyOverlay(
            imageProvider: provider,
            presentationEpoch: overlayEpoch ?? epoch,
            imageBuilderWithSyncInfo: (context, onFirstFrame) {
              // 模拟同步命中解码缓存的首帧。
              onFirstFrame(true);
              return const ColoredBox(color: Color(0xFF00FF00));
            },
            contentIdentity: 'work-1',
            placeholder: const ColoredBox(color: Color(0xFF888888)),
            variant: LoadTransitionVariant.r1Fade,
            tuning: CoverReadyTuning.defaults,
            replayOnProviderChange: false,
            animateSynchronousFrame: false,
          ),
        ),
      ),
    );

double _opacity(WidgetTester tester) {
  final finder = find.descendant(
    of: find.byType(CoverMotionReadyOverlay),
    matching: find.byType(Opacity),
  );
  return tester.widget<Opacity>(finder.first).opacity;
}

void main() {
  testWidgets('刷新后图片层重建：首次挂载也重播 R1（presentationEpoch>0）', (tester) async {
    await tester.pumpWidget(
      _overlay(epoch: 1, scopeKey: 1, provider: _StubProvider(1)),
    );
    await tester.pump();
    expect(
      _opacity(tester),
      lessThan(1.0),
      reason: '刷新周期里重建的图片层不能因同步缓存帧直接终态，应重播 R1',
    );
    await tester.pumpAndSettle();
    expect(_opacity(tester), 1.0);
  });

  testWidgets('首次进入页面（epoch==0）同步缓存帧仍直接终态', (tester) async {
    await tester.pumpWidget(
      _overlay(epoch: 0, scopeKey: 0, provider: _StubProvider(2)),
    );
    await tester.pump();
    expect(_opacity(tester), 1.0);
  });

  testWidgets('已挂载图片层遇到展示周期变化：provider 变化也重播 R1', (tester) async {
    await tester.pumpWidget(
      _overlay(epoch: 0, scopeKey: 0, provider: _StubProvider(3)),
    );
    await tester.pump();
    expect(_opacity(tester), 1.0);

    await tester.pumpWidget(
      _overlay(epoch: 1, scopeKey: 1, provider: _StubProvider(4)),
    );
    await tester.pump();
    expect(
      _opacity(tester),
      lessThan(1.0),
      reason: 'provider 与展示周期同时变化时仍应重播 R1',
    );
    await tester.pumpAndSettle();
    expect(_opacity(tester), 1.0);
  });

  testWidgets('已显示的图片层在同 provider 下仅刷新周期变化也重播 R1', (tester) async {
    final provider = _StubProvider(5);
    await tester.pumpWidget(
      _overlay(epoch: 0, scopeKey: 0, provider: provider, overlayEpoch: 0),
    );
    await tester.pump();
    expect(_opacity(tester), 1.0);

    await tester.pumpWidget(
      _overlay(epoch: 0, scopeKey: 0, provider: provider, overlayEpoch: 1),
    );
    await tester.pump();
    expect(
      _opacity(tester),
      lessThan(1.0),
      reason: '刷新周期变化应让已显示的图片层重播 R1',
    );
    await tester.pumpAndSettle();
    expect(_opacity(tester), 1.0);
  });
}
