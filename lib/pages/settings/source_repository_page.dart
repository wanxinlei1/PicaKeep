// 源仓库选择页：列出 `index.json` 里的源，一键安装 / 更新。
//
// ## 形态来源
//
// venera `_ComicSourceList`（`comic_source_page.dart`）：顶部是 Repo URL 输入框 +
// 帮助 / 刷新，下面按条目列出「名字 + 版本（+ 说明）」，右侧是「安装」或「已安装 ✓」。
//
// ## 为什么是独立页而不是弹层
//
// venera 用 `showPopUpWidget`（底部弹层）。本仓的弹层基础设施没有可直接复用的
// 列表骨架，而这一屏的交互是「滚动浏览几十个源 + 逐个安装 + 按需切换仓库」——
// 这是**页**的体量。做成独立页还有个好处：安装完成后返回，上一页（漫画源页 /
// JS 源页）能立刻按新索引重画，不必处理弹层关闭时的回调时序。
//
// ## 本页不做的事
//
// * **自己不解析协议**：解析、下载地址拼接、三态判定都在
//   `foundation/source_repository.dart`——检查更新与列表用的是同一份实现，两处
//   必然一致；
// * **自己不下载安装**：复用 `fetchSourceText` + `JsSources.install`（与源标题行
//   上的「更新」同一条链路），安装前的 key 校验也与它同一口径。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/components/source_actions.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/source_repository.dart';

/// 仓库条目在页面上的一个可视行（解析结果 + 本地状态，一次算好供 build 用）。
typedef _Row = RepositoryEntryStatus;

class SourceRepositoryPage extends StatefulWidget {
  const SourceRepositoryPage({super.key, this.initialUrl});

  /// 初始仓库地址；不传时用已保存的地址（空串 = venera 官方仓库）。
  ///
  /// 给测试与「从某一页直达某个仓库」留的口子：`null` 时走
  /// [readSourceListUrl]。
  final String? initialUrl;

  @override
  State<SourceRepositoryPage> createState() => _SourceRepositoryPageState();
}

class _SourceRepositoryPageState extends State<SourceRepositoryPage> {
  /// 打开本页时输入框里的地址（= 已保存值或官方地址）。
  ///
  /// 记这一份是为了判断「用户到底改没改」：没改就不写回 settings（见
  /// [_persistUrl] 的说明）。`late final` 保证只在 State 建一次时取一次值。
  late final String _openedWith = widget.initialUrl ?? readSourceListUrl();

  late final TextEditingController _urlController =
      TextEditingController(text: _openedWith);

  /// 当前已拉到并解析的条目（null = 还没拉过）。
  List<SourceRepoEntry>? _entries;

  /// 拉取失败的原因（显示在列表位置）。
  String? _error;

  bool _loading = false;

  /// 正在安装的源 key（同一时间只允许一个安装动作）。
  String? _installingKey;

  /// 已装源的 key → 版本（`JsSources.index` 的快照，判「装没装 / 能不能升」用）。
  ///
  /// 包含本页刚装成功的源（[JsSources.install] 会同步提交内存索引），所以装完
  /// `setState` 之后这一行立刻从「安装」变成 ✓ —— 不需要额外的本地状态。
  Map<String, String> get _installedVersions => {
        for (final record in JsSources.index.values) record.key: record.version,
      };

  @override
  void initState() {
    super.initState();
    // 首帧就拉：这一页的存在意义就是列表，空态只有一瞬间价值。
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  /// 拉取当前输入框里的仓库（规范化后再用：脏值一律回落官方地址）。
  Future<void> _refresh() async {
    if (_loading) return;
    final url = normaliseSourceListUrl(_urlController.text);
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final entries = await fetchSourceRepository(url);
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _loading = false;
      });
    } catch (error) {
      Log.warning('源仓库', '拉取仓库失败：$error');
      if (!mounted) return;
      setState(() {
        _entries = null;
        _error = '$error';
        _loading = false;
      });
    }
  }

  /// 安装 / 更新一个条目。
  ///
  /// 成功后刷新 `JsSources.index` 快照（`setState` 会重算）并把 [changed] 置真。
  Future<void> _install(SourceRepoEntry entry) async {
    if (_installingKey != null) return;
    final uri = entry.downloadUrl(normaliseSourceListUrl(_urlController.text));
    if (uri == null) {
      _message('该条目没有可用的下载地址');
      return;
    }
    setState(() => _installingKey = entry.key);
    try {
      final text = await fetchSourceText(uri.toString());
      // 仓库里的 key 与源文件自己声明的 key 必须一致：不一致时按 key 判「装没装」
      // 的整条链路都会失效（列表会一直显示「未安装」，而实际装了另一份）。
      final declaredKey = declaredJsSourceKey(text);
      if (declaredKey != null && declaredKey != entry.key) {
        _message('源文件声明的 key 是「$declaredKey」，与仓库条目的「${entry.key}」不一致，已取消');
        return;
      }
      final key = await JsSources.install(text, sourceUrl: uri.toString());
      if (key == null) {
        _message('安装失败，见日志');
        return;
      }
      ComicSource.refreshJsSourceRegistrations(); // 热注册，免重启。
      Log.info('源仓库', '已从仓库安装 ${entry.key}（v${entry.version}）');
      _message(
          '已安装：${JsSources.index[key]?.name ?? entry.displayName}（返回后上一页会显示）');
    } catch (error) {
      Log.warning('源仓库', '安装 ${entry.key} 失败：$error');
      _message('安装失败：$error');
    } finally {
      if (mounted) setState(() => _installingKey = null);
    }
  }

  Future<void> _openHelp() async {
    var opened = false;
    try {
      opened = await launchUrl(Uri.parse(kSourceRepositoryHelpUrl),
          mode: LaunchMode.externalApplication);
    } catch (error) {
      Log.warning('源仓库', '打开源开发文档失败：$error');
    }
    if (!opened) _message('无法打开文档，请稍后重试');
  }

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: true,
      // 关闭时把输入框里的地址存回设置：venera 也是「关闭时若 URL 改过就存」。
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _persistUrl();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('漫画源列表'),
          actions: [
            IconButton(
              tooltip: '源开发文档',
              icon: const Icon(Icons.help_outline),
              onPressed: _openHelp,
            ),
            IconButton(
              tooltip: '刷新',
              icon: const Icon(Icons.refresh),
              onPressed: _loading ? null : _refresh,
            ),
          ],
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(72),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: TextField(
                controller: _urlController,
                enabled: !_loading && _installingKey == null,
                decoration: InputDecoration(
                  labelText: 'Repo URL',
                  hintText: kDefaultSourceListUrl,
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    tooltip: '载入该仓库',
                    icon: const Icon(Icons.check),
                    onPressed: _refresh,
                  ),
                ),
                onSubmitted: (_) => _refresh(),
              ),
            ),
          ),
        ),
        body: _body(),
      ),
    );
  }

  Widget _body() {
    if (_loading && _entries == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return _ErrorView(
        message: _error!,
        onRetry: _refresh,
      );
    }
    final entries = _entries ?? const <SourceRepoEntry>[];
    if (entries.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('这个仓库里没有源', textAlign: TextAlign.center),
        ),
      );
    }
    final rows = annotateRepository(entries, _installedVersions);
    return Column(
      children: [
        if (_loading) const LinearProgressIndicator(),
        Expanded(
          child: ListView.separated(
            itemCount: rows.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (_, index) => _entryTile(rows[index]),
          ),
        ),
        // 关闭时，输入框里的仓库就是下次打开时的默认值；给一个显式按钮，
        // 让用户不必猜「改了到底有没有保存」。
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '关闭时会记住当前 Repo URL；已安装的源显示 ✓。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              TextButton(onPressed: _saveUrl, child: const Text('记住此仓库')),
            ],
          ),
        ),
      ],
    );
  }

  Widget _entryTile(_Row row) {
    final entry = row.entry;
    final installing = _installingKey == entry.key;
    final busy = _installingKey != null;
    final description = entry.description?.trim() ?? '';
    return ListTile(
      title: Text(entry.displayName),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('v${entry.version}'),
          if (description.isNotEmpty) Text(description),
          if (row.isUpdatable)
            Text('已安装 v${row.installedVersion ?? '未知版本'}，可更新',
                style: TextStyle(
                    color: Theme.of(context).colorScheme.primary,
                    fontWeight: FontWeight.w600)),
        ],
      ),
      isThreeLine: description.isNotEmpty || row.isUpdatable,
      trailing: _trailing(row, installing, busy),
    );
  }

  /// 右侧动作：未装 → 「安装」；可更新 → 「更新」；最新 → ✓。
  ///
  /// 三种状态都必须能区分（用户最常问的是"这个到底装没装"），所以 ✓ 只出现在
  /// **已装且不落后**的条目上，可更新的独立成一个按钮。
  Widget _trailing(_Row row, bool installing, bool busy) {
    if (installing) {
      return const SizedBox(
          width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (row.isUpdatable) {
      return FilledButton.tonal(
        onPressed: busy ? null : () => _install(row.entry),
        child: const Text('更新'),
      );
    }
    if (row.isInstalled) {
      return Icon(Icons.check,
          color: Theme.of(context).colorScheme.primary, semanticLabel: '已安装');
    }
    return FilledButton.tonal(
      onPressed: busy ? null : () => _install(row.entry),
      child: const Text('安装'),
    );
  }

  void _saveUrl() {
    _persistUrl();
    _message('已记住该仓库地址');
  }

  /// 保存输入框里的地址（规范化为 http(s)，否则回落官方地址）。
  ///
  /// ## 只在用户改过时才写
  ///
  /// 本方法会被 `PopScope`（系统返回）与 `deactivate`（任何离开路径）调用，
  /// 而 `deactivate` 在一个**只是被重建**的页面里也会触发。若无条件写回，
  /// 「打开仓库页 → 什么都没改 → 返回」就会把当前值重新写一遍；更糟的是外部
  /// 改过槽位（例如另一处设置恢复默认）时，这次写回会把它盖回旧值。所以这里
  /// 先与打开时的值比一次：**没变就什么都不做**。
  ///
  /// 用户把地址改回官方时仍然要写——`_openedWith` 是「打开时」的快照，改回去
  /// 也有变化，会正常落盘。
  void _persistUrl() {
    final url = normaliseSourceListUrl(_urlController.text);
    if (url == _openedWith) return;
    // `saveSourceListUrl` 自己也会跳过「与当前值相同」的情况；失败只记日志——
    // 地址只是「下次打开时的默认值」，写不进去不该弹错打断浏览。
    unawaited(saveSourceListUrl(url).catchError((Object error) {
      Log.warning('源仓库', '保存仓库地址失败：$error');
    }));
  }

  @override
  void deactivate() {
    // 页面被移出树（返回上一页）时也保存一次：`PopScope` 只在系统返回时触发，
    // 用抽屉 / 手势 / 代码 pop 的路径各不相同，deactivate 是它们共同经过的点。
    _persistUrl();
    super.deactivate();
  }
}

/// 拉取失败时的错误视图：给出原因 + 重试，而不是假装「仓库里没有源」。
class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.message, required this.onRetry});

  final String message;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_outlined,
                  size: 40, color: Theme.of(context).colorScheme.outline),
              const SizedBox(height: 12),
              const Text('无法获取源仓库', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              Text(message,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                icon: const Icon(Icons.refresh),
                label: const Text('重试'),
                onPressed: () => onRetry(),
              ),
            ],
          ),
        ),
      );
}

/// 返回上一页时是否需要刷新（装过源）。
///
/// 不放成跨页面的可变标志：调用方（漫画源页 / JS 源页）在
/// `await Navigator.push` 返回后**无条件**重画一次，比维护一个「本页是否改过源」
/// 的标志更可靠——重画成本是几十个 ListTile 的重建，可忽略；而标志一旦漏复位，
/// 症状是「装了源但上一页还是旧的」，极难发现。
///
/// 本页的「是否改过源」不作为跨页契约。
