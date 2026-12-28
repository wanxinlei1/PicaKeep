import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/settings_bridge.dart';
import 'package:picakeep/components/source_actions.dart';
import 'package:picakeep/components/source_entry.dart';
import 'package:picakeep/components/source_settings_list.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/custom_source_order.dart';
import 'package:picakeep/foundation/eh_site_filter_preference.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/source_repository.dart';
import 'package:picakeep/foundation/source_settings_host.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/pages/accounts/accounts_page.dart';
import 'package:picakeep/pages/accounts/js_source_login_page.dart';
import 'package:picakeep/pages/settings/custom_source_order_page.dart';
import 'package:picakeep/pages/settings/settings_common_widgets.dart';
import 'package:picakeep/pages/settings/source_repository_page.dart';

// ── 与账号管理页共用的实现：这里只做 re-export，不复制 ────────────────────────
//
// 为什么保留这些名字：本页的「不再提示」读写、源文件解析、更新下载、分组标题、
// 三按钮、源入口行现在都住在 `components/`（账号管理页要用**同一份**），但它们在
// 本页已经被 `comic_source_settings_*_test.dart` 等测试按名字引用。re-export 让
// 引用点一个字都不用改，同时保证全仓只有一份实现——改一处两页同时变。
export 'package:picakeep/components/source_actions.dart'
    show
        ConfirmKind,
        ConfirmSkipped,
        confirmPreferenceIndex,
        debugSourceFetcher,
        declaredJsSourceKey,
        disableSourceConfirmMessage,
        fetchSourceText,
        isConfirmSkipped,
        isHttpUrl,
        promptTextFor,
        removeSourceConfirmMessage,
        stableKeyOf;
export 'package:picakeep/components/source_entry.dart'
    show
        SourceEntryActionButton,
        SourceEntryHeaderRow,
        SourceSectionHeader,
        kSourceBadgeMaxWidth;

/// 非内置源的设置存取入口（JS 源 → 源的 `.data`）。
///
/// ## 为什么按前缀硬判，而不是"试着问一问"
///
/// `custom_` 前缀被两类非内置源共用：JS 源是 `custom_js_<key>`，声明式源是
/// `custom_<key>`（`definition.dart:56` 用 `^custom_[a-z]...` 校验）。只按
/// `custom_` 匹配会把声明式源误认成 JS 源，反过来读 `JsSources.index` 里一个
/// 不存在的 key —— 症状是「设置页显示该源没有设置」，不报错、极难发现。
/// 所以这里**先判完整前缀 `custom_js_`**（[jsSourceSettingsHost] 内部就是这么判的）。
///
/// 声明式源当前没有设置数据模型（`definition.dart` 的字段白名单里没有
/// `settings`），返回 null，由调用方渲染成"协议还不支持"的说明。
SourceSettingsHost? nonBuiltInSettingsHostFor(ComicSource source) =>
    jsSourceSettingsHost(source.key);

/// 内置源标题行上显示的版本（应用自身版本）。
///
/// 为什么不在每个源上各写一次：内置源没有"源版本"这个概念，它是随应用发版的内置
/// 实现；用户想知道的是"我这个 App 里 Picacg 的实现是哪一版"。版本号从 `pubspec`
/// 读一次放这里，**读不到时显示空串而不是 `0.0.0`**——后者会让用户以为源出错了。
///
/// 读不到的情况真实存在：桌面端 `PackageInfo` 依赖原生插件，部分场景（测试、被
/// 其它宿主嵌入）拿不到，此时 `PackageInfoPlatform` 会抛错；`App.init` 里已尽力
/// 预取，这里只是同步兜底。
String _packageVersion = '';

/// 同步取应用版本（首次调用时尝试一次，之后走缓存）。
String get packageVersion => _packageVersion;

/// 预先读取版本号；`App.init` 与设置页 `initState` 都会调，重复调用无副作用。
Future<void> primePackageVersion() async {
  if (_packageVersion.isNotEmpty) return;
  try {
    final info = await PackageInfo.fromPlatform();
    // `version` 不含 build number（`+21` 那种），对用户来说正好。
    _packageVersion = info.version;
  } catch (error) {
    Log.warning('漫画源', '读取应用版本失败，内置源不显示版本：$error');
  }
}

/// 仅测试用：直接写入版本号，免去起插件通道。
@visibleForTesting
void setPackageVersionForTesting(String version) => _packageVersion = version;

/// 版本号比较（`JsSourceRecord.version` ↔ 远端声明的版本）。
///
/// 为什么不用 `AppUpdateVersion`：那是**应用发版**的 SemVer 解析器，对 `1.0.6.1`
/// 这类四段版本、`1.1` 这类两段版本都会抛 `FormatException`——而来源里的版本号
/// 恰恰这两种都常见。源的版本号只用来判断"要不要更新"，不需要严格 SemVer 语义，
/// 所以这里按点分段、逐段数字比较，非数字段按字典序。
///
/// 返回 <0 表示 [a] 比 [b] 旧，0 相等，>0 更新。
int compareSourceVersion(String a, String b) {
  List<String> parts(String value) => value
      .trim()
      .replaceFirst(RegExp(r'^[vV]'), '')
      .split(RegExp(r'[.\-+]'))
      .where((part) => part.isNotEmpty)
      .toList();
  final left = parts(a);
  final right = parts(b);
  final length = left.length > right.length ? left.length : right.length;
  for (var i = 0; i < length; i++) {
    // 缺段按 0 处理：`1.2` 与 `1.2.0` 视为同版本。
    final l = i < left.length ? left[i] : '0';
    final r = i < right.length ? right[i] : '0';
    final ln = int.tryParse(l);
    final rn = int.tryParse(r);
    if (ln != null && rn != null) {
      if (ln != rn) return ln.compareTo(rn);
      continue;
    }
    // 数字段优先于非数字段（`1.0` > `1.0-beta`），与 SemVer 的先验式语义一致。
    if (ln != null) return 1;
    if (rn != null) return -1;
    final compared = l.toLowerCase().compareTo(r.toLowerCase());
    if (compared != 0) return compared;
  }
  return 0;
}

/// Embedded in the settings shell, so narrow back and wide split navigation
/// share the same title and route lifecycle as every other settings category.
class ComicSourcesSettings extends StatefulWidget {
  const ComicSourcesSettings({super.key});
  @override
  State<ComicSourcesSettings> createState() => _ComicSourcesSettingsState();
}

class _ComicSourcesSettingsState extends State<ComicSourcesSettings> {
  bool _busy = false;
  ComicSourceSettings get _config =>
      ComicSourceSettings.fromSettings(appdata.settings);

  /// 四个源管理动作（编辑 / 更新 / 删除 / 启用）的**唯一实现**。
  ///
  /// 为什么不再放在本页的私有方法里：账号管理页要用**同一份**动作（2026-12-10
  /// 用户要求账号页的自定源与漫画源页完全一致，包括那三个按钮）。复制的实现必然
  /// 在某一版漂移——最典型的是确认文案与「不再提示」读写各改一半。所以动作住在
  /// `components/source_actions.dart` 的 `SourceActions` 里，本页通过注入回调把它
  /// 接回自己的 `setState` / SnackBar / 忙碌标志。
  ///
  /// ⚠️ `late final` + `initState` 里赋值（而不是字段初始化器）：初始化器里取不到
  /// `setState`，而三个回调都要用它。
  late final SourceActions _actions = SourceActions(
    // 忙碌标志只在操作期间变化；`setState` 统一放在这里，等价于原先每处手写
    // `setState(() => _busy = ...)`。
    onBusyChanged: (busy) {
      if (mounted) setState(() => _busy = busy);
    },
    onMessage: _message,
    onChanged: () {
      if (mounted) setState(() {});
    },
    // 删除源之后该源的展开状态没有意义了：留着它不会出错（key 已不在列表里），
    // 但会让「重新装回同一个 key 的源」一进来就是展开的，属于陈旧状态。
    refreshOnRemoveSourceKey: (sourceKey) => _expanded.remove(sourceKey),
  )..isBusy = () => _busy;

  /// **可折叠**源（= 内置源）的标题行展开状态。
  ///
  /// ## 为什么只有内置源折叠（2026-12-09 用户明确要求后改）
  ///
  /// - **内置源折叠**：它们的设置项多（Picacg 有 API 分流 / 图片品质 / 两处排序 /
  ///   头像框 / 签到，E-Hentai 有站点 / 原图 / 内容警告 / 副标题 / 站点过滤器 /
  ///   Profile），一个源展开就占掉大半屏；6 个内置源如果全展开，会把下面的自定源
  ///   挤到很远。
  /// - **自定源恒展开**：每源内容通常只有「登录」一行 + 少量源自己声明的设置项，
  ///   全部平铺反而更好扫；用户也明确说过「不想每个源都折一次、不要那个箭头」
  ///   （原话：「干脆全展开吧，只有内置源是不展开的，然后这个展开的图标就不用显示了」）。
  ///
  /// 也就是说：折叠这件事**不再由用户逐个决定**，而是由源的类型决定。这个集合因此
  /// 只存内置源的 key（自定源永远不会进来，见 [_isExpanded]）。
  ///
  /// 性能前提见 `_sourceContent` 的文档（「31 个自定源全展开不会建 31 个引擎」）：
  /// 展开只是多画 `ListTile` 与内存查表，不会让进页时批量建 JS 引擎。
  final Set<String> _expanded = <String>{};

  /// 这个源的展开内容是不是「可折叠」的。
  ///
  /// 判据是**源的身份**（是不是内置源），不是 `source.key` 的字符串比较——key 的
  /// 命名规则将来会变，而「内置 / 自定」是产品语义。`ComicSource.builtIn` 是内置
  /// 源的权威清单，页面里已有多处（`_sourceContent` / `_sourceVersion` /
  /// `_editSource`）用同一判据，这里不另造一把尺子。
  bool _sourceIsCollapsible(ComicSource source) =>
      ComicSource.builtIn.contains(source);

  /// 每个源的折叠展开状态由这片页面自己持有，**不用 `ExpansionTile`**：
  /// 标题行要放开关 + 三个图标按钮，`ExpansionTile` 的 trailing 只有一个位置，
  /// 靠自定义 `controlAffinity` 再塞一排按钮会把「点标题行展开」的手势和按钮
  /// 抢来抢去。手写标题行 + 条件渲染 children，行为最直白。
  ///
  /// 不可折叠的源（自定源）恒返回 true，且**完全不读 [_expanded]**：
  /// 这样即使某次折叠留下的 key 还在集合里（例如把内置源当成自定源判定的历史
  /// 状态），也影响不到自定源。
  bool _isExpanded(ComicSource source) {
    if (!_sourceIsCollapsible(source)) return true;
    return _expanded.contains(source.key);
  }

  /// 只对可折叠源生效；自定源调用它是无操作（`onTap` 已是 null，见 `_sourceBlock`）。
  void _toggleExpanded(ComicSource source) => setState(() {
        if (!_expanded.remove(source.key)) _expanded.add(source.key);
      });

  @override
  @override
  void initState() {
    super.initState();
    // 「不再提示」的初始值由动作层统一从 settings 同步读一次（见 SourceActions）。
    _actions.loadConfirmSkipped();
    // 内置源标题行的版本徽章是应用版本；读不到时留空（见 [packageVersion]）。
    unawaited(primePackageVersion().then((_) {
      if (mounted) setState(() {});
    }));
  }

  /// 每个源前缀行上的「URL」输入框。
  ///
  /// 必须由 State 持有并在 [dispose] 里释放：`TextField` 的 controller 生命周期
  /// 归页面，放在 `build` 里新建会让每次重画都丢掉用户正在输入的内容。
  final TextEditingController _urlController = TextEditingController();

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  /// 页面自己的忙碌门禁：所有会改源状态的操作用它包一层。
  ///
  /// 实现搬到了 [SourceActions.perform]（账号管理页共用同一份），这里只是一个
  /// 转发——保留名字是为了让页面里 20 多处调用点保持可读。
  Future<void> _perform(Future<void> Function() operation) =>
      _actions.perform(operation);

  void _message(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 启用 / 停用一个源（含停用确认与「不再提示」）。
  ///
  /// 实现见 [SourceActions.setSourceEnabled]——账号管理页用的是同一个方法，
  /// 所以两页的确认文案、勾选框与落盘行为永远一致。
  Future<void> _setSourceEnabled(ComicSource source, bool enabled) =>
      _actions.setSourceEnabled(context, source, enabled);

  /// 删除一个自定源（二次确认 + 只删源文件）。见 [SourceActions.removeSource]。
  Future<void> _removeSource(ComicSource source) =>
      _actions.removeSource(context, source);

  /// 编辑：自定源展示源文件，内置源弹说明。见 [SourceActions.editSource]。
  Future<void> _editSource(ComicSource source) =>
      _actions.editSource(context, source);

  /// 检查更新并重装。见 [SourceActions.updateSource]。
  Future<void> _updateSource(ComicSource source) =>
      _actions.updateSource(context, source);

  Widget _select(String title, String value, Map<String, String> options,
          Future<void> Function(String) save) =>
      ListTile(
        title: Text(title),
        subtitle: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: DropdownButtonFormField<String>(
              initialValue:
                  options.containsKey(value) ? value : options.keys.firstOrNull,
              isExpanded: true,
              items: options.entries
                  .map((entry) => DropdownMenuItem(
                      value: entry.key, child: Text(entry.value)))
                  .toList(),
              onChanged: _busy
                  ? null
                  : (value) {
                      if (value != null) _perform(() => save(value));
                    },
            )),
      );
  Widget _slotSelect(String title, int index, Map<String, String> options) =>
      _select(title, appdata.settings[index], options,
          (value) => ComicSourcePreferences.save({index: value}));
  Widget _slotSwitch(String title, int index, {String? description}) =>
      SwitchListTile(
        title: Text(title),
        subtitle: description == null ? null : Text(description),
        value: appdata.settings[index] == '1',
        onChanged: _busy
            ? null
            : (value) => _perform(
                () => ComicSourcePreferences.save({index: value ? '1' : '0'})),
      );
  Widget _checkIn(ComicSource source) => Column(children: [
        SwitchListTile(
          title: const Text('自动签到'),
          subtitle: Text(ComicSourceCheckIn.instance.platformDescription),
          value: _config.automaticCheckIn[source.key] == true,
          onChanged: _busy || !source.isEnabled || Platform.isIOS
              ? null
              : (value) => _perform(() async {
                    final config = _config;
                    config.automaticCheckIn[source.key] = value;
                    await ComicSourcePreferences.saveConfig(config,
                        sourceKey: source.key);
                  }),
        ),
        ListTile(
          title: const Text('立即尝试签到'),
          subtitle: ValueListenableBuilder<Map<String, String>>(
            valueListenable: ComicSourceCheckIn.instance.statuses,
            builder: (_, status, __) =>
                Text(status[source.key] ?? '手动尝试会提交该账号的签到请求'),
          ),
          trailing: const Icon(Icons.today),
          onTap: _busy || !source.isEnabled || !source.isLoggedIn
              ? null
              : () => _perform(() async {
                    final res = await ComicSourceCheckIn.instance
                        .run(source.key, manual: true);
                    if (mounted) {
                      _message(res.success
                          ? res.subData?.toString() ?? '签到成功'
                          : res.errorMessageWithoutNull);
                    }
                  }),
        ),
      ]);

  /// 非内置源的设置区：venera 风格的朴素 ListTile 列表。
  ///
  /// 分两种情形，都是**如实说明**而不是统一显示一段"没有设置"：
  /// - JS 源：交给 [SourceSettingsList] 渲染源声明的 select / switch / input；
  ///   源没声明任何设置时**什么都不画**（2026-12-12 用户要求去掉那句灰字）；
  /// - 声明式源：`definition.dart` 的字段白名单里**没有** `settings`，协议层面
  ///   还不存在声明式设置，返回空列表——不伪造一个"这个源没有设置"的面板。
  List<Widget> _nonBuiltInSettings(ComicSource source) {
    final host = nonBuiltInSettingsHostFor(source);
    if (host is JsSourceSettingsHost) {
      // JS 源列表尚未装载时索引是空的，`declaredSettings` 自然为空。这里必须
      // 与「源确实没有设置」分开：前者是「暂时读不到」，要说明原因；后者什么都
      // 不画（见下方不传 `emptyHint`）。
      // ⚠️ 文案不能写死「请重启应用」：索引跑完了但查不到这个源时，重启无用，
      // 出路是重新安装（判断集中在 `JsSourceSettingsHost.unavailableDescription`）。
      if (!host.isAvailable) {
        return [
          ListTile(
            title: const Text('设置项暂不可用'),
            subtitle: Text(host.unavailableDescription ??
                '该源的安装信息还没有就绪，请重新安装该源后再试'),
          ),
        ];
      }
      return [
        SourceSettingsList(
          host: host,
          busy: _busy,
          // 不传 emptyHint：源没声明设置时**什么都不画**（2026-12-12 用户要求
          // 去掉「该源没有提供可调整的设置」那句灰字）。「安装信息未就绪」是上面
          // `!host.isAvailable` 那条独立分支，与本组件无关。
          onSaveError: (error) => _message('设置保存失败：$error'),
        ),
      ];
    }
    return const [];
  }

  List<Widget> _preferences(ComicSource source) => switch (source.key) {
        'picacg' => [
            _select(
                'API分流',
                source.data['appChannel']?.toString() ?? '3',
                {'1': '分流1', '2': '分流2', '3': '分流3'},
                (value) => ComicSourcePreferences.saveSourceData(
                    source, 'appChannel', value)),
            _select(
                '站点图片品质',
                source.data['imageQuality']?.toString() ?? 'original',
                {'low': '低', 'middle': '中', 'high': '高', 'original': '原图'},
                (value) => ComicSourcePreferences.saveSourceData(
                    source, 'imageQuality', value)),
            _slotSelect('搜索及分类默认排序', 1,
                {'dd': '新到旧', 'da': '旧到新', 'ld': '最多喜欢', 'vd': '最多指名'}),
            _slotSelect('网络收藏排序', 30, {'0': '旧到新', '1': '新到旧'}),
            _slotSwitch('显示头像框', 5),
            _checkIn(source),
          ],
        'ehentai' => [
            _slotSelect('画廊站点', 20, {'0': 'e-hentai.org', '1': 'exhentai.org'}),
            _slotSwitch('优先加载源站原图', 29,
                description: '原图不可用时使用站点缩放图；与阅读器显示清晰度分别设置'),
            _slotSwitch('忽略内容警告', 47),
            _slotSwitch('优先显示副标题', 78, description: '在线详情与已下载画廊的展示标题，保留原目录及ID'),
            SwitchListTile(
              title: const Text('忽略站点过滤器'),
              subtitle: const Text(ehSiteFilterBypassDescription),
              value: readEhSiteFilterBypass(source: source),
              onChanged: _busy
                  ? null
                  : (enabled) => _perform(
                      () => writeEhSiteFilterBypass(source, enabled)),
            ),
            ListTile(
                title: const Text('网页配置 Profile'),
                subtitle: const Text('读取该站点账号的真实配置；可选择不修改'),
                trailing: const Icon(Icons.chevron_right),
                onTap: source.isEnabled
                    ? () => Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => const EhProfileSettingsPage()))
                    : null),
          ],
        'jm' => [
            _slotSwitch('自动选择API域名', 15,
                description: '关闭时保留手选线路；404不自动换域。已登录账号仍恢复会话'),
            _slotSelect('API分流', 17, {
              for (var i = 0; i < appdata.settings[85].split(',').length; i++)
                '$i': '分流${i + 1} · ${appdata.settings[85].split(',')[i]}'
            }),
            ListTile(
                title: const Text('手填API域名清单'),
                subtitle: Text(appdata.settings[85]),
                onTap: () => _editDomains()),
            _select('图片分流', appdata.settings[37], {
              '0': '分流1',
              '1': '分流2',
              '2': '分流3',
              '3': '分流4'
            }, (value) async {
              final result =
                  await JmNetwork().updateImgUrl(int.parse(value) + 1);
              if (result.error) {
                throw StateError(result.errorMessageWithoutNull);
              }
              await ComicSourcePreferences.save({37: value, 86: result.data},
                  sourceKey: 'jm');
            }),
            _slotSelect('收藏夹漫画排序', 42, {'0': '最新收藏', '1': '最新更新'}),
            ListTile(
              title: const Text('更新API域名与客户端版本'),
              subtitle: Text('当前请求版本 ${appdata.settings[89]}'),
              trailing: const Icon(Icons.update),
              onTap: _busy || !source.isEnabled
                  ? null
                  : () => _perform(() async {
                        final update =
                            await JmNetwork().prepareApiDomainUpdate();
                        if (update.error) {
                          throw StateError(update.errorMessageWithoutNull);
                        }
                        await ComicSourcePreferences.save(update.data,
                            sourceKey: 'jm');
                        if (mounted) _message('域名与客户端版本已更新');
                      }),
            ),
            _checkIn(source),
          ],
        'nhentai' => [
            ListTile(
              title: const Text('清除此源全部Cookie'),
              subtitle: const Text('仅 nhentai.net 及其子域；正常退出仍只清认证JWT'),
              trailing: const Icon(Icons.delete_outline),
              onTap: _busy
                  ? null
                  : () => _perform(() async {
                        if (!await _actions.confirm(context, '清除NH Cookie',
                                '将清除 nhentai.net 及子域的全部Cookie，并退出此源账号。其它源、下载与收藏保留。')) {
                          return;
                        }
                        final network = NhentaiNetwork();
                        final jar = network.cookieJar ??
                            SingleInstanceCookieJar.instance ??
                            (throw StateError('Cookie存储尚未初始化'));
                        final logged = network.logged;
                        try {
                          await ComicSourcePreferences.clearCookieFamily(
                              source, jar, 'nhentai.net', logout: () async {
                            await source.account?.logout?.call();
                          });
                        } catch (_) {
                          network.logged = logged;
                          rethrow;
                        }
                      }),
            ),
          ],
        _ => [],
      };

  Future<void> _editDomains() async {
    var domainText = appdata.settings[85];
    final value = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
              title: const Text('API域名清单'),
              content: TextFormField(
                  initialValue: domainText,
                  onChanged: (value) => domainText = value,
                  decoration: const InputDecoration(helperText: '逗号分隔域名，不含路径'),
                  maxLines: 3),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () => Navigator.pop(context, domainText),
                    child: const Text('保存'))
              ],
            ));
    if (value == null) return;
    await _perform(() async {
      final hosts = value
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (hosts.isEmpty ||
          hosts.any((s) => !RegExp(r'^[A-Za-z0-9.-]+$').hasMatch(s))) {
        throw StateError('请输入有效域名');
      }
      await ComicSourcePreferences.save({85: hosts.join(','), 17: '0'},
          sourceKey: 'jm');
    });
  }

  // ── 页面结构 ───────────────────────────────────────────────────────────
  //
  // 对齐 venera `comic_source_page.dart`：**添加入口在最上面**，紧贴标题栏下方；
  // 源条目每条只有一行标题（名字 + 版本徽章 + 开关 + 编辑/更新/删除），内容在
  // 展开后才画。改动前添加入口在页面最底部、每个源展开区里还有一条「启用此源」
  // 开关和三种登录方式的裸露列表——三处都在整页最高、最不明显的位置。
  @override
  Widget build(BuildContext context) {
    // R18 关闭时隐藏源的整块都不渲染（计划 §5.4 #5）；不是内置源的声明式 / JS
    // 源不受影响，与改动前同一判据。
    final builtIn = ComicSource.builtIn.where((s) => s.isListed).toList();
    // 自定源按用户保存的顺序显示（108 计划）。全局注册表在
    // `refreshJsSourceRegistrations` 末尾已经排过一遍，这里再过一次是**防御**：
    // 挡住「注册表之外的注册路径」（声明式源热注册、测试宿主直接塞源），保证本页
    // 与账号管理页永远看到同一份顺序。`apply` 只重排 JS 自定源，内置源与声明式
    // 源位置不动。
    final custom = CustomSourceOrder.apply(
      ComicSource.sources
          .where((s) => s.isListed && !ComicSource.builtIn.contains(s))
          .toList(),
      (source) => jsKeyOfSourceKey(source.key),
    );
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (_busy) const LinearProgressIndicator(),
      _addSourceSection(),
      _select('默认搜索源', _config.defaultSearchSource, {
        // 40 号计划 §5.4 #5：只列可见源；隐藏源不应作为默认搜索源选项出现。
        for (final source in ComicSource.sources
            .where((s) => s.searchPageData != null && s.isListed))
          source.key: source.name
      }, (value) async {
        final config = _config;
        config.defaultSearchSource = value;
        await ComicSourcePreferences.saveConfig(config);
      }),
      ListTile(
          title: const Text('关联页面可见性与顺序'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) => const ComicSourcePagesSettingsPage()))),
      if (builtIn.isNotEmpty) const SettingsSectionDivider(),
      if (builtIn.isNotEmpty)
        const SourceSectionHeader('内置源'),
      for (final source in builtIn) ..._sourceBlock(source),
      // 自定源这一块**总是画**（没有源时也画）：标题 + 一句「还没有自定源」。
      // 「还没有...」这类空状态的存在意义就是告诉用户"这里本该有内容"，整块不画
      // 反而让人以为页面少了一段（改动前的实现在无自定源时只留标题、不画引导）。
      const SettingsSectionDivider(),
      ..._customSection(custom),
    ]);
  }

  /// 自定源那一块：分组标题（带数量）+ 每源一行标题 + **恒展开**的内容。
  ///
  /// 「还没有自定源」时只留一句引导而不是画一个空标题：空标题会让用户以为这里
  /// 本该有内容却没加载出来。
  List<Widget> _customSection(List<ComicSource> custom) {
    if (custom.isEmpty) {
      return const [
        SourceSectionHeader('自定源'),
        ListTile(
          leading: Icon(Icons.layers_outlined),
          title: Text('还没有自定源'),
          subtitle: Text('点上面的「添加自定源」安装 venera 格式的 .js 源'),
        ),
      ];
    }
    return [
      SourceSectionHeader(
        '自定源',
        count: custom.length,
        // 排序按钮只挂在自定源组的标题右侧（用户配图位置，108 计划）。
        onSort: _openCustomSourceOrder,
      ),
      for (final source in custom) ..._sourceBlock(source),
    ];
  }

  /// 打开「排序自定源」页（两页共用的同一个页面、同一份顺序）。
  ///
  /// 返回后重画：用户可能拖过顺序，而本页的 `build` 每次都会重新按保存的顺序
  /// 排 `custom`（见 build 里的 `CustomSourceOrder.apply`）。
  Future<void> _openCustomSourceOrder() async {
    await _openPage(const CustomSourceOrderPage());
    if (mounted) setState(() {});
  }

  /// 顶部「添加自定源」区：**venera `buildCard` 的完整形态**（2026-12-11 用户要求
  /// 整块搬过来）。
  ///
  /// ## 与改动前的差别（为什么改）
  ///
  /// 改动前这里只有一条「添加自定源 ›」，点进去是 `JsSourcesPage`。当时不做的理由
  /// 是"本仓没有源仓库、没有源文档、没有批量更新来源"——这三样现在都补齐了：
  /// - **源仓库**：`SourceRepositoryPage`（venera `_ComicSourceList` 的形态，仓库地址
  ///   默认就是 venera 官方那份 `index.json`）；
  /// - **使用配置文件**：`JsSourcesPage` 的「从文件导入」（选本地 `.js`）；
  /// - **帮助**：venera 的 JS API 文档（本仓没有独立源文档，用户写的源就是 venera
  ///   格式，指向官方文档才真正有用）；
  /// - **检查更新**：`SourceActions.checkSourceUpdates`（批量比对仓库版本并逐条升级）。
  ///
  /// ## 形态来源（venera `comic_source_page.dart:210-269`）
  ///
  /// 标题行（`dashboard_customize` 图标 + 「添加自定源」）→ URL 输入框（右侧 ✓ 直接
  /// 下载安装）→ 两行 `Wrap` 的四个 `FilledButton.tonalIcon`。
  ///
  /// ⚠️ 四个按钮都必须是**真能干活**的（99 号计划的定版要求）：仓库页里已装的源显示
  /// 「已安装」、可升级的显示「更新」，检查更新能逐条装上新版本并刷新本页。
  Widget _addSourceSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        const ListTile(
          leading: Icon(Icons.dashboard_customize),
          title: Text('添加自定源'),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: TextField(
            controller: _urlController,
            // URL 输入框里没有「已填/没填」的视觉反馈，禁用（例如正在检查更新）
            // 时由 `_actions.isBusy` 统一灰掉。
            enabled: !_actions.isBusy!.call(),
            decoration: InputDecoration(
              hintText: 'URL',
              border: const UnderlineInputBorder(),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12),
              suffix: IconButton(
                tooltip: '从该地址安装源',
                onPressed: () => _perform(
                    () => _actions.installSourceFromUrl(context, _urlController)),
                icon: const Icon(Icons.check),
              ),
            ),
            onSubmitted: (_) => _perform(
                () => _actions.installSourceFromUrl(context, _urlController)),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                icon: const Icon(Icons.article_outlined),
                label: const Text('漫画源列表'),
                onPressed: _busy ? null : _openSourceRepository,
              ),
              FilledButton.tonalIcon(
                icon: const Icon(Icons.file_open_outlined),
                label: const Text('使用配置文件'),
                onPressed: _busy ? null : _importSourceFromFile,
              ),
              FilledButton.tonalIcon(
                icon: const Icon(Icons.help_outline),
                label: const Text('帮助'),
                onPressed: _openSourceHelp,
              ),
              FilledButton.tonalIcon(
                icon: const Icon(Icons.refresh),
                label: const Text('检查更新'),
                onPressed: _busy ? null : _checkSourceUpdates,
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  /// 「漫画源列表」→ 仓库选择页。回来时重画：用户可能在里面装了新源。
  Future<void> _openSourceRepository() async {
    await _openPage(const SourceRepositoryPage());
    if (mounted) setState(() {});
  }

  /// 「使用配置文件」→ 既有的 JS 源管理页（「从文件导入」就在里面）。
  ///
  /// 为什么不直接弹文件选择器：那会让「导入」和「删除已装源」分处两套界面，而
  /// `JsSourcesPage` 本来就是这两件事的归宿。仓库页也共用这一个入口。
  Future<void> _importSourceFromFile() =>
      _actions.importSourceFromFile(context, onChanged: () {
        if (mounted) setState(() {});
      });

  /// 「帮助」→ venera 的 JS 源开发文档。
  ///
  /// 用 `LaunchMode.externalApplication` 交给系统浏览器（与本仓其它外部链接一致：
  /// 关于页 / 更新日志 / 登录注册入口都用它）。打不开（桌面无浏览器 / 平台通道
  /// 缺失）时如实提示，不静默吞掉——用户点了没反应比看到一条「打开失败」更难受。
  Future<void> _openSourceHelp() async {
    var opened = false;
    try {
      opened = await launchUrl(Uri.parse(kSourceRepositoryHelpUrl),
          mode: LaunchMode.externalApplication);
    } catch (error) {
      Log.warning('漫画源', '打开源开发文档失败：$error');
    }
    if (!opened) _message('无法打开文档，请稍后重试');
  }

  /// 「检查更新」：批量比对仓库版本，列出可更新项，确认后逐条升级。
  Future<void> _checkSourceUpdates() =>
      _actions.checkSourceUpdates(context, onChanged: () {
        if (mounted) setState(() {});
      });

  /// 一个源的完整体：venera 式标题行 + （展开时）内容。
  ///
  /// ⚠️ 内置源与自定源共用同一套标题行，**内容部分分别由 `_preferences()` /
  /// `_nonBuiltInSettings()` 产出，两者内部一个字没改**。
  ///
  /// ## 折叠只属于内置源
  ///
  /// [collapsible] 决定标题行画不画展开箭头、点标题行是否切换；[expanded] 决定
  /// 内容画不画。两者都由源的类型推出来（见 [_sourceIsCollapsible] / [_isExpanded]），
  /// 不再由用户逐个决定——自定源恒为「无箭头 + 恒展开」。
  List<Widget> _sourceBlock(ComicSource source) {
    final collapsible = _sourceIsCollapsible(source);
    final expanded = _isExpanded(source);
    return [
      // 源入口行现在住在 `components/source_entry.dart`：账号管理页用的是**同一个**
      // 组件（`SourceEntryHeaderRow`）与**同一份**布局判据，这样「账号页的自定源
      // 长得跟这里一样」是结构保证，而不是靠两边各写一遍再对眼睛。
      SourceEntryHeaderRow(
        source: source,
        version: _sourceVersion(source),
        enabled: source.isEnabled,
        collapsible: collapsible,
        expanded: expanded,
        busy: _busy,
        onToggleExpanded: () => _toggleExpanded(source),
        // 开关与三按钮的动作全部来自共用的动作层（见上方 `_actions`），
        // 它同时也是账号管理页使用的那一份实现。
        actions: SourceEntryActions(
          onToggleEnabled: (enabled) => _setSourceEnabled(source, enabled),
          onEdit: () => _editSource(source),
          onUpdate: () => _updateSource(source),
          onDelete: () => _removeSource(source),
        ),
      ),
      // 内容只画一次：`expanded` 已经把「不可折叠 → true」算进去了，这里不再重复
      // 判类型。
      if (expanded) ..._sourceContent(source),
      const Divider(height: 1),
    ];
  }

  /// 展开后的内容。内置源走 `_preferences()`，自定源走账号区 + 声明式设置。
  ///
  /// ## 为什么「31 个自定源全展开」不会建 31 个 JS 引擎
  ///
  /// 展开区里的每一块都只读**内存**，一条路上都没有 `JsSources.runtimeFor`：
  ///
  /// 1. 账号区（`SourceActions.loginTile`）→ `sourceAccountLoggedIn` /
  ///    `sourceHasLoginEntry`：读 `ComicSource.isLoggedIn`（`data['token']`）、
  ///    `JsSources.dataOf(jsKey)['account']`（`_dataCache` 里的内存表）与
  ///    `JsSources.index[jsKey]` 的安装期声明——全部同步、不碰磁盘也不建引擎。
  ///    **账号能力探测**（`ComicSource.accountCapabilityFor`，老源才会建引擎）只在
  ///    点进登录页（`LoginPage`）时对**那一个**源调用，不在本页展开区里。
  /// 2. `_nonBuiltInSettings` → `JsSourceSettingsHost.declarations`：读
  ///    `JsSources.index[jsKey].declaredSettings`，即安装期登记进索引的声明；
  ///    `isAvailable` 同样只查索引。全部同步、无 IO。
  /// 3. `_sourceVersion` → `jsSourceRecordFor`：只查 `JsSources.index`，不建引擎。
  ///
  /// 所以「展开」的成本就是多构造几十个 `ListTile`，与折叠时构造标题行同一量级。
  /// ⚠️ 以后若在展开区里加了任何 `runtimeFor` / `accountCapabilityFor` 的调用，
  /// 就会退化成「进页批量建引擎」——那正是 77 号 §10 懒探测设计要避免的，别加。
  List<Widget> _sourceContent(ComicSource source) {
    final children = <Widget>[];
    // 判据与 [_sourceIsCollapsible] 必须是同一个：两处一旦分叉，就会出现「按内置源
    // 画内容、却按自定源判折叠」这种两边都半对的组合。
    if (_sourceIsCollapsible(source)) {
      // 内置源：账号入口 + 原有的定制设置项。**这一段的设置项逐字未改**。
      children
        ..add(ListTile(
          dense: true,
          title: const Text('账号管理'),
          subtitle: Text(source.isLoggedIn ? '已登录' : '未登录'),
          trailing: const Icon(Icons.manage_accounts_outlined),
          onTap: () => _openAccountsPage(source),
        ))
        ..addAll(_preferences(source));
    } else {
      // 自定源：账号区（登录 / 退出登录）+ 源自己声明的设置项。
      //
      // 账号区与账号管理页是**同一份实现**（`SourceActions.loginTile`）：判据、
      // 副标题、退出登录的语义只有一处，两页不会分叉。**没有登录能力且未登录的
      // 源整块不出现**——`happy` / `hcomic` / `hitomi` 这类根本没声明 `account`
      // 的源不再冒出「登录 > 未登录 / 该源没有账号入口」。
      if (sourceShowsAccountEntry(source)) {
        children.add(_actions.loginTile(
          context,
          source,
          onChanged: () {
            if (mounted) setState(() {});
          },
        ));
      }
      children.addAll(_nonBuiltInSettings(source));
    }
    return children;
  }

  /// 内置源的「账号管理」入口：打开账号页后同步一次签到状态并刷新登录态。
  Future<void> _openAccountsPage(ComicSource source) async {
    await _openPage(const AccountsPage());
    await ComicSourceCheckIn.instance.synchronize(sourceKey: source.key);
    if (mounted) setState(() {});
  }

  /// 自定源的「登录 >」一行（venera 的形态）。
  ///
  /// ## 2026-12-12：这一行搬去了共用动作层（`SourceActions.loginTile`）
  ///
  /// 原因：账号管理页的自定源也要有**一模一样**的账号区（用户追加要求「绅士登录后
  /// 没有退出登录功能吗」——两页都是自定源的入口，各写一份必然漂移）。现在判据
  /// （`sourceHasLoginEntry` / `sourceShowsAccountEntry`）、副标题、退出登录的
  /// 语义都只有一份实现，住在 `js_source_login_page.dart` + `components/source_actions.dart`。
  ///
  /// 已登录判据包含**源侧** `account` 数据（`sourceAccountLoggedIn`），只看本地
  /// `token` 会把「源自己登着」的源显示成未登录。

  Future<void> _openPage(Widget page) async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  }

  /// 标题行上的版本文字。
  ///
  /// 实现见 [sourceVersionOf]（与账号管理页共用同一份判据）：
  /// - JS 源：安装索引里源自己声明的 `version`（与 venera 的版本徽章同一来源）；
  /// - 内置源：没有「源版本」这个概念（它是随应用发版的内置实现），显示应用自身
  ///   版本——这正是用户想知道的那个版本（"我的 Picacg 实现是哪一版"）；
  /// - 索引还没装载完时如实说明，不显示 `0.0.0`。
  String _sourceVersion(ComicSource source) =>
      sourceVersionOf(source, builtInVersion: packageVersion);
}

class EhProfileSettingsPage extends StatefulWidget {
  const EhProfileSettingsPage({super.key});
  @override
  State<EhProfileSettingsPage> createState() => _EhProfileSettingsPageState();
}

class _EhProfileSettingsPageState extends State<EhProfileSettingsPage> {
  Map<String, String>? _profiles;
  String? _error;
  bool _saving = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _profiles = null;
      _error = null;
    });
    final res = await EhNetwork().getProfiles();
    if (!mounted) return;
    setState(() {
      if (res.error) {
        _error = res.errorMessageWithoutNull;
      } else {
        _profiles = {'': '不修改', ...res.data};
      }
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('网页配置 Profile')),
        body: _error != null
            ? Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                Text(_error!),
                TextButton(onPressed: _load, child: const Text('重试'))
              ]))
            : _profiles == null
                ? const Center(child: CircularProgressIndicator())
                : RadioGroup<String>(
                    groupValue:
                        appdata.settings[75] == '0' ? '' : appdata.settings[75],
                    onChanged: (value) async {
                      if (_saving) return;
                      setState(() => _saving = true);
                      try {
                        await ComicSourcePreferences.save({75: value ?? ''},
                            sourceKey: 'ehentai');
                      } catch (error) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('保存失败：$error')));
                        }
                      } finally {
                        if (mounted) setState(() => _saving = false);
                      }
                    },
                    child: ListView(children: [
                      for (final entry in _profiles!.entries)
                        RadioListTile<String>(
                            title: Text(entry.value),
                            value: entry.key,
                            enabled: !_saving)
                    ]),
                  ),
      );
}

class ComicSourcePagesSettingsPage extends StatefulWidget {
  const ComicSourcePagesSettingsPage({super.key});
  @override
  State<ComicSourcePagesSettingsPage> createState() =>
      _ComicSourcePagesSettingsPageState();
}

class _ComicSourcePagesSettingsPageState
    extends State<ComicSourcePagesSettingsPage> {
  String _section = 'explore';
  bool _saving = false;
  ComicSourceSettings get _config =>
      ComicSourceSettings.fromSettings(appdata.settings);
  List<(String, String)> get _pages {
    // 40 号计划 §5.4 #6：关联页面管理只列可见源，避免从管理页重新暴露隐藏源。
    if (_section == 'favorites') {
      return [
        for (final source in ComicSource.sources.where((s) => s.isListed))
          if (source.favoriteData != null) (source.key, source.name)
      ];
    }
    final registry = ExploreBindings.instance?.registry;
    if (registry == null) return [];
    return [
      for (final source in ComicSource.sources.where((s) => s.isListed))
        for (final entry
            in registry.providerOf(source.key)?.descriptor.entries ??
                <ExploreEntry>[])
          if (entry.availableAsTab &&
              (_section == 'category'
                  ? entry.kind == ExploreSectionKind.category
                  : entry.kind != ExploreSectionKind.category))
            ('${source.key}/${entry.id}', '${source.name} · ${entry.label}')
    ];
  }

  Future<void> _save(ComicSourceSettings config) async {
    setState(() => _saving = true);
    try {
      await ComicSourcePreferences.saveConfig(config);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存失败：$error')));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pages = _pages;
    final order = _config.pageOrder[_section] ?? [];
    pages.sort((a, b) => (!order.contains(a.$1)
            ? order.length
            : order.indexOf(a.$1))
        .compareTo(!order.contains(b.$1) ? order.length : order.indexOf(b.$1)));
    return Scaffold(
        appBar: AppBar(title: const Text('关联页面管理')),
        body: Column(children: [
          DropdownButton<String>(
              value: _section,
              items: const [
                DropdownMenuItem(value: 'explore', child: Text('探索与排行榜')),
                DropdownMenuItem(value: 'category', child: Text('分类')),
                DropdownMenuItem(value: 'favorites', child: Text('网络收藏')),
              ],
              onChanged: _saving
                  ? null
                  : (value) => setState(() => _section = value!)),
          if (_saving) const LinearProgressIndicator(),
          Expanded(
            child: ReorderableListView.builder(
                // 关掉默认把手（桌面端会在行尾浮出一个拖拽图标、移动端没有可见
                // 提示），改为在每行勾选框左边自己画一枚 `Icons.drag_handle`。
                buildDefaultDragHandles: false,
                itemCount: pages.length,
                onReorder: (oldIndex, newIndex) async {
                  if (_saving) return;
                  if (newIndex > oldIndex) newIndex--;
                  final moving = pages.removeAt(oldIndex);
                  pages.insert(newIndex, moving);
                  final config = _config;
                  config.pageOrder[_section] = pages.map((e) => e.$1).toList();
                  await _save(config);
                },
                // 拖动中的浮层默认会被套一层带阴影的直角 Material，与列表里的
                // 行不同色；换成跟随主题的 surface，避免拖起来像换了张卡片。
                proxyDecorator: (child, index, animation) => AnimatedBuilder(
                      animation: animation,
                      builder: (context, _) => Material(
                        color: Theme.of(context).colorScheme.surface,
                        elevation: 2 * animation.value,
                        child: child,
                      ),
                    ),
                itemBuilder: (context, index) {
                  final key = pages[index].$1;
                  final visible = _config.isPageVisible(_section, key);
                  final scheme = Theme.of(context).colorScheme;
                  return ReorderableDelayedDragStartListener(
                    // key 放在最外层（`ReorderableListView` 要求 item 有 key）。
                    key: ValueKey(key),
                    index: index,
                    // ⚠️ 用 `enabled` 而不是「有条件地包一层」：保存中会 rebuild，
                    // 如果外层 widget 类型或其 key 在两种形态间切换，列表会认为
                    // item 被换掉、丢掉拖动身份。这里始终是同一个 listener，只
                    // 翻转 enabled。
                    //
                    // 长按整行仍可拖（这条 listener），按住把手则可立即拖（见
                    // 下面把手上的 `ReorderableDragStartListener`）—— 两种手感都
                    // 保留：长按是既有习惯，把手是 venera 那种直接拖。
                    //
                    // 未勾选的行**也能拖**：顺序与勾选是两件独立的事，用户可能想
                    // 先把位置排好再决定勾不勾。
                    enabled: !_saving,
                    child: ListTile(
                      title: Text(pages[index].$2),
                      // `CheckboxListTile` 的 `trailing` 会整个替换掉默认勾选框，
                      // 没法在勾选框左边再放一个把手，所以这里用 `ListTile` 手写。
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ReorderableDragStartListener(
                            index: index,
                            enabled: !_saving,
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              child: Icon(
                                Icons.drag_handle,
                                color: _saving
                                    ? scheme.outlineVariant
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                          Checkbox(
                            value: visible,
                            onChanged: _saving
                                ? null
                                : (value) async {
                                    final config = _config;
                                    config.pageVisibility[
                                            '$_section/$key'] =
                                        value == true;
                                    await _save(config);
                                  },
                          ),
                        ],
                      ),
                    ),
                  );
                }),
          ),
          const Padding(
              padding: EdgeInsets.all(16),
              child: Text('仅列出真实注册能力；没有此能力的源不会出现空入口。')),
        ]));
  }
}

