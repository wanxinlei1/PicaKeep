import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/app_update.dart';
import 'package:picakeep/pages/settings/app_update_download_dialog.dart';

const _request = <String, Object?>{
  'url': 'https://h1051.lanosso.com/test.apk',
  'fileName': 'picakeep_1.9.99.apk',
  'headers': <String, String>{'User-Agent': 'test'},
};

Map<Object?, Object?> _snapshot(String state,
        {int received = 0, int total = 100}) =>
    {
      'state': state,
      'received': received,
      'total': total,
      'fileName': 'picakeep_1.9.99.apk',
      if (state == 'finished') 'path': '/storage/Download/PicaKeep/test.apk',
    };

Future<void> _open(
  WidgetTester tester, {
  UpdateDownloadTransport? transport,
  Future<Map<String, Object?>> Function()? resolve,
  Future<void> Function()? openBrowser,
  double textScale = 1,
  Brightness brightness = Brightness.light,
}) async {
  await tester.pumpWidget(MaterialApp(
    theme: ThemeData(brightness: brightness),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: true,
        textScaler: TextScaler.linear(textScale),
      ),
      child: child!,
    ),
    home: Scaffold(
        body: Builder(
            builder: (context) => TextButton(
                  onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => AppUpdateDownloadDialog(
                            resolve: resolve ?? () async => _request,
                            transport: transport,
                            openBrowser: openBrowser ?? () async {},
                          )),
                  child: const Text('打开'),
                ))),
  ));
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('default channel sends only the updater task to Android',
      (tester) async {
    const channel = MethodChannel('shiki.picakeep/app_update_download');
    final calls = <String>[];
    var state = 'idle';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      calls.add(call.method);
      if (call.method == 'start') {
        expect(call.arguments, _request);
        state = 'running';
      } else if (call.method == 'cancel') {
        state = 'idle';
      }
      return _snapshot(state);
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    await _open(tester);
    expect(find.text('正在下载安装包'), findsOneWidget);
    await tester.tap(find.text('取消下载'));
    await tester.pumpAndSettle();
    expect(calls, containsAllInOrder(['status', 'start', 'cancel']));
    expect(find.text('下载已取消'), findsOneWidget);
  });

  testWidgets('one system task supplies page progress and completion',
      (tester) async {
    final calls = <String>[];
    var state = 'idle';
    var received = 0;
    await _open(tester, transport: (method, arguments) async {
      calls.add(method);
      if (method == 'start') {
        expect(arguments, _request);
        state = 'running';
      }
      return _snapshot(state, received: received);
    });
    expect(calls.where((m) => m == 'start'), hasLength(1));
    expect(find.text('正在下载安装包'), findsOneWidget);
    expect(find.text('安装'), findsNothing);
    received = 50;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(
        tester
            .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator))
            .value,
        0.5);
    expect(find.textContaining('50%'), findsOneWidget);
    state = 'finished';
    received = 100;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text('下载完成'), findsOneWidget);
    expect(find.textContaining('保存位置：'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.tap(find.text('查看下载'));
    await tester.pump();
    expect(calls, contains('showDownloads'));
    expect(calls, isNot(contains('install')));
  });

  testWidgets(
      'existing active download is reused and dialog close keeps it running',
      (tester) async {
    final calls = <String>[];
    await _open(
      tester,
      resolve: () async => throw StateError('must not resolve twice'),
      transport: (method, _) async {
        calls.add(method);
        return _snapshot('running', received: 30);
      },
    );
    expect(find.text('正在下载安装包'), findsOneWidget);
    await tester.tap(find.text('后台下载'));
    await tester.pumpAndSettle();
    expect(find.byType(AppUpdateDownloadDialog), findsNothing);
    final pollsWhenClosed = calls.length;
    await tester.pump(const Duration(seconds: 3));
    expect(calls, everyElement('status'));
    expect(calls.length, pollsWhenClosed);
  });

  testWidgets('same completed package is shown instead of downloaded again',
      (tester) async {
    final calls = <String>[];
    await _open(tester, transport: (method, _) async {
      calls.add(method);
      return _snapshot('finished', received: 100);
    });
    expect(find.text('下载完成'), findsOneWidget);
    expect(calls, ['status']);
    expect(find.text('查看下载'), findsOneWidget);
  });

  for (final message in ['蓝奏云版本与当前相同，无需重复下载', '蓝奏云下载解析超时，请稍后重试']) {
    testWidgets(
        'saved APK stays installable after refusing a new request: $message',
        (tester) async {
      final calls = <String>[];
      await _open(tester,
          resolve: () async => throw AppUpdateException(message),
          transport: (method, _) async {
            calls.add(method);
            return _snapshot('finished');
          });
      expect(find.text('下载完成'), findsOneWidget);
      expect(find.text('安装'), findsOneWidget);
      expect(find.textContaining(message), findsOneWidget);
      expect(find.textContaining('可查看或安装上次已下载'), findsOneWidget);
      expect(
          calls, ['status']); // Neither redownloads nor installs automatically.
    });
  }

  testWidgets('completed download opens the system installer only on tap',
      (tester) async {
    const channel = MethodChannel('shiki.picakeep/app_update_download');
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      calls.add(call);
      return call.method == 'install'
          ? <String, Object?>{'permissionRequired': false}
          : _snapshot('finished', received: 100);
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    await _open(tester);
    expect(calls.map((call) => call.method), ['status']);
    expect(find.text('安装'), findsOneWidget);
    expect(find.text('浏览器下载'), findsNothing);
    await tester.tap(find.text('安装'));
    await tester.pumpAndSettle();
    expect(calls.map((call) => call.method), ['status', 'install']);
    expect(calls.last.arguments, isNull); // Native selects its own task URI.
    expect(find.text('已打开系统安装界面，请按系统提示确认。'), findsOneWidget);
    expect(find.text('已安装'), findsNothing);
  });

  testWidgets(
      'unknown sources permission requires another explicit install tap',
      (tester) async {
    var installs = 0;
    await _open(tester, transport: (method, _) async {
      if (method == 'install') {
        return {'permissionRequired': ++installs == 1};
      }
      return _snapshot('finished');
    });
    await tester.tap(find.text('安装'));
    await tester.pumpAndSettle();
    expect(find.text('请在系统设置中允许安装未知应用，返回后再次点击“安装”。'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(
        installs, 1); // Permission UI returning must not launch automatically.
    await tester.tap(find.text('安装'));
    await tester.pumpAndSettle();
    expect(installs, 2);
    expect(find.text('已打开系统安装界面，请按系统提示确认。'), findsOneWidget);
  });

  testWidgets('install button disables while opening the system activity',
      (tester) async {
    final pending = Completer<Map<Object?, Object?>?>();
    var installs = 0;
    await _open(tester, transport: (method, _) async {
      if (method == 'install') {
        installs++;
        return pending.future;
      }
      return _snapshot('finished');
    });
    await tester.tap(find.text('安装'));
    await tester.pump();
    expect(find.text('正在打开…'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull);
    await tester.tap(find.byType(FilledButton));
    expect(installs, 1);
    pending.complete({'permissionRequired': false});
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNotNull);
  });

  testWidgets('installer failure keeps the completed file and manual fallback',
      (tester) async {
    final calls = <String>[];
    await _open(tester, transport: (method, _) async {
      calls.add(method);
      if (method == 'install') {
        throw PlatformException(
            code: 'install_ui_unavailable',
            message: 'private-path-token-should-not-appear');
      }
      return _snapshot('finished');
    });
    await tester.tap(find.text('安装'));
    await tester.pumpAndSettle();
    expect(find.text('无法打开安装界面，请重试，或通过“查看下载”打开安装包。'), findsOneWidget);
    expect(find.textContaining('private-path-token'), findsNothing);
    expect(find.text('下载完成'), findsOneWidget);
    expect(find.text('安装'), findsOneWidget);
    await tester.tap(find.text('查看下载'));
    await tester.pumpAndSettle();
    expect(calls, contains('showDownloads'));
    expect(calls, isNot(contains('cancel')));
  });

  testWidgets(
      'closing while installer request is pending has no late UI update',
      (tester) async {
    final pending = Completer<Map<Object?, Object?>?>();
    await _open(tester, transport: (method, _) async {
      if (method == 'install') return pending.future;
      return _snapshot('finished');
    });
    await tester.tap(find.text('安装'));
    await tester.pump();
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    pending.complete({'permissionRequired': false});
    await tester.pumpAndSettle();
    expect(find.byType(AppUpdateDownloadDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cancel ignores a late in-flight status response',
      (tester) async {
    final pending = Completer<Map<Object?, Object?>?>();
    var statuses = 0;
    final calls = <String>[];
    await _open(tester, transport: (method, _) async {
      calls.add(method);
      if (method == 'cancel') return _snapshot('idle');
      if (++statuses == 1) return _snapshot('running');
      return pending.future;
    });
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('取消下载'));
    await tester.pump();
    pending.complete(_snapshot('running', received: 90));
    await tester.pumpAndSettle();
    expect(find.text('下载已取消'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(calls.where((m) => m == 'cancel'), hasLength(1));
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('resolver failure offers browser fallback and retry',
      (tester) async {
    var attempts = 0;
    var browser = 0;
    final calls = <String>[];
    await _open(
      tester,
      resolve: () async {
        if (++attempts == 1) {
          throw const AppUpdateException('蓝奏云需要验证，请使用浏览器下载');
        }
        return _request;
      },
      openBrowser: () async {
        browser++;
      },
      transport: (method, _) async {
        calls.add(method);
        return _snapshot(method == 'start' ? 'running' : 'idle');
      },
    );
    expect(find.text('蓝奏云需要验证，请使用浏览器下载'), findsOneWidget);
    expect(calls, isNot(contains('start')));
    await tester.tap(find.text('浏览器下载'));
    await tester.pump();
    expect(browser, 1);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(calls.where((m) => m == 'start'), hasLength(1));
    await tester.tap(find.text('后台下载'));
    await tester.pumpAndSettle();
  });

  testWidgets('closing before resolution never queues a late download',
      (tester) async {
    final pending = Completer<Map<String, Object?>>();
    final calls = <String>[];
    await _open(tester,
        resolve: () => pending.future,
        transport: (method, _) async {
          calls.add(method);
          return _snapshot('idle');
        });
    expect(find.text('正在准备下载…'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    pending.complete(_request);
    await tester.pumpAndSettle();
    expect(calls, ['status']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('platform errors do not expose raw download tokens',
      (tester) async {
    await _open(tester, transport: (_, __) async {
      throw StateError('token=private-download-url');
    });
    expect(find.text('无法开始更新下载，请重试或使用浏览器下载'), findsOneWidget);
    expect(find.textContaining('private-download-url'), findsNothing);
  });

  for (final brightness in Brightness.values) {
    for (final size in [const Size(375, 812), const Size(812, 375)]) {
      testWidgets(
          'completed install actions at 2x text in $brightness at $size',
          (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await _open(tester,
            textScale: 2,
            brightness: brightness,
            transport: (_, __) async => {
                  ..._snapshot('finished'),
                  'path': '/storage/emulated/0/Download/PicaKeep/'
                      '1792165855808-8da03ddb-picakeep_v1.9.99-profile_v8.apk',
                });
        expect(find.text('安装'), findsOneWidget);
        expect(find.text('查看下载'), findsOneWidget);
        expect(tester.getSize(find.byType(FilledButton)).height,
            greaterThanOrEqualTo(48));
        await tester.ensureVisible(find.text('安装'));
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();
      });
    }
  }

  for (final size in [const Size(375, 812), const Size(812, 375)]) {
    testWidgets('progress remains scrollable with large text at $size',
        (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _open(tester,
          textScale: 2,
          transport: (_, __) async =>
              _snapshot('paused', received: 2048, total: 0));
      expect(find.text('系统下载暂时等待，请检查网络'), findsOneWidget);
      expect(find.text('已下载 2.0 KB'), findsOneWidget);
      expect(
          tester
              .widget<LinearProgressIndicator>(
                  find.byType(LinearProgressIndicator))
              .value,
          0.5);
      await tester.ensureVisible(find.text('后台下载'));
      await tester.tap(find.text('后台下载'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}
