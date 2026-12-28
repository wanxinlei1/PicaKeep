import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/smooth_migration_count.dart';

Widget _host(Widget child) => Directionality(
      textDirection: TextDirection.ltr,
      child: child,
    );

void main() {
  group('SmoothMigrationCountModel', () {
    test('initial state is exact and idle', () {
      final count = SmoothMigrationCountModel(
        initial: 17,
        initialTime: const Duration(milliseconds: 10),
      );

      expect(count.displayed, 17);
      expect(count.shown, 17);
      expect(count.isAnimating, isFalse);
    });

    test('increasing targets follow observed rate without crossing target', () {
      final count = SmoothMigrationCountModel(initial: 0);
      expect(count.setTarget(100, const Duration(milliseconds: 100)), isTrue);

      expect(count.advance(const Duration(milliseconds: 150)), isTrue);
      expect(count.displayed, 50);
      expect(count.displayed, lessThanOrEqualTo(count.target));

      count.setTarget(200, const Duration(milliseconds: 150));
      expect(count.advance(const Duration(milliseconds: 200)), isTrue);
      expect(count.displayed, 150);
      expect(count.displayed, lessThanOrEqualTo(count.target));
    });

    test('decreasing targets follow observed rate without crossing target', () {
      final count = SmoothMigrationCountModel(initial: 100);
      expect(count.setTarget(0, const Duration(milliseconds: 100)), isTrue);

      expect(count.advance(const Duration(milliseconds: 150)), isTrue);
      expect(count.displayed, 50);
      expect(count.displayed, greaterThanOrEqualTo(count.target));

      expect(count.advance(const Duration(milliseconds: 200)), isFalse);
      expect(count.displayed, 0);
      expect(count.isAnimating, isFalse);
    });

    test('target reversal settles immediately at the new truth', () {
      final count = SmoothMigrationCountModel(initial: 0);
      count.setTarget(100, const Duration(milliseconds: 100));
      count.advance(const Duration(milliseconds: 150));
      expect(count.displayed, 50);

      expect(count.setTarget(40, const Duration(milliseconds: 160)), isFalse);
      expect(count.displayed, 40);
      expect(count.isAnimating, isFalse);
    });

    test('immediate update settles and clears the current direction', () {
      final count = SmoothMigrationCountModel(initial: 10);
      count.setTarget(100, const Duration(milliseconds: 100));
      count.advance(const Duration(milliseconds: 150));

      expect(
        count.setTarget(
          25,
          const Duration(milliseconds: 160),
          immediate: true,
        ),
        isFalse,
      );
      expect(count.displayed, 25);
      expect(count.isAnimating, isFalse);
    });

    test('catches up to the last target and requests no more frames', () {
      final count = SmoothMigrationCountModel(initial: 0);
      count.setTarget(100, const Duration(milliseconds: 100));

      expect(count.advance(const Duration(milliseconds: 650)), isFalse);
      expect(count.displayed, 100);
      expect(count.isAnimating, isFalse);
    });

    test('large frame deltas remain clamped in both directions', () {
      final up = SmoothMigrationCountModel(initial: 0);
      up.setTarget(20, const Duration(milliseconds: 100));
      up.advance(const Duration(seconds: 5));
      expect(up.displayed, lessThanOrEqualTo(up.target));

      final down = SmoothMigrationCountModel(initial: 20);
      down.setTarget(0, const Duration(milliseconds: 100));
      down.advance(const Duration(seconds: 5));
      expect(down.displayed, greaterThanOrEqualTo(down.target));
    });
  });

  testWidgets('formats text and honors style and immediate updates',
      (tester) async {
    const style = TextStyle(fontSize: 18);
    await tester.pumpWidget(_host(const SmoothMigrationCountText(
      value: 10,
      formatter: _formatForTest,
      style: style,
    )));

    expect(find.text('count:10'), findsOneWidget);
    expect(tester.widget<Text>(find.text('count:10')).style, style);

    await tester.pumpWidget(_host(const SmoothMigrationCountText(
      value: 25,
      formatter: _formatForTest,
      style: style,
      immediate: true,
    )));
    expect(find.text('count:25'), findsOneWidget);
  });

  testWidgets(
      'ticker stops when caught up and is disposed without pending work',
      (tester) async {
    await tester.pumpWidget(_host(const SmoothMigrationCountText(value: 0)));
    await tester.pumpWidget(_host(const SmoothMigrationCountText(value: 100)));
    expect(tester.binding.transientCallbackCount, greaterThan(0));

    for (var i = 0; i < 60 && find.text('100').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('100'), findsOneWidget);
    expect(tester.binding.transientCallbackCount, 0);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('disposing an active counter cancels its ticker', (tester) async {
    await tester.pumpWidget(_host(const SmoothMigrationCountText(value: 0)));
    await tester.pumpWidget(_host(const SmoothMigrationCountText(value: 100)));
    expect(tester.binding.transientCallbackCount, greaterThan(0));

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
    expect(tester.binding.transientCallbackCount, 0);
  });
}

String _formatForTest(int value) => 'count:$value';
