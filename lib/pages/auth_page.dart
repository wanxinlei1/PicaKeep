import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:local_auth/local_auth.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/onboarding/onboarding_page.dart';
import 'package:picakeep/tools/translations.dart';
import 'package:picakeep/tools/download_notification_routes.dart';

class AuthPage extends StatefulWidget {
  const AuthPage({super.key});

  static bool lock = false;
  static bool initial = true;

  @override
  State<AuthPage> createState() => _AuthPageState();
}

class _AuthPageState extends State<AuthPage> with WidgetsBindingObserver {
  bool inProgress = false;

  @override
  void initState() {
    super.initState();
    AuthPage.lock = true;
    WidgetsBinding.instance.addObserver(this);
    if (SchedulerBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      auth();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed &&
        AuthPage.lock &&
        mounted &&
        !inProgress) {
      auth();
    }
  }

  Future<void> auth() async {
    if (inProgress) {
      return;
    }
    inProgress = true;
    bool success = false;
    try {
      success = await LocalAuthentication().authenticate(
        localizedReason: '需要身份验证'.tl,
      );
    } catch (_) {
      success = false;
    }
    inProgress = false;

    if (!mounted || !success) {
      return;
    }

    AuthPage.lock = false;
    if (AuthPage.initial) {
      AuthPage.initial = false;
      // 首次解锁的落点必须与 `main.dart` 的首帧门走**同一道门**：
      // * 启动时应用锁在前，`home:` 直接给了本页，首启门里「引导未完成」那一支
      //   还没判过；这里补判，否则开了应用锁的用户解锁后直接进主页、永远看不到
      //   引导（调研 §4.4-⑤「锁在前」联动坑）；
      // * `appLockSatisfied: true` 是必须的：`settings[13]` 的语义是「回到前台
      //   需重新验证」，解锁后它仍是 `'1'`，再按锁判一次会又回到本页（死循环）。
      App.offAll(() => startupHome(appLockSatisfied: true));
    } else {
      App.globalBack();
    }
    DownloadNotificationRoutes.instance.tryOpen();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: auth,
      child: Scaffold(
        body: PopScope(
          canPop: false,
          child: Center(
            child: SizedBox(
              height: 100,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.security,
                    size: 40,
                    color: context.colorScheme.secondary,
                  ),
                  const SizedBox(height: 8),
                  Text('点击完成身份验证'.tl),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
