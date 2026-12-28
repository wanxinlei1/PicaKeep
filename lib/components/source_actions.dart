import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/source_repository.dart' hide compareSourceVersion;
import 'package:picakeep/foundation/source_repository.dart'
    as repository show checkSourceUpdates;
import 'package:picakeep/pages/accounts/js_source_login_page.dart';
import 'package:picakeep/pages/settings/js_sources_page.dart';

// ── 「不再提示」与确认文案：纯逻辑，供页面与测试共用 ─────────────────────────

/// 「不再提示」勾选存进 settings 的槽位。
///
/// ## 为什么占 224，而不是塞进 221 的漫画源 JSON
///
/// 这里原本想复用 221（`comicSourceSettingsIndex`，版本化漫画源 JSON）加一个
/// `disableHints` 字段——听起来最省事，但那个槽是**派生槽**：`ComicSourcePreferences`
/// 每次保存都用 `ComicSourceSettings.fromSettings(merged).writeTo(merged)` 按数据模型
/// 重新编码，`UserDataTransfer` 导入时同样整份重算。任何「不在数据模型里」的字段
/// 都会在**下一次保存任何来源设置时被静默清掉**——表现为「勾了不再提示，改个默认
/// 搜索源又开始弹」，这种 bug 极难定位。
///
/// 224 是 `kSettingsLayoutReservedRanges` 里「其他/系统」段的预留槽（222–225，
/// owner 明确含「漫画源管理」，见 `settings_layout_map.dart`），默认值 `''`，正是
/// 「已登记、允许占用」的空位；本值只被漫画源相关页面读写，不参与任何派生重编码。
///
/// ⚠️ 记录值用**稳定的 ASCII 键名**（`disableSource` / `removeSource`）而不是中文
/// 文案：文案将来会改，键名改了会让已保存的「不再提示」全部失效。
const int confirmPreferenceIndex = 224;

const String _kDisableSourceKey = 'disableSource';
const String _kRemoveSourceKey = 'removeSource';

/// 哪一类确认支持「不再提示」。
enum ConfirmKind {
  /// 停用一个源（会暂停它的未完成联网下载）。
  disableSource,

  /// 删除一个自定源（只删源文件，不动本地内容）。
  removeSource,
}

/// 存进 settings 的稳定键名；未知类型返回 null（不写）。
String? stableKeyOf(ConfirmKind kind) => switch (kind) {
      ConfirmKind.disableSource => _kDisableSourceKey,
      ConfirmKind.removeSource => _kRemoveSourceKey,
    };

/// 一类确认当前的「不再提示」状态。
///
/// 内部用 `Set<String>` 而不是两个布尔：将来再加一类确认只要往枚举与映射里加一项，
/// 读写逻辑不用动。
class ConfirmSkipped {
  const ConfirmSkipped({this.skipped = const <String>{}});

  final Set<String> skipped;

  /// 从 settings 读；空串 / 脏值一律当作「什么都没跳过」。
  factory ConfirmSkipped.fromSettings(List<String> settings) =>
      ConfirmSkipped(skipped: decodeSkipped(settings));

  /// 解码 224 槽的值。
  ///
  /// 容错优先：值可能是手改的脏数据、也可能是旧版本用别的格式写的，任何解析失败
  /// 都退回空集合（= 全部照常提示），**不能**因为一个坏值让设置页崩掉。
  static Set<String> decodeSkipped(List<String> settings) {
    if (confirmPreferenceIndex >= settings.length) return const <String>{};
    final raw = settings[confirmPreferenceIndex].trim();
    if (raw.isEmpty) return const <String>{};
    // 形态一：逗号分隔
    if (!raw.startsWith('[')) {
      return {
        for (final part in raw.split(','))
          if (part.trim().isNotEmpty) part.trim()
      };
    }
    // 形态二：JSON 数组
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return {
          for (final item in decoded)
            if (item is String && item.isNotEmpty) item
        };
      }
    } catch (_) {
      // 落到下面返回空集合。
    }
    return const <String>{};
  }

  /// 编码回 224 槽：按枚举顺序固定输出，避免同一个集合写出两种字符串导致
  /// 「明明勾过又不生效」的比较困扰。
  static String encodeSkipped(Set<String> skipped) => [
        for (final kind in ConfirmKind.values)
          if (skipped.contains(stableKeyOf(kind))) stableKeyOf(kind),
      ].join(',');

  ConfirmSkipped withSkipped(ConfirmKind kind) {
    final next = {...skipped};
    final key = stableKeyOf(kind);
    if (key != null) next.add(key);
    return ConfirmSkipped(skipped: next);
  }
}

/// 某类确认是否已被用户要求「不再提示」。
bool isConfirmSkipped(ConfirmKind kind, ConfirmSkipped state) {
  final key = stableKeyOf(kind);
  return key != null && state.skipped.contains(key);
}

/// 「不再提示」勾选框旁边的文字。
String promptTextFor(ConfirmKind kind) => switch (kind) {
      ConfirmKind.disableSource => '不再提示停用确认',
      ConfirmKind.removeSource => '不再提示删除确认',
    };

/// 停用源确认框的正文。
///
/// 原先是页面顶部常驻的一段说明；现在挪进确认框——只有真要停用的人才需要这段，
/// 平时不该占着标题下面最显眼的位置。
String disableSourceConfirmMessage(String name) => '停用「$name」会暂停它未完成的联网下载。\n'
    '账号、设置与离线资料都会保留，重新启用后可手动继续下载。';

/// 删除自定源确认框的正文：把「什么会被删 / 什么一定保留」分开写清楚。
String removeSourceConfirmMessage(String name) => '将删除源「$name」的安装文件，并从来源列表中移除该源。\n\n'
    '下载的漫画、收藏、历史与设置全部保留，不会因为删源被清掉。';

// ── 源文件的静态解析与下载（纯函数，供页面与测试共用） ───────────────────────

/// 源安装文件名里 key 的转义规则：与 `JsSourceStore._encodeKey` **逐字一致**。
///
/// 为什么不直接调 `store.readSource(key)`：这里只需要把「文件在哪」如实告诉用户，
/// 而 store 的读方法只返回内容、不暴露路径。两处转义规则必须一致，否则展示的路径
/// 会指向一个不存在的文件——所以两边用同一套 `[A-Za-z0-9_-]` 之外按 UTF-8
/// `%xx` 转义的规则，并在这里写明"改一处必须同步另一处"。
String encodedSourceFileName(String key) {
  if (key.isEmpty) return key;
  return key.replaceAllMapped(
      RegExp(r'[^A-Za-z0-9_-]'),
      (match) => utf8
          .encode(match[0]!)
          .map((byte) => '%${byte.toRadixString(16).padLeft(2, '0')}')
          .join());
}

/// 从源文件文本里静态读出它声明的 `key`。
///
/// 为什么要在安装前单独读一遍：`JsSources.install` 只返回装好的 key，**装完之后
/// 才发现 key 不对就已经写盘了**。更新前先比对 key，才能做到「不一致就一个字节
/// 都不写」。解析方式与 `JsSources` 的安装流程一致：先静态找类名，再读类里的
/// `key = '...'` 字段——这里用正则取第一处，够用且不建引擎。
///
/// 读不出返回 null（源文件格式不对 / 没有声明 key），由调用方按「无法更新」处理。
String? declaredJsSourceKey(String jsText) {
  // 与 `js_source/sources.dart` 的 `_classNameOf` 同一形态；这里只用于定位后续
  // 字段，类名本身不参与判断。
  if (!RegExp(r'class\s+\w+\s+extends\s+ComicSource').hasMatch(jsText)) {
    return null;
  }
  for (final pattern in _jsSourceKeyPatterns) {
    final key = pattern.firstMatch(jsText)?.group(1)?.trim();
    if (key != null && key.isNotEmpty) return key;
  }
  return null;
}

/// 源里 `key` 字段的两种常见写法：`key = 'x'` 与 `get key => 'x'`。
final List<RegExp> _jsSourceKeyPatterns = <RegExp>[
  RegExp(r"""key\s*=\s*['"`]([^'"`\n]+)['"`]"""),
  RegExp(r"""get\s+key\s*(?:\(\s*\))?\s*=>\s*['"`]([^'"`\n]+)['"`]"""),
];

/// 是否是可直接请求的 http(s) 地址。
///
/// 只认 http/https：`JsSourceRecord.url` 来自源文件，是**不可信输入**，拼进 Dio
/// 之前必须过一次协议白名单，别让它变成 `file://` 之类的本地读取。
bool isHttpUrl(String value) {
  final uri = Uri.tryParse(value.trim());
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

/// 下载一个源文件（`JsSourceRecord.url` 指向的 `.js`）。
///
/// 单独的顶层函数是为了能在测试里整体替换：真实实现要走网络，而本仓的源更新
/// 目前没有可脱网验证的固定地址。
Future<String> fetchSourceText(String url) async {
  final fetcher = debugSourceFetcher;
  if (fetcher != null) return fetcher(url);
  final response = await Dio().get<String>(
    url,
    options: Options(
      responseType: ResponseType.plain,
      // 版本检查必须拿新内容，不能吃缓存。
      headers: const {'cache-time': 'no'},
      receiveTimeout: const Duration(seconds: 30),
    ),
  );
  final data = response.data;
  if (response.statusCode != 200 || data == null || data.trim().isEmpty) {
    throw StateError('下载源文件失败（HTTP ${response.statusCode}）');
  }
  return data;
}

/// 测试用：替换 [fetchSourceText] 的实现；传 null 恢复真实网络。
@visibleForTesting
Future<String> Function(String url)? debugSourceFetcher;

/// 源入口行上的**版本文字**（标题行里那个小徽章的内容）。
///
/// ## 三种来源，各有各的理由
///
/// - **JS 源**：安装索引里源自己声明的 `version`（与 venera 的版本徽章同一来源），
///   走 `jsSourceRecordFor` 只查索引、不建引擎；
/// - **内置源**：没有"源版本"这个概念（它是随应用发版的内置实现），显示**应用自身
///   版本**——这正是用户想知道的那个版本（"我的 Picacg 实现是哪一版"）；
/// - **索引还没装载完**：如实说「未装载」，不显示 `0.0.0`；声明了但为空的版本号说
///   「未知版本」。
///
/// ⚠️ 内置源的版本由调用方通过 [builtInVersion] 传入，而不是在这里 import 设置页：
/// `components/` 不该反向依赖页面层。两页共用同一个 `packageVersion` 缓存
/// （`comic_sources_settings.dart` 的 `primePackageVersion`）。
String sourceVersionOf(
  ComicSource source, {
  required String builtInVersion,
}) {
  if (ComicSource.builtIn.contains(source)) return builtInVersion;
  final record = jsSourceRecordFor(source.key);
  if (record == null) return '未装载';
  return record.version.trim().isEmpty ? '未知版本' : record.version.trim();
}

/// 版本号比较（`JsSourceRecord.version` ↔ 远端声明的版本）。///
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
    final l = i < left.length ? left[i] : '0';
    final r = i < right.length ? right[i] : '0';
    final ln = int.tryParse(l);
    final rn = int.tryParse(r);
    if (ln != null && rn != null) {
      if (ln != rn) return ln - rn;
      continue;
    }
    final cmp = l.compareTo(r);
    if (cmp != 0) return cmp;
  }
  return 0;
}

// ── 动作实现：两个页面共用一份 ──────────────────────────────────────────────

/// 一个源在**管理类页面**（设置 → 漫画源、账号管理）里的动作实现。
///
/// ## 为什么抽到这里
///
/// 「编辑 / 更新 / 删除 / 启用」四种动作背后是同一串状态：`JsSources` 索引、
/// 「不再提示」偏好（[ConfirmSkipped]）、页面忙碌标志、SnackBar 通道、展开集合。
/// 两个页面各自复制一份的实现必然会在某一版里漂移——最典型的是确认文案与
/// 「不再提示」读写各改一半。这里只保留**一份**，页面通过构造函数注入自己的
/// 差异（提示怎么弹、忙碌怎么变、哪个源要刷新）。
///
/// ## 页面需要做什么
///
/// 1. 建一个实例，**在 State 存活期间复用同一个**（确认偏好缓存就在实例里）；
///    换页/销毁时 dispose。
/// 2. 把 [onBusyChanged] / [onMessage] / [onChanged] 接到自己的 setState 与
///    ScaffoldMessenger 上——本类不碰 `BuildContext`（除了弹确认框时需要）。
///
/// ## 为什么确认对话框要 `BuildContext`
///
/// `showDialog` 必须挂在一个 Navigator 上；用哪个 context 决定弹在哪一层。所以
/// 弹框的方法都要求调用的时候现传 context（页面在 `build` 后的回调里一定有）。
class SourceActions {
  SourceActions({
    required this.onBusyChanged,
    required this.onMessage,
    required this.onChanged,
    this.refreshOnRemoveSourceKey,
  });

  /// 忙碌态变化（null 表示"这次操作结束了，恢复空闲"）。
  final void Function(bool busy)? onBusyChanged;

  /// 一条要展示给用户的提示。
  final void Function(String message) onMessage;

  /// 源集合或登录态发生了本页需要重画的变化。
  final VoidCallback? onChanged;

  /// 删除源之后回调，参数是被删的源 key（调用方据此清理自己的展开集合等）。
  final void Function(String sourceKey)? refreshOnRemoveSourceKey;

  /// 页面当前忙不忙（防止并发点击）。由页面自己维护，本类只读。
  bool Function()? isBusy;

  /// 「不再提示」的当前状态。
  ///
  /// 初始值由 [loadConfirmSkipped] 从 settings 同步读一次：这是长列表，每个源入口
  /// 行都要读它，放进 build 里逐项解析会比「一次读一个字符串」贵得多。
  ConfirmSkipped confirmSkipped = const ConfirmSkipped();

  /// 一次性从 settings 读入「不再提示」。页面 `initState` 调一次。
  void loadConfirmSkipped() {
    confirmSkipped = ConfirmSkipped.fromSettings(appdata.settings);
  }

  /// 页面的忙碌门禁：[function] 执行期间置忙，条件见 [isBusy]。
  Future<void> perform(Future<void> Function() function) async {
    if (isBusy?.call() ?? false) return;
    onBusyChanged?.call(true);
    try {
      await function();
    } catch (error) {
      onMessage('操作失败：$error');
    } finally {
      onBusyChanged?.call(false);
    }
  }

  void _message(String message) => onMessage(message);

  /// 供页面内部在设置项保存失败等场合借用同一条提示通道。
  ///
  /// 为什么暴露：账号页与漫画源页都要把 [SourceSettingsList] 的 `onSaveError` 接到
  /// 自己的 SnackBar 上；走同一个入口，两页的提示文案与展示方式就不会分叉。
  void showMessageForPage(String message) => _message(message);

  /// 自定源的账号区：登录行 +（已登录时的）退出登录行。
  ///
  /// ## 为什么这一块要放在动作层
  ///
  /// 用户 2026-12-10 明确要求账号页的自定源"直接换为 设置-漫画源 页的全部样式"，
  /// 「登录 >」正是那一块里的一行。两页各写一遍必然在副标题文案 / 已登录判据上
  /// 分叉（"已登录：xxx" vs "已登录"这种差异最难发现）。所以只有一份。
  ///
  /// ## 三条判据（全部来自 `js_source_login_page.dart` 的共用函数）
  ///
  /// 1. **该不该给登录入口**看 [sourceHasLoginEntry]，**不是** `source.account`：
  ///    JS 源的 [AccountConfig] 是无条件挂上的，拿它判断等于「每个 JS 源都有登录
  ///    能力」——`happy.js` / `hcomic.js` / `hitomi.js` 这类根本没声明 `account`
  ///    的源，过去就是因此冒出「登录 > 未登录」。没有能力的源**连这一行都不画**
  ///    （不是画一行禁用的：用户会以为"只是暂时点不了"）。
  /// 2. **已登录一定显示**（[sourceShowsAccountEntry]）：哪怕索引里已经没有该源的
  ///    账号能力声明（老索引、或源在新版本里删了 `account`），也必须留一个能退出
  ///    登录的地方——凭据还在、界面却假装没有账号区，等于把人锁在外面。
  /// 3. 两页监听同一源的操作状态。退出期间保留进度反馈，直到本地清理完成。
  Widget loginTile(
    BuildContext context,
    ComicSource source, {
    VoidCallback? onChanged,
  }) {
    return ListenableBuilder(
      listenable: jsAccountOperations,
      builder: (context, _) {
        final busy = jsAccountOperations.isBusy(source.key);
        final loggedIn = sourceAccountLoggedIn(source);
        final unverified = sourceHasUnverifiedCookies(source);
        final name = source.data['name']?.toString() ?? '';
        final status = loggedIn
            ? (name.isEmpty ? '已登录' : '已登录：$name')
            : (unverified ? '登录状态未验证' : '未登录');
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (sourceHasLoginEntry(source))
              ListTile(
                leading: Icon(loggedIn
                    ? Icons.account_circle_outlined
                    : Icons.login_outlined),
                title: const Text('登录'),
                subtitle: Text(status),
                trailing: const Icon(Icons.chevron_right),
                enabled: !busy,
                onTap: () async {
                  if (jsAccountOperations.isBusy(source.key)) return;
                  await openSourceLoginPage(context, source, onChanged: onChanged);
                },
              )
            else if (loggedIn || unverified)
              ListTile(
                leading: const Icon(Icons.account_circle_outlined),
                title: Text(status),
              ),
            if (loggedIn || unverified || busy)
              ListTile(
                leading: busy
                    ? const SizedBox.square(dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.logout),
                title: Text(busy
                    ? '正在处理账号…'
                    : (unverified ? '清除 Cookie' : '退出登录')),
                enabled: !busy,
                onTap: () async {
                  if (jsAccountOperations.isBusy(source.key) ||
                      (isBusy?.call() ?? false)) {
                    return;
                  }
                  try {
                    await logoutSourceAccount(source);
                  } catch (error) {
                    if (context.mounted) _message('退出失败：$error');
                  } finally {
                    if (context.mounted) onChanged?.call();
                  }
                },
              ),
          ],
        );
      },
    );
  }

  /// 删除 / 停用前的通用二次确认（不支持「不再提示」的场合用它，如清 Cookie）。
  Future<bool> confirm(
    BuildContext context,
    String title,
    String message, {
    String confirmLabel = '确认',
  }) async =>
      await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
                title: Text(title),
                content: Text(message),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: Text(confirmLabel)),
                ],
              )) ==
      true;

  /// 记下「不再提示」并落盘。
  ///
  /// ## 为什么**不 await**（调用方执行 `unawaited(skipConfirm(kind))`）
  ///
  /// 「不再提示」只是一个偏好，用户真正等的是**这次操作本身**（删源 / 停用）。
  /// settings 的写盘走 `SettingsCommitCoordinator` 的串行队列，还会先读一次权威
  /// 设置文件；把操作押在它后面，等于让「点确定 → 源消失」多等一次磁盘往返，
  /// 慢磁盘上可感知。这里改成"内存先生效、落盘异步"，代价是写盘失败时那句提示
  /// 可能丢（下次多弹一次确认），完全可以接受。
  ///
  /// 失败只记日志、不打断用户：一次已成功的停用不该被报成"操作失败"。
  Future<void> skipConfirm(ConfirmKind kind) async {
    // 内存立即生效：同一帧内再触发同类确认时 [ConfirmSkipped] 已经是新状态。
    confirmSkipped = confirmSkipped.withSkipped(kind);
    onChanged?.call();
    try {
      final next = ConfirmSkipped.encodeSkipped(confirmSkipped.skipped);
      await ComicSourcePreferences.save({confirmPreferenceIndex: next});
    } catch (error) {
      Log.warning('漫画源', '保存「不再提示」失败：$error');
    }
  }

  /// 确认类操作的统一入口：[kind] 已被「不再提示」时直接放行，否则弹对话框。
  ///
  /// 对话框里有「不再提示」勾选框；勾上并确认后立刻**异步**落盘（见 [skipConfirm]），
  /// 下一次同类操作不再弹。这个函数只回"用户是不是点了确认"，不修改任何源状态——
  /// 真正的停用 / 删除由调用方自己做，这样"哪些操作值得等"由调用方决定。
  Future<bool> confirmOnce(
    BuildContext context, {
    required ConfirmKind kind,
    required String title,
    required String message,
    String confirmLabel = '确定',
  }) async {
    if (isConfirmSkipped(kind, confirmSkipped)) return true;
    var skip = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: Text(title),
          // 说明文字 + 「不再提示」勾选：勾选框与正文放在同一个 content 里，
          // 动作按钮保持 Material 的固定顺序（取消在左、确定在右）。
          //
          // ⚠️ 必须可滚动：320dp 宽 + 2× 字号时，正文（两三行中文）加勾选框行会
          // 超过对话框的可用高度，`Column` 直接溢出 78px（实测）。`AlertDialog`
          // 的 content 不做滚动，这里自己包一层。
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(message),
                const SizedBox(height: 8),
                InkWell(
                  onTap: () => setDialogState(() => skip = !skip),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        Checkbox(
                          value: skip,
                          visualDensity: VisualDensity.compact,
                          onChanged: (value) =>
                              setDialogState(() => skip = value ?? false),
                        ),
                        Expanded(child: Text(promptTextFor(kind))),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(confirmLabel)),
          ],
        ),
      ),
    );
    if (confirmed != true) return false;
    if (skip) unawaited(skipConfirm(kind));
    return true;
  }

  /// 启用 / 停用一个源。
  ///
  /// 停用要确认：源码里会调 `OnlineDownloadManager.pauseSource`，正在联网下载的
  /// 章节会停住（账号、设置、离线资料都保留，重新启用后可手动继续）。
  Future<void> setSourceEnabled(
    BuildContext context,
    ComicSource source,
    bool enabled, {
    bool Function()? isBusyOverride,
  }) async {
    if (enabled) {
      await perform(() => ComicSourcePreferences.setEnabled(source, true));
      return;
    }
    final ok = await confirmOnce(
      context,
      kind: ConfirmKind.disableSource,
      title: '停用「${source.name}」？',
      message: disableSourceConfirmMessage(source.name),
    );
    if (!ok) return;
    await perform(() => ComicSourcePreferences.setEnabled(source, false));
  }

  /// 删除一个自定源：只删该源的安装文件与内存注册，**不动任何本地内容**。
  ///
  /// 删除用的是既有的 `JsSources.remove`（删 `.js` / `.data` / 该源 cookie 目录 +
  /// 从索引移除 + 释放引擎），再 `refreshJsSourceRegistrations` 把来源列表里的
  /// 那一项摘掉，免重启。下载的漫画在下载目录、收藏 / 历史在各自数据库，都不归
  /// 源文件管，所以对话框里把这一点写死，避免用户以为「删源 = 清空收藏」。
  Future<void> removeSource(BuildContext context, ComicSource source) async {
    final record = jsSourceRecordFor(source.key);
    if (record == null) {
      _message('该源的安装信息缺失，无法删除');
      return;
    }
    final ok = await confirmOnce(
      context,
      kind: ConfirmKind.removeSource,
      title: '删除源「${source.name}」',
      message: removeSourceConfirmMessage(record.name),
      confirmLabel: '删除',
    );
    if (!ok) return;
    await perform(() async {
      await JsSources.remove(record.key);
      ComicSource.refreshJsSourceRegistrations(); // 热注册，免重启。
      refreshOnRemoveSourceKey?.call(source.key);
      onChanged?.call();
      _message('已删除源「${record.name}」');
    });
  }

  /// 编辑一个自定源的 `.js` 源文件。
  ///
  /// ## 为什么是「查看源码」而不是 venera 那样原地改
  ///
  /// venera 提供 `_EditFilePage` 直接改文件、退出时写回。本仓的 `.js` 并不是"用户
  /// 手写的配置"，而是**一支要装进引擎再重新解析的源**：改完必须重装（重新读取
  /// key / version / settings / account 元信息、重建索引），否则源文件与索引里的
  /// 元信息立刻不一致（典型症状：版本号变了但界面还是旧版本、设置面板按旧声明画）。
  /// 现在没有「重装同一 key 的已装源」入口，所以这里只把源码与安装路径如实展示，
  /// 并说明改动方式 —— **不做一个保存后必然让索引失真的编辑器**。
  Future<void> showSourceCode(BuildContext context, ComicSource source) async {
    final jsKey = jsKeyOfSourceKey(source.key);
    final store = JsSources.store;
    if (jsKey == null || store == null) {
      _message('该源的存储尚未初始化');
      return;
    }
    final file = '${store.rootDir.path}${Platform.pathSeparator}'
        '${encodedSourceFileName(jsKey)}.js';
    final text = await store.readSource(jsKey);
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final colorScheme = Theme.of(dialogContext).colorScheme;
        // 源码可能几百 KB：包一层可滚动的只读文本区，不塞进 SelectableText 直接
        // 渲染（大文件一次性排版会卡）。
        final preview = (text ?? '').split('\n').take(40).join('\n');
        return AlertDialog(
          title: Text('${source.name} 的源文件'),
          content: SizedBox(
            width: 560,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(file,
                    style: TextStyle(fontSize: 12, color: colorScheme.outline)),
                const SizedBox(height: 4),
                Text(
                  text == null
                      ? '源文件读取失败（可能已被删除），建议重新安装该源。'
                      : '共 ${text.length} 字符；下面是前 40 行。',
                  style: TextStyle(fontSize: 12, color: colorScheme.outline),
                ),
                const SizedBox(height: 8),
                if (preview.isNotEmpty)
                  Flexible(
                    child: SingleChildScrollView(
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: SelectableText(
                          preview,
                          style: const TextStyle(
                              fontFamily: 'monospace', fontSize: 11),
                        ),
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                const Text(
                  '修改源请用新版本文件重新安装（JS 自定义源 → 从文件导入）：'
                  '直接改文件不会更新安装索引里的版本号与能力声明，'
                  '界面会继续显示旧信息。',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('关闭')),
          ],
        );
      },
    );
  }

  /// 从 URL 安装一个源（venera 顶部添加区的「URL + ✓」）。
  ///
  /// ## 为什么走 [perform]
  ///
  /// 下载与安装都要建 JS 引擎，慢则在几秒量级；页面的忙碌门禁同时挡住重复点击
  /// 与「检查更新」这类会改索引的并发操作。失败时不静默：`perform` 会把异常换成
  /// 「操作失败：…」提示（[fetchSourceText] 抛的文案已经带 HTTP 状态）。
  ///
  /// ## 与「更新」的区别
  ///
  /// 这里是**安装**：同 key 会静默覆盖（与 venera 的「重新加载」同一语义），这正是
  /// 用户手填 URL 想要的。安装成功后清空输入框并刷新列表。
  Future<void> installSourceFromUrl(
    BuildContext context,
    TextEditingController controller,
  ) async {
    final url = controller.text.trim();
    if (!isHttpUrl(url)) {
      _message('请输入有效的 .js 源地址（http/https）');
      return;
    }
    // 源是第三方代码：安装前必须让用户知道它能做什么。与「从文件导入」同一段文案
    // （`JsSourcesPage`），避免同一个风险在两处用两种说法。
    if (!await confirm(
      context,
      '安装 JS 源',
      '将从以下地址下载并安装源：\n$url\n\n'
          'JS 源是第三方代码，可访问网络并读写本源的存储。只安装你信任的源。',
      confirmLabel: '安装',
    )) {
      return;
    }
    await perform(() async {
      final text = await fetchSourceText(url);
      final key = await JsSources.install(text, sourceUrl: url);
      if (key == null) throw StateError('源安装失败（格式不对或引擎初始化失败），见日志');
      ComicSource.refreshJsSourceRegistrations(); // 热注册，免重启。
      if (controller.text.trim() == url) controller.clear();
      onChanged?.call();
      _message('已安装：${JsSources.index[key]?.name ?? key}');
    });
  }

  /// 「使用配置文件」：选本地 `.js` 安装。
  ///
  /// 实现住在 `JsSourcesPage`（它是"导入 + 管理已装源"的归宿），本方法只负责
  /// 打开它并在返回后刷新——**不复制**文件选择与安装逻辑，避免两处对同一种风险
  /// （第三方代码）写出两种提示。
  Future<void> importSourceFromFile(
    BuildContext context, {
    VoidCallback? onChanged,
  }) async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const JsSourcesPage()),
    );
    onChanged?.call();
  }

  /// 批量检查更新（venera 的「检查更新」按钮）。
  ///
  /// ## 三种返回（与 venera `checkComicSourceUpdate` 同语义）
  ///
  /// - 本机没有源的 / 没有可更新 → 提示「已是最新」；
  /// - 网络或仓库格式错误 → 提示「网络错误」并附原因；
  /// - 有 N 个可更新 → 弹框列出 `名字: 当前 → 新版本`，确认后逐条升级。
  ///
  /// ## 为什么逐条升级而不是整批失败即止
  ///
  /// 仓库里 30 多个源，一个源的新版本坏掉（文件 404 / key 变了）不该让另外 29 个
  /// 也升不了。每条失败单独计数并在最后汇总，成功的立刻生效。
  ///
  /// [onChanged] 在**任何一条**装成功后调用一次，页面据此重画版本徽章。
  Future<void> checkSourceUpdates(
    BuildContext context, {
    VoidCallback? onChanged,
  }) async {
    await perform(() async {
      final installed = <String, String>{
        for (final record in JsSources.index.values) record.key: record.version,
      };
      // 名字带 `Repository` 是为了与上面这个同名方法区分：本文件里的
      // `checkSourceUpdates` 是「用户点按钮 → 弹框 → 逐条升级」的交互，而
      // `foundation/source_repository.dart` 里的同名函数只做「比对并返回结果」。
      final result = await repository.checkSourceUpdates(
        installedVersions: installed,
        listUrl: readSourceListUrl(),
      );
      if (!context.mounted) return;
      if (result.status < 0) {
        _message('网络错误：${result.error ?? '无法获取源仓库'}');
        return;
      }
      if (result.status == 0) {
        _message(installed.isEmpty ? '还没有安装任何源' : '已是最新版本');
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text('发现 ${result.status} 个源可更新'),
          // 源可能有几十个：用可滚动列表，别让对话框撑出屏幕。
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final key in result.keys)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(
                        '${result.updates[key]!.entry.displayName}：'
                        '${result.updates[key]!.currentVersion} → '
                        '${result.updates[key]!.nextVersion}',
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('稍后'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('更新'),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;
      await _applySourceUpdates(
        result,
        onChanged: onChanged,
      );
    });
  }

  /// 逐条下载并覆盖安装 [check] 里的可更新源。
  ///
  /// 复用 [updateSource] 的同一套安装语义（`JsSources.install` 同 key 覆盖 +
  /// 新文件声明的 key 必须与旧的相同），但这里是批量：单个失败不中断整批。
  Future<void> _applySourceUpdates(
    SourceUpdateCheck check, {
    VoidCallback? onChanged,
  }) async {
    final listUrl = readSourceListUrl();
    var updated = 0;
    final failures = <String>[];
    for (final key in check.keys) {
      final info = check.updates[key]!;
      final record = JsSources.index[key];
      if (record == null) continue; // 检查期间被删掉了
      final uri = info.entry.downloadUrl(listUrl);
      if (uri == null) {
        failures.add('${info.entry.displayName}（仓库没给可用的下载地址）');
        continue;
      }
      try {
        final text = await fetchSourceText(uri.toString());
        // key 校验与单个更新同一口径：新版本声明了别的 key 就拒绝，否则会在
        // 「更新 A」时多装出一个 B（旧 A 还在，列表里出现两个同名源）。
        final declaredKey = declaredJsSourceKey(text);
        if (declaredKey == null || declaredKey != key) {
          failures.add(
              '${info.entry.displayName}（新版本声明的 key 是「${declaredKey ?? '无'}」，已跳过）');
          continue;
        }
        final installed = await JsSources.install(text, sourceUrl: uri.toString());
        if (installed == null) {
          failures.add('${info.entry.displayName}（安装失败）');
          continue;
        }
        updated++;
        onChanged?.call();
      } catch (error) {
        failures.add('${info.entry.displayName}（$error）');
      }
    }
    ComicSource.refreshJsSourceRegistrations(); // 热注册，免重启。
    onChanged?.call();
    final message = StringBuffer();
    message.write(updated > 0 ? '已更新 $updated 个源' : '没有源更新成功');
    if (failures.isNotEmpty) {
      message.write('；${failures.length} 个失败：${failures.join('、')}');
    }
    _message(message.toString());
  }

  /// 更新一个自定源：检查更新并重装。
  ///
  /// 更新地址只有一个来源——安装时记下的 `JsSourceRecord.url`（venera 同名字段）。
  /// 没有它就没有可用的下载地址，这时**如实说明**，不去猜仓库、不去拼地址。
  /// 重装走 `JsSources.install`：同 key 覆盖即「升级」，源数据（`.data`）不动；
  /// 新文件重新解析出 key 与旧 key 不同时拒绝替换，避免把没装上的内容留在磁盘上。
  Future<void> updateSource(BuildContext context, ComicSource source) async {
    final record = jsSourceRecordFor(source.key);
    if (record == null) {
      _message('该源的安装信息缺失，无法更新');
      return;
    }
    final url = record.url.trim();
    if (!isHttpUrl(url)) {
      _message('该源没有声明更新地址（URL），无法在线更新');
      return;
    }
    await perform(() async {
      final text = await fetchSourceText(url);
      final previous = JsSources.index[record.key];
      // 更新语义是「同一 key 的新文件覆盖旧文件」（与手工重装一致，`JsSources.install`
      // 对同 key 就是静默覆盖）。
      //
      // ⚠️ 这里**不传** `refuseExistingKey`：那会把"升级"变成"key 冲突"。但默认
      // 覆盖还留着一个坑——新文件声明的 key 与旧文件不同时，install 会把它当成
      // **另一个源**装进来，旧源原样留着，用户会看到两个同名（不同 key）的源。所以
      // 先看新文件自己声明的 key：不一致就整体拒绝，一个字节都不写。
      final declaredKey = declaredJsSourceKey(text);
      if (declaredKey == null) {
        throw StateError('新版本里找不到 extends ComicSource 的源类，已取消');
      }
      if (declaredKey != record.key) {
        throw StateError(
            '新版本声明的 key 是「$declaredKey」，与当前源「${record.key}」不一致，已取消');
      }
      final key = await JsSources.install(text, sourceUrl: url);
      if (key == null) throw StateError('新版本安装失败，原源保持不变');
      ComicSource.refreshJsSourceRegistrations();
      final updated = JsSources.index[key] ?? previous;
      onChanged?.call();
      _message('已更新到 v${updated?.version ?? ''}');
    });
  }

  /// 标题行上的「编辑」按钮做什么。
  ///
  /// - 自定源（JS 源）：展示源文件位置与前 40 行源码 + 修改方式（见 [showSourceCode]
  ///   里"为什么不是原地编辑"）；
  /// - 内置源：**不做假动作**，直接说明它由应用内置、没有可编辑的源文件，需要时
  ///   给一条通往关联页面管理的路（内置源的域名 / 排序在那一页）。
  ///
  /// ⚠️ 内置源标题行现在不画三个按钮（2026-12-09 用户要求），所以内置源分支在
  /// 正常路径上走不到；保留它是防御而不是活路径——入口若将来重新加回内置源，
  /// 这里的行为仍然是对的。
  Future<void> editSource(BuildContext context, ComicSource source) async {
    if (!ComicSource.builtIn.contains(source)) {
      await showSourceCode(context, source);
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('${source.name} 是内置源'),
        content: const Text(
          '内置源由应用内置，没有可编辑的源文件，因此不需要编辑或更新。\n\n'
          '它的关联页面（探索 / 分类 / 网络收藏的可见性与顺序）可以在'
          '「关联页面可见性与顺序」里调整。',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('关闭')),
        ],
      ),
    );
  }
}
