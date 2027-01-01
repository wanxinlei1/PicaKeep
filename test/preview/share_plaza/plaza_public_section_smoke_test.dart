// 广场发现 · 公共分区 smoke：只显示「公共 / 半公共」清单，排除「仅自己」。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'models.dart';
import 'plaza_discovery.dart';
import 'preview.dart';

Finder _k(String value) => find.byKey(ValueKey<String>(value));

Future<void> _pumpApp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(const SharePlazaPreviewApp());
  await tester.pumpAndSettle();
}

void main() {
  test('公共分区筛选：全年龄 / R18 都只保留公共与半公共，不含仅自己', () {
    for (final ShareShelf shelf in ShareShelf.values) {
      final List<ShareList> lists = plazaListsForDiscovery(
        shelf,
        const PlazaDiscoveryFilter(section: PlazaSection.public),
      );
      expect(
        lists.map((ShareList l) => l.id).toList(),
        <String>[
          'rainy-rereads',
          'late-night-pages',
          'book-fair-eight',
          'goodbye-letters',
        ],
        reason: '$shelf 公共分区清单',
      );
      expect(
        lists.every((ShareList l) => l.permission.isCollaborative),
        isTrue,
      );
      expect(
        lists.any((ShareList l) => l.permission == ShareListPermission.public),
        isTrue,
      );
      expect(
        lists.any(
          (ShareList l) => l.permission == ShareListPermission.semiPublic,
        ),
        isTrue,
      );
      expect(
        lists.any((ShareList l) => l.permission == ShareListPermission.private),
        isFalse,
      );
    }
  });

  testWidgets('公共分区入口在分类后面；点按后只显示公共 / 半公共卡，排除仅自己', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    final Finder publicTab = _k('plaza-section-public');
    expect(publicTab, findsOneWidget);
    // 顺序：热门 / Comiket / 画师 / 分类 / 公共。
    final double categoryX = tester.getCenter(_k('plaza-section-category')).dx;
    final double publicX = tester.getCenter(publicTab).dx;
    expect(publicX, greaterThan(categoryX));

    await tester.tap(publicTab);
    await tester.pumpAndSettle();
    expect(_k('plaza-public-scope'), findsOneWidget);
    expect(find.text('公共 + 半公共'), findsOneWidget);
    // 公共 / 半公共卡出现；仅自己（after-work-light / city-corners）不出现。
    expect(_k('share-card-allAges-rainy-rereads'), findsOneWidget);
    expect(_k('share-card-allAges-late-night-pages'), findsOneWidget);
    expect(_k('share-card-allAges-after-work-light'), findsNothing);
    expect(_k('share-card-allAges-city-corners'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
