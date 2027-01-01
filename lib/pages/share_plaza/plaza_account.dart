import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'plaza_api.dart';
import 'plaza_preferences.dart';
import 'plaza_shared.dart';

Future<void> showPlazaAccount(BuildContext context) async {
  await PlazaPreferences.instance.load();
  if (!context.mounted) return;
  await Navigator.of(context)
      .push(MaterialPageRoute<void>(builder: (_) => const _Account()));
}

class _Account extends StatefulWidget {
  const _Account();
  @override
  State<_Account> createState() => _AccountState();
}

class _AccountState extends State<_Account> with WidgetsBindingObserver {
  final api = PlazaApi.instance;
  bool busy = false;
  String? error, code;
  Uri? link;
  int attempt = 0;
  DateTime? _deadline;
  Timer? _countdown;
  bool _resumed = true;
  Completer<void>? _resumeWaiter;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    attempt++;
    _stopCountdown();
    _wakePoller();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _resumed = state == AppLifecycleState.resumed;
    if (_resumed) _wakePoller();
  }

  void _wakePoller() {
    final waiter = _resumeWaiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
    _resumeWaiter = null;
  }

  void _stopCountdown() {
    _countdown?.cancel();
    _countdown = null;
    _deadline = null;
  }

  void _startCountdown(DateTime deadline) {
    _stopCountdown();
    _deadline = deadline;
    _countdown = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) {
        _stopCountdown();
        return;
      }
      if (!DateTime.now().isBefore(deadline)) {
        _stopCountdown();
      }
      setState(() {});
    });
  }

  Future<void> _waitUntilForeground(
      bool Function() active, ModalRoute<dynamic>? route) async {
    while (active() && mounted) {
      if (!_resumed) {
        _resumeWaiter ??= Completer<void>();
        await _resumeWaiter!.future;
      } else if (route?.isCurrent == false) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      } else {
        break;
      }
    }
  }

  String _remainingText() {
    final deadline = _deadline;
    if (deadline == null) return '';
    final left = deadline.difference(DateTime.now());
    if (left.isNegative) return '剩余 00:00';
    final minutes = left.inMinutes.toString().padLeft(2, '0');
    final seconds = (left.inSeconds % 60).toString().padLeft(2, '0');
    return '剩余 $minutes:$seconds';
  }

  Future<void> authenticate() async {
    if (busy) return;
    final ticket = ++attempt;
    final origin = api.endpoint;
    final route = ModalRoute.of(context);
    bool active() => mounted && attempt == ticket && api.endpoint == origin;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (api.signedIn) {
        try {
          await api.request('/auth/logout', method: 'POST');
        } finally {
          api.clear();
        }
        return;
      }
      final flow = await api.request('/auth/github/device/start',
          method: 'POST', auth: false);
      if (!active()) return;
      final uri = Uri.parse(flow['verificationUri']);
      if (uri.scheme != 'https' ||
          uri.host != 'github.com' ||
          uri.userInfo.isNotEmpty ||
          uri.path != '/login/device') {
        throw const PlazaError('授权地址不是 GitHub 设备登录页');
      }
      final deadline = DateTime.now().add(Duration(seconds: flow['expiresIn']));
      _startCountdown(deadline);
      setState(() {
        code = flow['userCode'];
        link = uri;
      });
      int interval = flow['interval'] ?? 5;
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(Duration(seconds: interval.clamp(5, 120)));
        if (!active()) return;
        await _waitUntilForeground(active, route);
        if (!active() || !DateTime.now().isBefore(deadline)) break;
        final result = await api.request('/auth/github/device/poll',
            method: 'POST',
            auth: false,
            body: {'flowToken': flow['flowToken']});
        if (!active()) return;
        if (result['sessionToken'] != null) {
          api.login(result, origin);
          return;
        }
        interval = result['interval'] ??
            (result['status'] == 'slow_down' ? interval + 5 : interval);
      }
      if (active()) throw const PlazaError('授权已超时，请重新登录');
    } catch (e) {
      if (active()) setState(() => error = plazaFailure(e));
    } finally {
      if (mounted && ticket == attempt) {
        _stopCountdown();
        setState(() {
          busy = false;
          code = null;
          link = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('广场账号')),
        body: ListView(padding: const EdgeInsets.all(20), children: [
          Center(
            child: PlazaAvatar(
              url: api.user?['avatarUrl'] as String?,
              radius: 32,
            ),
          ),
          const SizedBox(height: 16),
          Text(api.user?['displayName'] ?? api.user?['login'] ?? '使用 GitHub 登录',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          Text(api.endpoint.isEmpty
              ? '请先在广场设置填写服务地址。'
              : '当前服务  ${api.endpoint}'),
          const SizedBox(height: 16),
          if (api.signedIn) ...[
            Text('今日剩余提交次数  ${api.remaining ?? "—"} / 50'),
            const Text('登录仅在本次运行中保留。退出后需要重新授权。'),
          ] else ...[
            const Text(
                '浏览和本地草稿无需登录。发布前请确认服务地址可信。只输入本页显示的代码，核对 GitHub 授权页的应用名，不要输入他人提供的代码。'),
            if (code != null) ...[
              const SizedBox(height: 20),
              SelectableText(code!,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineMedium),
              if (_deadline != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    _remainingText(),
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              TextButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: code!));
                    if (context.mounted) plazaMessage(context, '已复制授权码');
                  },
                  icon: const Icon(Icons.copy),
                  label: const Text('复制代码')),
              FilledButton(
                  onPressed: () =>
                      launchUrl(link!, mode: LaunchMode.externalApplication),
                  child: const Text('在 GitHub 上授权')),
              TextButton(
                  onPressed: () {
                    _stopCountdown();
                    _wakePoller();
                    setState(() {
                      attempt++;
                      busy = false;
                      code = null;
                      link = null;
                    });
                  },
                  child: const Text('取消等待')),
            ],
          ],
          const SizedBox(height: 20),
          if (busy)
            const LinearProgressIndicator()
          else
            FilledButton(
                onPressed: api.endpoint.isEmpty ? null : authenticate,
                child: Text(api.signedIn ? '退出登录' : '开始设备登录')),
          if (error != null)
            Text(error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ]),
      );
}
