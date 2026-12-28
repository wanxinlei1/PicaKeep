import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/window_frame.dart';
import 'package:picakeep/tools/window_exit.dart';

/// Windows 退出统一入口与「退出前有界保存」的回归测试。
///
/// 只在本机 Windows 宿主运行：`quitWindowsApplication` 有 `Platform.isWindows`
/// 守卫，在 Linux/macOS CI 上直接 return 会造成假绿。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const windowChannel = MethodChannel('window_manager');
  const trayChannel = MethodChannel('tray_manager');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> windowCalls;
  late List<MethodCall> trayCalls;
  late List<String> callOrder;
  late bool isPreventCloseValue;
  late bool isVisibleValue;
  Object? setPreventCloseError;
  Object? closeError;
  Object? isVisibleError;
  Object? trayDestroyError;
  Completer<void>? trayDestroyCompleter;

  setUp(() {
    windowCalls = [];
    trayCalls = [];
    callOrder = [];
    isPreventCloseValue = true;
    isVisibleValue = false;
    setPreventCloseError = null;
    closeError = null;
    isVisibleError = null;
    trayDestroyError = null;
    trayDestroyCompleter = null;
    resetWindowExitStateForTest();
    windowExitRecheckDelay = Duration.zero;
    windowExitProbeTimeout = const Duration(milliseconds: 50);
    windowExitTrayTimeout = const Duration(milliseconds: 10);

    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      windowCalls.add(call);
      callOrder.add('window:${call.method}');
      switch (call.method) {
        case 'isPreventClose':
          return isPreventCloseValue;
        case 'setPreventClose':
          if (setPreventCloseError != null) {
            throw setPreventCloseError!;
          }
          return null;
        case 'close':
          if (closeError != null) {
            throw closeError!;
          }
          return null;
        case 'isVisible':
          if (isVisibleError != null) {
            throw isVisibleError!;
          }
          return isVisibleValue;
        case 'destroy':
          return null;
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(trayChannel, (call) async {
      trayCalls.add(call);
      callOrder.add('tray:${call.method}');
      if (call.method == 'destroy') {
        final completer = trayDestroyCompleter;
        if (completer != null) {
          await completer.future;
        }
        if (trayDestroyError != null) {
          throw trayDestroyError!;
        }
      }
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(windowChannel, null);
    messenger.setMockMethodCallHandler(trayChannel, null);
    resetWindowExitStateForTest();
    windowExitRecheckDelay = const Duration(milliseconds: 300);
    windowExitProbeTimeout = const Duration(milliseconds: 500);
    windowExitTrayTimeout = const Duration(milliseconds: 500);
  });

  /// 让未 await 的复查/best-effort 清理跑完（测试里所有等待均为 0/10ms）。
  Future<void> pumpEventQueue() async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  group('quitWindowsApplication', () {
    test(
      '调用顺序为 setPreventClose(false) → close()，且不调用 windowManager.destroy()',
      () async {
        await quitWindowsApplication();
        await pumpEventQueue();

        expect(
          windowCalls.map((call) => call.method).toList(),
          ['setPreventClose', 'close', 'isVisible'],
        );
        expect(windowCalls.first.arguments, {'isPreventClose': false});
        expect(
          windowCalls.where((call) => call.method == 'destroy'),
          isEmpty,
        );
        expect(trayCalls, isEmpty);
      },
      skip: !Platform.isWindows,
    );

    test(
      '成功路径 _quitting 保持 true：窗口未销毁前再次调用不重复 close',
      () async {
        await quitWindowsApplication();
        await pumpEventQueue();
        await quitWindowsApplication();
        await pumpEventQueue();

        expect(
          windowCalls.where((call) => call.method == 'close').length,
          1,
        );
      },
      skip: !Platform.isWindows,
    );

    test(
      'setPreventClose(false) 抛错：记录错误、_quitting 复位、窗口可见时恢复拦截',
      () async {
        setPreventCloseError =
            PlatformException(code: 'set-prevent-close-failed');
        isVisibleValue = true;

        await quitWindowsApplication();
        await pumpEventQueue();

        expect(
          windowCalls.map((call) => call.method).toList(),
          ['setPreventClose', 'isVisible', 'setPreventClose'],
        );
        expect(windowCalls.last.arguments, {'isPreventClose': true});

        // _quitting 已复位：修复平台错误后可以重试，第二次能真正 close。
        setPreventCloseError = null;
        await quitWindowsApplication();
        await pumpEventQueue();
        expect(
          windowCalls.where((call) => call.method == 'close').length,
          1,
        );
      },
      skip: !Platform.isWindows,
    );

    test(
      'close 返回但窗口仍可见：_quitting 复位并记录日志，允许重试',
      () async {
        isVisibleValue = true;

        await quitWindowsApplication();
        await pumpEventQueue();
        expect(
          windowCalls.where((call) => call.method == 'close').length,
          1,
        );

        await quitWindowsApplication();
        await pumpEventQueue();
        expect(
          windowCalls.where((call) => call.method == 'close').length,
          2,
        );
      },
      skip: !Platform.isWindows,
    );

    test(
      'close 后 isVisible 查询异常：_quitting 复位，不抛未处理异常',
      () async {
        isVisibleError = PlatformException(code: 'is-visible-failed');

        await quitWindowsApplication();
        await pumpEventQueue();

        // 复位后可重试，第二次正常 close。
        isVisibleError = null;
        await quitWindowsApplication();
        await pumpEventQueue();
        expect(
          windowCalls.where((call) => call.method == 'close').length,
          2,
        );
      },
      skip: !Platform.isWindows,
    );

    test(
      'destroyTrayIcon: true 时托盘销毁在 close 之后执行，异常不阻断关闭',
      () async {
        trayDestroyError = PlatformException(code: 'tray-destroy-failed');

        await quitWindowsApplication(destroyTrayIcon: true);
        await pumpEventQueue();

        expect(
          callOrder.where((entry) => entry == 'window:close').length,
          1,
        );
        expect(trayCalls.map((call) => call.method).toList(), ['destroy']);
        expect(
          callOrder.indexOf('window:close'),
          lessThan(callOrder.indexOf('tray:destroy')),
        );
      },
      skip: !Platform.isWindows,
    );

    test(
      '托盘销毁挂起超时：不阻断 close、不产生未处理异常',
      () async {
        trayDestroyCompleter = Completer<void>();

        await quitWindowsApplication(destroyTrayIcon: true);
        // 等待 tray 的 10ms 超时跑完（close 早已执行）。
        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(
          windowCalls.where((call) => call.method == 'close').length,
          1,
        );
        trayDestroyCompleter!.complete();
        await pumpEventQueue();
      },
      skip: !Platform.isWindows,
    );
  });

  group('saveImplicitDataBeforeClose', () {
    test('非 TimeoutException 仍调用 close', () async {
      var closeCount = 0;
      await saveImplicitDataBeforeClose(
        isCheck: true,
        save: () async => throw PlatformException(code: 'save-failed'),
        close: () => closeCount++,
      );
      expect(closeCount, 1);
    });

    test('保存超时仍调用 close', () async {
      var closeCount = 0;
      final never = Completer<void>();
      await saveImplicitDataBeforeClose(
        isCheck: true,
        save: () => never.future,
        close: () => closeCount++,
        timeout: const Duration(milliseconds: 10),
      );
      expect(closeCount, 1);
    });

    test('保存成功调用 close 一次；未勾选时不保存但也 close', () async {
      var saveCount = 0;
      var closeCount = 0;
      await saveImplicitDataBeforeClose(
        isCheck: true,
        save: () async => saveCount++,
        close: () => closeCount++,
      );
      expect(saveCount, 1);
      expect(closeCount, 1);

      await saveImplicitDataBeforeClose(
        isCheck: false,
        save: () async => saveCount++,
        close: () => closeCount++,
      );
      expect(saveCount, 1);
      expect(closeCount, 2);
    });
  });
}
