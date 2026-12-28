// 自定源（JS 源）的登录入口 —— 只是一层薄封装，真正的页面是 `LoginPage`。
//
// ## 2026-12-11：中间那层「登录方式选择页」已删除
//
// 旧实现：漫画源页 / 账号页点「登录」→ **本文件的 `JsSourceLoginPage`**（一行
// 「网页登录」、一行「粘贴 Cookie 登录」）→ 再点其中一行才进 `LoginPage` 表单。
// 用户反馈「我们的点进去就是右边那样，多一级界面」「而且我们的内置源也不是这样啊」
// ——内置源（Picacg / JM）点「登录」是**直接**进表单；venera 也是：`comic_source_page`
// 的 `Log in` 一行 `context.to(() => _LoginPage(...))`，一页里按源声明组合渲染
// 账密 / Cookie / 网页链接（`_LoginPage` 的 `if (config.cookieFields == null)` 闸只
// 在**没有** Cookie 字段时才画账密框）。
//
// 所以现在「登录」直接推到 [LoginPage]：能力解析、表单组合、三种提交路径（账密 /
// Cookie / 网页）全部收敛在那一个页面里（规则是纯函数 `buildLoginFormPlan`，单测
// 直接断言）。本文件只剩几件共用的事：
//   1. [sourceAccountLoggedIn]：「这个源现在登没登」的统一判据；
//   2. [sourceHasLoginEntry] / [sourceShowsAccountEntry]：「该不该给一个登录入口」
//      / 「账号区该不该显示」的统一判据（两页共用，避免一边给入口、一边当它不存在）；
//   3. [openSourceLoginPage]：统一的跳转 + 收尾（设置页 / 账号页 / 其它入口都调它，
//      避免三处各写一套导航与登录后同步）；
//   4. [logoutSourceAccount]：统一的「退出登录」（两页共用，语义与内置源一致）。
// [JsSourceLoginPage] 保留为**兼容壳**（旧路由 / 旧测试仍引用它），内部就是
// [LoginPage]，行为与新的直达路径完全一致。

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/host/host_cookie.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/explore/explore_snapshot_store.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/pages/accounts/account_operation_scope.dart';
import 'package:picakeep/pages/accounts/login_page.dart';

/// 这个源的账号区是否该按「已登录」显示。
///
/// ## 为什么不复用账号页的私有判据
///
/// 判据很短：本地镜像 `isLoggedIn`（只读 `data['token']`）**或** 源自己 `.data` 里的
/// `account` 键存在（= 源侧 `isLogged()` 为真）。两处各留一份是因为 import 方向只能
/// 是「设置页 → 账号页」这一条：把判据下放成账号页的公开函数会让账号页反过来被设置页
/// 依赖，等于在 foundation 之外造第二套依赖方向。
///
/// ⚠️ 只影响**显示口径**，不动 `ComicSource.isLoggedIn` 的既有语义。
bool sourceAccountLoggedIn(ComicSource source) {
  if (source.isLoggedIn) return true;
  final jsKey = jsKeyOfSourceKey(source.key);
  if (jsKey == null) return false;
  // 源的实例数据里 `account` 有值 = 源自己认为登着（源里 `isLogged()` 的同一判据）。
  return JsSources.dataOf(jsKey)['account'] != null;
}

/// 该不该给这个源一个「登录」入口。
///
/// ## 判据为什么不能只看 `source.account != null`
///
/// `account == null` 只能拦住内置源 / 声明式源：JS 源的 [AccountConfig] 是
/// `refreshJsSourceRegistrations` **无条件挂上**的（对每个 JS 源都调
/// `_jsAccountConfig`），所以它对「源有没有登录能力」零信息量——`happy.js` /
/// `hcomic.js` / `hitomi.js` 这类**根本没声明 `account` 对象**的源，过去全部显示
/// 「登录 > 未登录」，用户问「这三个的登录没有吗」就是这么来的。
///
/// 真实声明在安装索引（[JsSources.index]）里，有两个字段，**必须一起看**：
/// 1. `JsSourceRecord.account`：安装期读到的账号能力元信息（新装的源才有）；
/// 2. `JsSourceRecord.declaredCapabilities`：安装期登记的能力位，源声明了 `account`
///    对象才含 `'account'`。
///
/// 第 2 条正是**老安装**的兜底：能力位与 `account` 元信息是同一次安装、同一段探测
/// 代码写下的（见 `JsSources.install` 的 `capabilityNames`），所以「能力位里没有
/// `account`」就是「那次安装时源确实没有 account 对象」的明确证据——不需要再为它
/// 异步探测一次，老源也不会被误藏。
///
/// ## 为什么「未知」一律当作有
///
/// 索引还没装载 / 查不到这条记录 / 能力位整个是空数组（异常安装、极老索引）时，
/// 我们**不知道**源有没有登录能力。此时宁可多给一个点进去有说明的入口，也不能把
/// 真有登录能力的老源藏掉——后者用户完全没有出路（连登录页都进不去）。
///
/// ⚠️ 本函数在**列表 build 路径**上被调用（设置页 / 账号页每个源一行），所以必须
/// 纯内存：不能在这里调 `runtimeFor` / `accountCapabilityFor`（那会为几十个源批量
/// 建引擎，见 77 号计划 §10 的懒探测设计）。
bool sourceHasLoginEntry(ComicSource source) {
  // 内置源没有 account 配置 = 没有登录；声明式源当前也不支持账号。
  if (source.account == null) return false;
  final jsKey = jsKeyOfSourceKey(source.key);
  // 内置源：account 非 null 就是有登录（Picacg / JM / E-Hentai / …）。
  if (jsKey == null) return true;
  final record = JsSources.index[jsKey];
  if (record == null) return true; // 索引未装载 / 记录缺失：未知，别误藏
  if (record.account != null) return true; // 安装期登记过账号能力
  final capabilities = record.declaredCapabilities;
  if (capabilities.isEmpty) return true; // 连能力位都没登记：未知，别误藏
  return capabilities.contains('account');
}

/// 已保存但尚未确认身份的旧 Cookie 也需要保留清理入口。
bool sourceHasUnverifiedCookies(ComicSource source) =>
    source.data['unverifiedCookies'] == true && !sourceAccountLoggedIn(source);

/// 即使新版源不再提供登录方式，仍允许清除旧的账号数据。
bool sourceShowsAccountEntry(ComicSource source) =>
    sourceHasLoginEntry(source) ||
    sourceAccountLoggedIn(source) ||
    sourceHasUnverifiedCookies(source);

/// 两页共用同一份协调器。操作跟随实际的提交和清理，离开页面不会提前解锁。
final jsAccountOperations = AccountOperationController();

/// 先等待源自己的退出，再清两套独立存储。即使源报错也尝试本地清理。
/// 仅 JS 源使用共用门禁，不改变内置源的操作范围。
Future<void> logoutSourceAccount(ComicSource source) async {
  final logout = source.account?.logout;
  if (logout == null) return;
  final jsKey = jsKeyOfSourceKey(source.key);
  if (jsKey == null) {
    await logout();
    ComicSource.notifyAvailabilityChanged(source.key);
    unawaited(_clearExploreSnapshots(source.key));
    await ComicSourceCheckIn.instance.synchronize(sourceKey: source.key);
    return;
  }
  await jsAccountOperations.execute<void>(source.key, () async {
    try {
      await logout();
    } finally {
      try {
        // 源自己的 logout 不一定清除导入的 account，残留时重启又会显示已登录。
        JsSources.dataOf(jsKey).remove('account');
        final store = JsSources.store;
        await Future.wait<void>([
          cookieJarFor(jsKey).deleteAll(),
          _clearWebviewCookies(),
          if (store != null) store.deleteDataValue(jsKey, 'account'),
        ]);
      } finally {
        ComicSource.notifyAvailabilityChanged(source.key);
        unawaited(_clearExploreSnapshots(source.key));
      }
    }
  }, operation: 'logout');
}

/// 清空 WebView 的 cookie（与 JS 源的 CookieJar 是两套独立存储，见
/// [logoutSourceAccount] 的说明）。
///
/// 只在移动端执行：桌面端 WebView 走独立窗口，`CookieManager` 的清理路径不同，
/// 且桌面调试场景下清空副作用更大。
Future<void> _clearWebviewCookies() async {
  if (!App.isMobile) return;
  try {
    await CookieManager.instance().deleteAllCookies();
  } catch (error) {
    Log.warning('JS源', '退出登录时清空 WebView cookie 失败：$error');
  }
}

/// 打开某个源的登录页（**直接就是表单页**，没有中间选择页）。
///
/// [onChanged] 在登录页关闭后回调，调用方据此重画标题行 / 资料区（不必依赖返回值：
/// 直接重读 [sourceAccountLoggedIn] 更可靠，Cookie 登录成功后源侧也会自己写 `account`）。
///
/// ## 为什么这里要做登录后的收尾
///
/// 登录成功意味着**身份变了**：磁盘上该源的探索快照不再可信（同一个源换个账号，
/// 快照里是上一个人的内容），按账号身份发起的「立即尝试签到」也要重新同步。
/// 放在这个共用入口里做，设置页、账号页、详情页「去登录」走的是同一条收尾，不会
/// 有哪一处漏掉。能力解析交给 [LoginPage] 自己（新装源是纯内存快路径，老源在里面
/// 才建一次引擎），这里先 await 只会让「点登录」多转一圈加载。
Future<bool> openSourceLoginPage(
  BuildContext context,
  ComicSource source, {
  VoidCallback? onChanged,
}) async {
  final ok = await Navigator.push<bool>(
    context,
    MaterialPageRoute(
        builder: (_) => LoginPage(
              source: source,
              operations:
                  isJsSourceKey(source.key) ? jsAccountOperations : null,
            )),
  );
  ComicSource.notifyAvailabilityChanged(source.key);
  // 清探索快照：那是**磁盘清扫**，失败没有业务后果（快照读取侧另有 contextDigest
  // 判废兜底），所以不 await——它只是顺手的磁盘卫生，不该拖住「登录页关掉后立刻
  // 刷新标题行」。⚠️ `ExploreSnapshotStore.instance` 首次访问会去问应用数据目录，
  // 没有路径提供者时会抛；异步化后这个异常不会传染给页面（之前同步 await 时，
  // 它会让后续的签到同步与 onChanged 全部跳过）。
  unawaited(_clearExploreSnapshots(source.key));
  await ComicSourceCheckIn.instance.synchronize(sourceKey: source.key);
  onChanged?.call();
  return ok == true;
}

/// 清掉某个源的探索快照（身份变了，磁盘上那份属于上一个身份）。
///
/// 吞掉异常并只写 debugPrint：快照是缓存，删不掉既不影响登录结果，也不影响后续
/// 读取（`load` 校验 `contextDigest`，身份不符的快照会自己失效）。
Future<void> _clearExploreSnapshots(String sourceKey) async {
  try {
    await ExploreSnapshotStore.instance.clearForSource(sourceKey);
  } catch (error) {
    debugPrint('清理探索快照失败（$sourceKey）：$error');
  }
}

/// 兼容壳：旧引用点进来就是**同一页表单**（不再是登录方式选择页）。
///
/// 为什么保留而不是直接删：设置页与账号页已改为调用 [openSourceLoginPage]，但历史
/// 路由、深层链接与既有测试仍可能引用本类型；做成 [LoginPage] 的薄壳既保住编译，
/// 也保住行为（不会再出现任何一级中间页面）。
class JsSourceLoginPage extends StatelessWidget {
  const JsSourceLoginPage({super.key, required this.source, this.onChanged});

  final ComicSource source;

  /// 兼容参数：本壳不自己导航，登录页关闭后由调用方（外层路由）刷新；保留它只为
  /// 旧调用点不必改签名。
  final VoidCallback? onChanged;

  @override
  Widget build(BuildContext context) => LoginPage(
        source: source,
        operations: isJsSourceKey(source.key) ? jsAccountOperations : null,
      );
}
