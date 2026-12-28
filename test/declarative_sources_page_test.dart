import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/declarative/definition.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/pages/settings/declarative_sources_page.dart';
import 'declarative_source_workflow_test.dart' show fixture;

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temporary;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    temporary = await Directory.systemTemp.createTemp('declarative_ui_');
    PathProviderPlatform.instance = _Paths(temporary.path);
    await App.init(dataPathOverride: p.join(temporary.path, 'app'));
    await DeclarativeSources.install(
        SourceDefinition.parse(jsonEncode(fixture())),
        provenance: 'local');
  });
  tearDownAll(() async {
    for (final runtime in DeclarativeSources.runtimes.values) {
      runtime.transport.close();
    }
    await OnlineDownloadManager.instance.persistQueue();
    await temporary.delete(recursive: true);
  });
  Future<void> drain(WidgetTester tester) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 20));
      if (find.byType(LinearProgressIndicator).evaluate().isEmpty) break;
    }
    await tester.pumpAndSettle();
  }

  testWidgets(
      'narrow definition editor cancels safely and update commits after permissions',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const MaterialApp(home: DeclarativeSourcesPage()));
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑定义并校验'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('取消'));
    await drain(tester);
    expect(
        DeclarativeSources.store.installed['custom_json']!.definition.revision,
        '1');
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑定义并校验'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(
        find.byType(TextField), jsonEncode(fixture()..['revision'] = '2'));
    await tester.tap(find.text('校验权限'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('确认更新'), findsOneWidget);
    expect(
        DeclarativeSources.runtimes['custom_json']!.definition.revision, '1');
    await tester.tap(find.text('确认更新'));
    await drain(tester);
    expect(
        DeclarativeSources.store.installed['custom_json']!.definition.revision,
        '2');
    expect(
        DeclarativeSources.runtimes['custom_json']!.definition.revision, '2');
    expect(tester.takeException(), isNull);
  });
  testWidgets(
      'installed source enable toggle is persisted and suppresses online availability',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(home: DeclarativeSourcesPage()));
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('停用在线入口'));
    await drain(tester);
    expect(ComicSource.find('custom_json')!.isEnabled, isFalse);
    expect(
        ComicSource.availableSources
            .where((source) => source.key == 'custom_json'),
        isEmpty);
    final prefs = await tester.runAsync(SharedPreferences.getInstance);
    expect(prefs!.getStringList('settings'), isNotNull);
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('启用在线入口'));
    await drain(tester);
    expect(ComicSource.find('custom_json')!.isEnabled, isTrue);
    expect(tester.takeException(), isNull);
  });

  for (final size in [
    const Size(360, 780),
    const Size(640, 360),
    const Size(1280, 800)
  ]) {
    for (final brightness in Brightness.values) {
      for (final scale in [1.0, 2.0]) {
        testWidgets(
            'definition editor/permission cancellation $size $brightness $scale',
            (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final before = DeclarativeSources.store.installed['custom_json']!;
          await tester.pumpWidget(MaterialApp(
              theme: ThemeData(brightness: brightness),
              builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!),
              home: const DeclarativeSourcesPage()));
          await tester.ensureVisible(find.byType(PopupMenuButton<String>));
          await tester.pumpAndSettle();
          expect(find.byType(PopupMenuButton<String>).hitTestable(),
              findsOneWidget);
          await tester.tap(find.byType(PopupMenuButton<String>));
          await tester.pumpAndSettle();
          await tester.tap(find.text('编辑定义并校验'));
          await tester.pump(const Duration(milliseconds: 300));
          await tester.enterText(find.byType(TextField),
              jsonEncode(fixture()..['revision'] = '3'));
          final validate = find.text('校验权限');
          await tester.ensureVisible(validate);
          await tester.pump(const Duration(milliseconds: 300));
          await tester.tap(validate);
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('确认更新'), findsOneWidget);
          expect(tester.takeException(), isNull);
          await tester.ensureVisible(find.text('取消').last);
          await tester.pump(const Duration(milliseconds: 300));
          await tester.tap(find.text('取消').last);
          await drain(tester);
          expect(
              DeclarativeSources.store.installed['custom_json']!.installationId,
              before.installationId);
          expect(
              DeclarativeSources
                  .store.installed['custom_json']!.definition.revision,
              before.definition.revision);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        });
      }
    }
  }
}
