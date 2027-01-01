import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import 'plaza_api.dart';
import 'plaza_preferences.dart';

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

class _AccountState extends State<_Account> {
  final api = PlazaApi.instance;
  bool busy = false;
  String? error, code;
  Uri? link;
  int attempt = 0;

  Future<void> authenticate() async {
    if (busy) return;
    final ticket = ++attempt;
    final origin = api.endpoint;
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
      setState(() {
        code = flow['userCode'];
        link = uri;
      });
      final deadline = DateTime.now().add(Duration(seconds: flow['expiresIn']));
      int interval = flow['interval'] ?? 5;
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(Duration(seconds: interval.clamp(5, 120)));
        if (!active()) return;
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
      throw const PlazaError('授权已超时，请重新登录');
    } catch (e) {
      if (active()) setState(() => error = plazaFailure(e));
    } finally {
      if (mounted && ticket == attempt) {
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
          const Icon(Icons.account_circle_outlined, size: 64),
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
              TextButton.icon(
                  onPressed: () =>
                      Clipboard.setData(ClipboardData(text: code!)),
                  icon: const Icon(Icons.copy),
                  label: const Text('复制代码')),
              FilledButton(
                  onPressed: () =>
                      launchUrl(link!, mode: LaunchMode.externalApplication),
                  child: const Text('在 GitHub 上授权')),
              TextButton(
                  onPressed: () => setState(() {
                        attempt++;
                        busy = false;
                        code = null;
                        link = null;
                      }),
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
