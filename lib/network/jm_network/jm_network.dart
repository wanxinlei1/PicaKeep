import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/app_dio.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/res.dart';

import 'jm_headers.dart';
import 'jm_image.dart';
import 'jm_parsing.dart';

export 'jm_headers.dart' show jmImgUA, getJmImgHeaders;
export 'jm_image.dart';
export 'jm_models.dart';
// 纯层的解析实现整体再导出一次；只有 `parseJmListBriefRaw` 例外 —— 它在下面
// 被包成带真实封面域的 `parseJmListBrief`（本模块既有的对外契约）。
export 'jm_parsing.dart' hide parseJmListBriefRaw;

/// 列表接口条目解析入口（**生产默认封面**）。
///
/// 为什么在本文件再包一层：纯层的 `parseJmListBrief` 不能读 `settings[86]`
/// （封面域），因此把封面构造做成注入参数、默认返回空串。但"解析出的 brief 带
/// 真实封面 URL"是本模块**既有对外契约**（既有回归测试直接断言封面含 id），
/// 不能因为内部拆分而削弱。故这里对外暴露的仍是带真实封面域的版本。
JmComicBrief parseJmListBrief(Map c, {bool withDesc = false}) =>
    parseJmListBriefRaw(c, withDesc: withDesc, coverUrlBuilder: getJmCoverUrl);

// 从 bytepluses 拉取加密域名清单用的两个节点（香港 + 新加坡）
const List<String> _domainUrls = [
  'https://rup4a04-c02.tos-cn-hongkong.bytepluses.com/newsvr-2025.txt',
  'https://rup4a04-c01.tos-ap-southeast-1.bytepluses.com/newsvr-2025.txt',
];

// 域名清单解密 secret（与 API 数据 secret kJmSecret 完全不同，勿混用）
const List<int> _domainSecret = [
  100,
  105,
  111,
  115,
  102,
  106,
  99,
  107,
  119,
  112,
  113,
  112,
  100,
  102,
  106,
  107,
  118,
  110,
  113,
  81,
  106,
  115,
  105,
  107,
];

/// 测试用：域名清单密文密钥。生产代码只通过 [_domainSecret] 字节使用；
/// 此处仅供单测构造合法密文，避免测试文件再硬编码一份密钥。
@visibleForTesting
String get jmDomainListSecretForTesting => String.fromCharCodes(_domainSecret);

// ── 5xx 换域重试参数（**只用于读请求 `_get`**）─────────────────────────────
//
// 为什么落在 `_get` 而不是 `app_dio.dart` 的 `RetryHttpClientAdapter`：
// 1) 5xx 在 dio 层的 `validateStatus` 之后才转成 `DioException`，IO adapter 的
//    catch 根本看不到（30 计划 §3.1 F7）；改 adapter 不生效，只有请求层能拦。
// 2) `logDio()` 每次调用都新建 adapter；真正共享的是 `sharedDownloadDio()`，
//    改共享层会把 JM 的瞬时抖动放大到其他源与下载链，回归面不可控。
// 因此按 JM 源隔离是唯一能把影响面限定在本源内的落点（30 计划 §4 P0-2）。
//
// **为什么 `_post` 不参与**（2026-11-29 lead 决策：收窄为读请求）：
// 1) 非幂等风险：JM 的 POST 含收藏 toggle（/favorite）、点赞 toggle（/like）、
//    发/回评论（/comment）。5xx 可能发生在服务端**已执行之后**，盲目重试会把
//    收藏/点赞反向切回、把评论发两遍——这是数据层面的错误，比一次失败更糟。
// 2) 业务失败语义：既有 round19 六源夹具用 HTTP 500 表示"业务失败"
//    （`test/round19_feedback_six_sources_workflow_test.dart` 的 `remote.fail`），
//    说明 JM 侧也可能用 5xx 表达业务错误；对这类响应重试等于重复执行业务操作。
// 3) 用户核心诉求是浏览/详情/章节这类读请求自动恢复（日志里 5xx 集中在
//    /chapter、/album），写操作失败仍走原有"一次失败 + 用户确认/手动重试"路径。
// 需要读请求之外的自动恢复时，另立计划（须先解决幂等键/去重）。
//
// 为什么最多 4 次：5xx 多为上游/Cloudflare 的分钟级抖动，1–2 次换域通常就恢复；
// 4 次对应计划验收口径（每个读请求最多 5 次尝试、总等待约 5.5s），再往上只会
// 让用户感到卡顿，并放大服务端压力与风控概率（30 计划 §8-1/§8-10）。**有上限，
// 不得无限重试**。
const Set<int> _retryableJmStatusCodes = {
  500, 502, 503, 504, 520, 521, 522, 524, //
};

/// 单次读请求内最多换域重试次数（不含首次请求）。
const int _maxJmDomainRetries = 4;

/// 第 1..4 次重试前的退避毫秒数；第 4 次沿用 2s 上限，不无限增长。
const List<int> _jmRetryBackoffMs = [500, 1000, 2000, 2000];

/// 清洗上游域名清单密文：只去掉**开头**的 UTF-8 BOM（`\uFEFF`）与空白。
///
/// 为什么只清开头：TOS 的 `newsvr-2025.txt` 实测是「1 个 BOM + 单行 base64」，
/// 密文内部不存在合法空白。若把中间空白也强洗，等于把"已损坏的密文"伪装成
/// 可解析，反而掩盖上游异常；只处理开头既够用又不会改动 base64 内容。
///
/// 幂等性：trim 一个前缀是幂等操作，`strip(strip(x)) == strip(x)`，重复调用
/// 不会继续吞内容（也不会吞掉尾随空白——那是密文的一部分，宁可让它解码失败
/// 并记录脱敏前缀，也不静默猜测）。
String stripJmDomainListPayload(String input) {
  var start = 0;
  while (start < input.length) {
    final code = input.codeUnitAt(start);
    if (code == 0xFEFF || code == 0x20 || code == 0x09 || code == 0x0A ||
        code == 0x0D) {
      start++;
    } else {
      break;
    }
  }
  return start == 0 ? input : input.substring(start);
}

/// 密文解析失败时的脱敏诊断信息：只记前 16 字节的十六进制与总长度，不落原文。
///
/// 原文是加密后的域名清单，本无敏感信息，但完整打印没有诊断价值且会刷日志；
/// 前 16 字节足够判断「是否带 BOM（ef bb bf）/ 是否被截断 / 是否压根不是密文」。
String _payloadPrefixForLog(String payload) {
  final bytes = utf8.encode(payload);
  final head =
      bytes.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
  final bom = payload.startsWith('\uFEFF') ? ' bom=true' : '';
  return 'len=${payload.length}$bom head(hex)=$head';
}

// ============================================================================
// JM 列表接口条目解析
// ============================================================================
//
// 解析实现已下沉到纯 Dart 的 `jm_parsing.dart`：本文件依赖 Flutter 与 base.dart，
// 解析留在本文件会让纯层测试无法用 `dart test` 运行。

class JmNetwork {
  JmNetwork._();

  static JmNetwork? _cache;

  factory JmNetwork() => _cache ??= JmNetwork._();

  late final CookieJarSql _cookieJar = CookieJarSql(
    '${App.dataPath}${Platform.pathSeparator}comic_source${Platform.pathSeparator}jm_cookies.db',
  );

  CookieManagerSql get _cookieManager => CookieManagerSql(_cookieJar);

  bool _performingLogin = false;
  // 本次 app 生命周期内是否已做过域名刷新（防 _get 404 自愈循环）
  bool _domainRefreshedThisSession = false;
  // 本次 app 生命周期内是否已做过启动域名重选（防重复探测）
  bool _domainSelectedThisSession = false;

  List<String> get _domains {
    // fallback 与 `lib/base.dart` 的 settings[85] 默认值共用 jm_headers.dart 的
    // 同一常量，避免两处各写一份再次漂移（30 计划 P0-1）。
    final raw = appdata.settings[85].trim();
    return (raw.isNotEmpty ? raw : kDefaultJmApiDomains)
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
  }

  int get _domainIndex {
    final idx = int.tryParse(appdata.settings[17]) ?? 0;
    return idx.clamp(0, _domains.length - 1);
  }

  String get _baseUrl => 'https://${_domains[_domainIndex]}';

  @visibleForTesting
  Dio Function(BaseOptions)? dioFactoryOverride;
  @visibleForTesting
  Future<List<String>> Function()? domainListOverride;
  Dio _dio(BaseOptions options) =>
      dioFactoryOverride?.call(options) ?? logDio(options);

  /// 测试用：把 5xx 换域重试的退避压成 0，避免用例真实等待。
  @visibleForTesting
  Duration Function(int retryIndex)? retryDelayOverride;

  static final Random _retryRandom = Random();

  bool _isRetryableJmStatus(int? status) =>
      status != null && _retryableJmStatusCodes.contains(status);

  /// 只换 URL 的 host（保留 path/query），供 5xx 重试切到下一个候选域名。
  String _requestUrlOnDomain(String url, String domain) {
    final uri = Uri.tryParse(url);
    if (uri == null || domain.isEmpty) return url;
    return uri.replace(host: domain).toString();
  }

  Duration _jmRetryDelay(int retry) {
    final override = retryDelayOverride;
    if (override != null) return override(retry);
    // 抖动 ±20%：多客户端/多请求同时撞 5xx 时错开重试，避免整齐打点更易被
    // 判定为异常流量（30 计划 §8-1）。
    final base =
        _jmRetryBackoffMs[(retry - 1).clamp(0, _jmRetryBackoffMs.length - 1)];
    final jitter = (base * 0.2 * (_retryRandom.nextDouble() * 2 - 1)).round();
    return Duration(milliseconds: base + jitter);
  }

  Future<void> _waitBeforeJmDomainRetry(
      int retry, int status, String fromDomain, String toDomain) async {
    LogManager.addLog(
      LogLevel.warning,
      'JmNetwork',
      'HTTP $status，换域重试 #$retry/$_maxJmDomainRetries：'
      '$fromDomain → $toDomain',
    );
    await Future<void>.delayed(_jmRetryDelay(retry));
  }

  /// 重试耗尽后的文案：必须包含重试次数与最后域名，便于用户与日志排查
  /// （30 计划 §4 P0-2 / §7 验收）。
  String _jmRetryExhaustedMessage(int status, int retries, String domain) =>
      '服务端错误 $status（已重试 $retries 次，最后尝试域名 $domain）';

  // ── 域名探测 ──────────────────────────────────────────────────────────────

  bool get automaticDomainSelection => appdata.settings[15] == '1';
  bool get sourceEnabled =>
      ComicSourceSettings.fromSettings(appdata.settings).isEnabled('jm');

  /// 「首次使用 / 从未配置过域名」判定：清单为空或仍是旧内置常量。
  ///
  /// 只认这两种：其他任何值都可能是用户手填（设置页「手填」），自动路径不得
  /// 静默覆盖用户选择（30 计划 §8-5 / 06 M3）。新装用户拿到的是新内置清单，
  /// 不算首次使用；那份清单若已失效，会走 selectDomain 的探测失败回退。
  bool get _needsInitialDomainRefresh {
    final raw = appdata.settings[85].trim();
    return raw.isEmpty || raw == kLegacyJmApiDomains;
  }

  Future<void> selectDomain({bool force = false}) async {
    if (!sourceEnabled || (!force && !automaticDomainSelection)) return;
    final domains = _domains;
    final picked = await _probeDomains(domains);
    if (picked != null) {
      await _saveDomainIndex(picked);
      LogManager.addLog(LogLevel.info, 'JmNetwork',
          'Selected domain ${picked + 1}: ${domains[picked]}');
      return;
    }
    // 探测全失败（内置/历史清单全部失效）→ 回退官方清单。
    // `prepareApiDomainUpdate` 在自动选域开启时会顺带探测新清单并给出索引，
    // 这里直接复用其结果、**不再额外探测一次**，避免 06 M3 指出的
    // "失败后再探测" 叠加成第二轮 4 域并发登录请求。
    LogManager.addLog(LogLevel.warning, 'JmNetwork',
        '所有候选域名探测失败，回退拉取官方域名清单');
    await _refreshDomainsFromOfficial(respectUserDomains: true);
  }

  /// 只提交用户可见的 API 分流索引；保存失败只记 warning，不中断调用链。
  Future<void> _saveDomainIndex(int index) async {
    try {
      await ComicSourcePreferences.save({17: '$index'}, sourceKey: 'jm');
    } catch (e) {
      LogManager.addLog(LogLevel.warning, 'JmNetwork', '保存域名索引失败：$e');
    }
  }

  /// 拉官方清单 →（自动选域开启时）探测 → 落 settings，返回是否成功写入。
  ///
  /// [respectUserDomains] 为 true 时只覆盖「未手工设置」的清单（见
  /// [_canAutoOverwriteDomains]）；显式「自动更新」按钮传 false，保持原有
  /// "用户主动要求更新即覆盖"的语义。
  Future<bool> _refreshDomainsFromOfficial(
      {bool refreshVersion = false, bool respectUserDomains = true}) async {
    final prepared =
        await prepareApiDomainUpdate(refreshVersion: refreshVersion);
    if (prepared.error) {
      LogManager.addLog(LogLevel.warning, 'JmNetwork',
          '拉取官方域名清单失败：${prepared.errorMessageWithoutNull}');
      return false;
    }
    return _commitAutoDomains(prepared.data,
        respectUserDomains: respectUserDomains);
  }

  /// 把拉取结果写入 settings[85]/[17]（及可选版本号），并记录来源。
  ///
  /// 写入优先级（06 M3）：**用户手填 > 自动更新**。settings[85] 没有独立的
  /// "来源"槽位（settings 索引已冻结，不能新增），这里用「值本身是否仍是内置
  /// 默认/历史内置值，或是否等于本应用上次自动写入的值」判定；来源数据放在
  /// `comic_source/jm_api_domains_auto.json`，写失败不影响 settings 写入。
  Future<bool> _commitAutoDomains(Map<int, String> values,
      {required bool respectUserDomains}) async {
    final newDomains = (values[85] ?? '').trim();
    if (newDomains.isEmpty) return false;
    final current = appdata.settings[85].trim();
    if (respectUserDomains &&
        newDomains != current &&
        !await _canAutoOverwriteDomains(current)) {
      LogManager.addLog(LogLevel.warning, 'JmNetwork',
          '已拉取到可用域名清单，但当前清单疑似用户手填，保留用户值不覆盖');
      return false;
    }
    try {
      await ComicSourcePreferences.save(values, sourceKey: 'jm');
    } catch (e) {
      LogManager.addLog(LogLevel.warning, 'JmNetwork', '保存域名清单失败：$e');
      return false;
    }
    if (newDomains != current) {
      await _recordAutoWrittenDomains(newDomains, previous: current);
    }
    return true;
  }

  /// 自动更新是否可以覆盖当前 settings[85]。
  Future<bool> _canAutoOverwriteDomains(String current) async {
    if (current.isEmpty ||
        current == kDefaultJmApiDomains ||
        current == kLegacyJmApiDomains) {
      return true;
    }
    // 兼容「本应用此前自动写过、但值不等于当前内置默认」的用户：否则这些用户
    // 在清单再次全部失效后会永远被当成"手填"而无法自愈。
    return current == await _readAutoWrittenDomains();
  }

  File? get _autoDomainsProvenanceFile {
    try {
      final root = App.dataPath;
      if (root.isEmpty) return null;
      return File('$root${Platform.pathSeparator}comic_source'
          '${Platform.pathSeparator}jm_api_domains_auto.json');
    } catch (_) {
      return null; // App 尚未 init（纯单测）时不落盘
    }
  }

  Future<String?> _readAutoWrittenDomains() async {
    final file = _autoDomainsProvenanceFile;
    if (file == null) return null;
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? decoded['autoWrittenDomains']?.toString() : null;
    } catch (_) {
      return null;
    }
  }

  /// 记录本次自动写入的清单与被覆盖的旧值，供诊断/回滚（"这个值是怎么来的"）。
  Future<void> _recordAutoWrittenDomains(String domains,
      {required String previous}) async {
    final file = _autoDomainsProvenanceFile;
    if (file == null) return;
    try {
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode({
          'autoWrittenDomains': domains,
          'previousDomains': previous,
          'updatedAt': DateTime.now().toIso8601String(),
        }),
        flush: true,
      );
    } catch (_) {
      // 记账失败不影响本次已成功的 settings 写入；下次只会更保守（不覆盖）。
    }
  }

  Future<int?> _probeDomains(List<String> domains) async {
    final time = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final opts = getJmApiOptions(time, post: true)
      ..validateStatus = (_) => true;
    int? picked;
    final futures = <Future<void>>[];
    for (var i = 0; i < domains.length; i++) {
      final domain = domains[i];
      final idx = i;
      futures.add(() async {
        try {
          final res = await _dio(opts).post('https://$domain/login', data: '&');
          if (res.statusCode == 401 && picked == null) picked = idx;
        } catch (_) {}
      }());
    }
    await Future.wait(futures);
    return picked;
  }

  /// 从单个 bytepluses 节点拉取并解密域名清单，返回前4个域名；失败返回空列表。
  ///
  /// 上游 `newsvr-2025.txt` 实测带 UTF-8 BOM，而 `base64Decode` 会直接抛
  /// `FormatException`（30 计划 §3.1 F9），是"拉清单静默失败"的隐藏原因之一。
  /// 清洗只做开头（见 [stripJmDomainListPayload]）；清洗后仍解不开时按脱敏前缀
  /// 记日志，便于区分「上游格式变了」与「网络/内容损坏」。
  Future<List<String>> _tryFetchAndDecrypt(String url) async {
    try {
      final opts = BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 15),
        responseType: ResponseType.plain,
        headers: {
          ...getJmBaseHeaders(),
          'user-agent': jmImgUA,
        },
      );
      final res = await _dio(opts).get<String>(url);
      if (res.statusCode != 200 || res.data == null) return const [];
      final rawPayload = res.data!;
      final payload = stripJmDomainListPayload(rawPayload);
      final secret = String.fromCharCodes(_domainSecret);
      String decrypted;
      try {
        decrypted = convertJmData(payload, secret);
      } catch (e) {
        // 只取异常首行：`FormatException` 的后续行会原样带出输入内容，
        // 与"脱敏前缀"的约束冲突（30 计划 §8-4）。首行已足够区分错误类型。
        final reason = e.toString().split('\n').first;
        LogManager.addLog(
          LogLevel.warning,
          'JmNetwork',
          'tryFetchAndDecrypt($url): 密文清洗后仍无法解密（$reason）'
          '${_payloadPrefixForLog(rawPayload)}',
        );
        return const [];
      }
      final json = jsonDecode(decrypted) as Map;
      final servers = json['Server'] as List?;
      if (servers == null || servers.isEmpty) return const [];
      return servers
          .take(4)
          .map((e) => e.toString().trim())
          .where((s) =>
              RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z]{2,}$').hasMatch(s))
          .toList();
    } catch (e) {
      LogManager.addLog(
          LogLevel.warning, 'JmNetwork', 'tryFetchAndDecrypt($url): $e');
      return const [];
    }
  }

  /// 依次尝试两个 bytepluses 节点，返回第一份可用清单（空=全失败）。
  Future<List<String>> _fetchDomainListFromOfficial() async {
    for (final url in _domainUrls) {
      final domains = await _tryFetchAndDecrypt(url);
      if (domains.isNotEmpty) return domains;
    }
    return const [];
  }

  /// 动态获取 jm API 域名清单，写入 settings[85] 并重选有效域名索引。
  /// 失败时静默返回 false，不清空现有域名。
  ///
  /// 与自动路径的区别：这是用户显式点「自动更新」的语义，允许覆盖手填清单。
  Future<bool> getApiDomains() async {
    final result = await prepareApiDomainUpdate(refreshVersion: false);
    if (result.error) return false;
    return _commitAutoDomains(result.data, respectUserDomains: false);
  }

  /// Fetch and verify all values before the settings layer commits any of them.
  Future<Res<Map<int, String>>> prepareApiDomainUpdate(
      {bool refreshVersion = true}) async {
    if (!sourceEnabled) return const Res.error('漫画源已停用');
    try {
      final domains = domainListOverride == null
          ? await _fetchDomainListFromOfficial()
          : await domainListOverride!();
      if (domains.isEmpty ||
          domains.any((domain) =>
              !RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z]{2,}$')
                  .hasMatch(domain))) {
        return const Res.error('域名更新失败，保留当前清单');
      }
      final oldHost = _domains[_domainIndex];
      int selected;
      if (automaticDomainSelection) {
        final picked = await _probeDomains(domains);
        if (picked == null) return const Res.error('新域名均不可用，保留当前清单');
        selected = picked;
      } else {
        final oldIndex = domains.indexOf(oldHost);
        selected = oldIndex < 0 ? 0 : oldIndex;
      }
      final values = {85: domains.join(','), 17: '$selected'};
      if (refreshVersion) {
        final version =
            await _getAppVersionCode('https://${domains[selected]}');
        if (version.error) return Res.fromErrorRes(version);
        values[89] = version.data;
      }
      return Res(values);
    } catch (_) {
      return const Res.error('更新失败，保留当前域名和版本');
    }
  }

  Future<Res<String>> updateImgUrl(int channel) async {
    if (channel < 1 || channel > 4) return const Res.error('无效图片分流');
    final res = await _get('$_baseUrl/setting?app_img_shunt=$channel');
    if (res.error) return Res.fromErrorRes(res);
    final raw = res.data['img_host']?.toString() ?? '';
    final value = raw.startsWith('http') ? raw : 'https://$raw';
    final uri = Uri.tryParse(value);
    if (uri == null || uri.host.isEmpty || uri.scheme != 'https') {
      return const Res.error('图片域名响应无效，继续使用原分流');
    }
    return Res(value);
  }

  Future<Res<String>> getAppVersionCode() async {
    if (!sourceEnabled) return const Res.error('漫画源已停用');
    return _getAppVersionCode(_baseUrl);
  }

  Future<Res<String>> _getAppVersionCode(String baseUrl) async {
    try {
      final res = await _dio(BaseOptions(headers: getJmBaseHeaders()))
          .get('$baseUrl/static/jmapp3apk/version.json');
      final raw = res.data is Map ? res.data['version']?.toString() : null;
      if (raw == null || validatedJmAppVersion(raw) != raw) {
        return const Res.error('客户端版本响应无效，保留当前版本');
      }
      return Res(raw);
    } catch (error) {
      return Res.error('$error');
    }
  }

  Future<Res<bool>> dailyChk(String uid) async {
    if (uid.isEmpty) return const Res.error('缺少已登录用户 UID');
    final initial =
        await _get('$_baseUrl/daily?user_id=${Uri.encodeComponent(uid)}');
    if (initial.error) return Res.fromErrorRes(initial);
    final dailyId = initial.data['daily_id']?.toString();
    if (dailyId == null || dailyId.isEmpty) {
      return const Res.error('签到响应缺少 daily_id');
    }
    final result = await _post('$_baseUrl/daily_chk',
        'user_id=${Uri.encodeComponent(uid)}&daily_id=${Uri.encodeComponent(dailyId)}&');
    if (result.error) return Res.fromErrorRes(result);
    final message = result.data['msg']?.toString() ?? '';
    if (message.startsWith('今天') ||
        message.contains('Jcoin') ||
        message.contains('EXP')) {
      return Res(true, subData: message);
    }
    return Res.error(message.isEmpty ? '无法确认签到成功' : message);
  }

  /// app 启动 / jm 源首次使用时：对现有域名做一次 401 探测重选活域名索引。
  /// 轻量（不打 bytepluses），解决"重登才不404"——重登做的就是 selectDomain。
  void maybeSelectDomainOnStartup() {
    if (_domainSelectedThisSession || !sourceEnabled) return;
    _domainSelectedThisSession = true;
    unawaited(selectDomain());
  }

  /// app 启动预热（对齐上游"启动即重登"）：
  /// 1) 首次使用（settings[85] 为空 / 仍是旧内置清单）先拉官方清单，**不依赖**
  ///    「自动选择API域名」开关 settings[15]——新装/清数据用户即使关过该开关，
  ///    也必须能拿到可用清单（30 计划 §8-5）；
  /// 2) 否则对现有域名做一次活域名重选（轻量，不打 bytepluses）；
  /// 3) 若本地已登录，再用存储账密重换一份新鲜会话 cookie。
  ///
  /// jm 会话 cookie 寿命极短，且我们落 SQLite 持久化、无 expires 永不过期清理，
  /// 冷启动若不重登会带着失效的"僵尸 cookie"打 /album，服务端按游客返回、
  /// 收藏/点赞态恒显未收藏。重登的 `login` 自身依赖活域名 `_baseUrl`，
  /// 故必须在域名准备完成后串行执行。整体异步、吞异常，不阻塞、不拖垮启动。
  void warmUpOnStartup() {
    if (_domainSelectedThisSession || !sourceEnabled) return;
    _domainSelectedThisSession = true;
    unawaited(_warmUp());
  }

  Future<void> _warmUp() async {
    try {
      if (_needsInitialDomainRefresh) {
        final refreshed =
            await _refreshDomainsFromOfficial(respectUserDomains: true);
        LogManager.addLog(
          refreshed ? LogLevel.info : LogLevel.warning,
          'JmNetwork',
          refreshed
              ? 'first-use domain list refreshed'
              : 'first-use domain refresh failed, keep current list',
        );
        // 拉清单成功时 prepareApiDomainUpdate 已顺带完成探测与选路（自动选域
        // 开启时），不再 selectDomain，避免同一轮启动重复 4 域登录探测（06 M3）。
        if (!refreshed) await selectDomain();
      } else {
        await selectDomain();
      }
    } catch (e, s) {
      LogManager.addLog(
          LogLevel.warning, 'JmNetwork', 'warmUp domain prep: $e\n$s');
    }
    // 仅已登录才重登：游客无账密，避免无谓请求。
    if (!_hasStoredLogin) return;
    try {
      final res = await reLoginFromStored();
      LogManager.addLog(
        res.success ? LogLevel.info : LogLevel.warning,
        'JmNetwork',
        res.success
            ? 'startup relogin ok'
            : 'startup relogin failed: ${res.errorMessage}',
      );
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'startup relogin: $e\n$s');
    }
  }

  @visibleForTesting
  bool get needsInitialDomainRefreshForTesting => _needsInitialDomainRefresh;

  /// 测试用：直接跑启动预热（跳过 [_domainSelectedThisSession] 一次性守卫）。
  @visibleForTesting
  Future<void> warmUpForTesting() => _warmUp();

  /// 本地是否已登录（jm.data 里 token 非空）。与 [reLoginFromStored] 读同一份数据，
  /// 不依赖 ComicSource，保持网络层纯净。
  bool get _hasStoredLogin {
    final token = _readJmData()?['token']?.toString() ?? '';
    return token.isNotEmpty;
  }

  /// 判断错误文案是否表示"需要登录"。放宽到简体/英文，防服务端改文案漏判自愈。
  static bool _looksLikeLoginError(String msg) {
    final lower = msg.toLowerCase();
    return msg.contains('登入') ||
        msg.contains('登录') ||
        lower.contains('login') ||
        lower.contains('member');
  }

  // ── GET（带解密）──────────────────────────────────────────────────────────

  Future<Res<dynamic>> _get(String url, {bool isRetry = false}) async {
    if (!sourceEnabled) return const Res.error('漫画源已停用');
    while (_performingLogin) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    // 5xx 换域重试循环：retry == 0 为首次请求，1..4 为换到下一个候选域名的重试。
    // 只有 DioException 的 5xx 分支会 continue；其余路径一律 return。
    // 登录/选域探测不走这里（login 走 `_post`，探测直接用 `_dio`），天然被排除。
    var retry = 0;
    while (true) {
      // token/tokenparam 以秒为粒度，重试可能跨越数秒：每次尝试重新取时间并重算
      // 选项，否则服务端用旧 token 时间加密响应、客户端却用新时间解密会失败。
      final time = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      // 接受所有 4xx 以便读取响应体（jm 有时用 404 而非 401 表示未登录）；
      // 5xx 保持抛 DioException，交给上面的重试层识别。
      final opts = getJmApiOptions(time)
        ..validateStatus = (i) => i != null && i < 500;
      final dio = _dio(opts);
      dio.interceptors.add(_cookieManager);
      final domains = _domains;
      final domain = domains[(_domainIndex + retry) % domains.length];
      // 首次请求保留调用方拼好的 URL；重试把 host 换成下一个候选域名。
      final requestUrl = retry == 0 ? url : _requestUrlOnDomain(url, domain);
      try {
        final res = await dio.get<Uint8List>(requestUrl);
        final status = res.statusCode ?? 0;
        if (status != 200) {
          // 尝试解码响应体，检查是否是"请先登录"错误
          String? errMsg;
          try {
            final bodyStr = utf8.decode(res.data ?? Uint8List(0));
            final decoded = jsonDecode(bodyStr) as Map?;
            errMsg = decoded?['errorMsg']?.toString() ??
                decoded?['msg']?.toString() ??
                decoded?['error']?.toString();
          } catch (_) {}
          final needsLogin = errMsg != null && _looksLikeLoginError(errMsg);
          if (needsLogin && !isRetry) {
            final reRes = await reLoginFromStored();
            if (reRes.success) {
              return _get(url, isRetry: true);
            }
          }
          // 404 自愈：先重选活域名(selectDomain，便宜)，仍不行再拉新清单。
          // 仅非登录错误、且本 session 未自愈过。
          if (status == 404 &&
              automaticDomainSelection &&
              !needsLogin &&
              !isRetry &&
              !_domainRefreshedThisSession) {
            _domainRefreshedThisSession = true;
            LogManager.addLog(LogLevel.info, 'JmNetwork',
                '404 detected, re-selecting domain then refreshing if needed...');
            await selectDomain();
            var newUrl = _rebuildUrl(url);
            final retried = await _get(newUrl, isRetry: true);
            if (!retried.error) return retried;
            // selectDomain 不够 → 拉 bytepluses 新清单再试。
            // 自动写 settings[85] 走用户手填保护（06 M3）：手填清单不被静默覆盖。
            final ok = await _refreshDomainsFromOfficial(
                respectUserDomains: true);
            if (ok) {
              newUrl = _rebuildUrl(url);
              return _get(newUrl, isRetry: true);
            }
            return retried;
          }
          return Res.error(
            errMsg ?? 'Invalid Status Code: $status. ${_statusText(status)}',
            // 只有"服务端明确说了要登录"才归 loginRequired；其余是传输/协议失败，
            // 不把任意 403/404 猜成登录问题。
            errorCode: needsLogin
                ? ResErrorCode.loginRequired
                : ResErrorCode.network,
            statusCode: status,
          );
        }
        final bodyStr = utf8.decode(res.data ?? Uint8List(0));
        final json = jsonDecode(bodyStr) as Map;
        final raw = json['data'];
        if (raw == null || (raw is List && raw.isEmpty)) {
          // 200 但 data 空：响应形状不符合预期（正常无结果不会走这里）。
          return const Res.error('Empty data', errorCode: ResErrorCode.parse);
        }
        final decrypted = convertJmData(
          raw is String ? raw : jsonEncode(raw),
          '$time$kJmSecret',
        );
        return Res<dynamic>(jsonDecode(decrypted));
      } on DioException catch (e) {
        final status = e.response?.statusCode;
        if (_isRetryableJmStatus(status) && retry < _maxJmDomainRetries) {
          retry++;
          final nextDomain =
              _domains[(_domainIndex + retry) % _domains.length];
          await _waitBeforeJmDomainRetry(retry, status!, domain, nextDomain);
          continue;
        }
        // 已换过域还要在后文带次数/域名，用户与日志才能判断"是不是重试过了"。
        final message = retry > 0
            ? (_isRetryableJmStatus(status)
                ? _jmRetryExhaustedMessage(status!, retry, domain)
                : '${e.message ?? e.toString()}'
                    '（已换域重试 $retry 次，最后尝试域名 $domain）')
            : (e.message ?? e.toString());
        return Res.error(message,
            errorCode: ResErrorCode.network, statusCode: status);
      } catch (e, s) {
        LogManager.addLog(LogLevel.error, 'JmNetwork', '$e\n$s');
        return Res.error(e.toString(), errorCode: ResErrorCode.parse);
      }
    }
  }

  /// 把 URL 中的旧域名替换为当前 _baseUrl（用于 404 自愈后重试）
  String _rebuildUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    final baseUri = Uri.tryParse(_baseUrl);
    if (baseUri == null) return url;
    return uri.replace(host: baseUri.host, scheme: baseUri.scheme).toString();
  }

  // ── POST ──────────────────────────────────────────────────────────────────

  /// 写请求（登录 / 收藏 / 点赞 / 评论 / 签到 / 收藏夹移动）。
  ///
  /// **边界（2026-11-29 lead 决策）：`_post` 不做 5xx 换域自动重试**，保持
  /// "一次失败就返回错误"的原有语义，只保留既有的 401 重登与 200 静默降级自愈。
  /// 原因见文件顶部常量区的说明：JM 的 POST 大多非幂等（收藏/点赞是 toggle、
  /// 评论重复即多发），5xx 可能发生在服务端已执行之后，重试会造成数据错误；
  /// 且 JM 侧可能用 5xx 表达业务失败（round19 夹具即用 500 表示业务失败）。
  /// 读请求（列表/详情/章节）的 5xx 自动恢复在 [_get]。
  Future<Res<dynamic>> _post(String url, String body,
      {bool isRetry = false}) async {
    if (!sourceEnabled) return const Res.error('漫画源已停用');
    final time = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final opts = getJmApiOptions(time, post: true)
      ..validateStatus = (i) => i == 200 || i == 401;
    final dio = _dio(opts);
    dio.interceptors.add(_cookieManager);
    try {
      final res = await dio.post<Uint8List>(url, data: body);
      final bodyStr = utf8.decode(res.data ?? Uint8List(0));
      if (res.statusCode == 401) {
        final msg =
            ((jsonDecode(bodyStr) as Map?)?['errorMsg'])?.toString() ?? '401';
        // 登录态失效自愈：用存储的账号密码重登一次再重试（与 _get 一致）。
        // jm 的 POST（收藏/点赞/评论）不像 GET 那样会被浏览自愈带过，
        // cookie 过期时这里若不自愈就会把"請先登入會員"直接抛给用户。
        final needsLogin = _looksLikeLoginError(msg);
        if (needsLogin && !isRetry) {
          final reRes = await reLoginFromStored();
          if (reRes.success) return _post(url, body, isRetry: true);
        }
        return Res.error(
          msg,
          errorCode: needsLogin
              ? ResErrorCode.loginRequired
              : ResErrorCode.accessDenied,
          statusCode: 401,
        );
      }
      final json = jsonDecode(bodyStr) as Map;
      // POST 的 200 静默降级兜底：服务端可能返回 200 但 body 含 status:fail + 登录错误文案。
      // 若命中且未重试过，触发一次自愈（对齐 GET 的游客 200 兜底逻辑）。
      if (!isRetry &&
          json['status'] == 'fail' &&
          _hasStoredLogin &&
          _looksLikeLoginError(json['msg']?.toString() ?? '')) {
        final reRes = await reLoginFromStored();
        if (reRes.success) return _post(url, body, isRetry: true);
      }
      final raw = json['data'];
      if (raw == null) return const Res<dynamic>(null);
      final decrypted = convertJmData(
        raw is String ? raw : jsonEncode(raw),
        '$time$kJmSecret',
      );
      return Res<dynamic>(jsonDecode(decrypted));
    } on DioException catch (e) {
      return Res.error(e.message ?? e.toString(),
          errorCode: ResErrorCode.network, statusCode: e.response?.statusCode);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', '$e\n$s');
      return Res.error(e.toString(), errorCode: ResErrorCode.parse);
    }
  }

  // ── 登录 ──────────────────────────────────────────────────────────────────

  Future<Res<bool>> login(String account, String password) async {
    _performingLogin = true;
    try {
      final res = await _post(
        '$_baseUrl/login',
        'username=${Uri.encodeComponent(account)}&password=${Uri.encodeComponent(password)}',
        isRetry: true, // 登录接口自身不触发自愈，避免递归
      );
      if (res.error) return Res.fromErrorRes(res);
      // 把服务器返回的 username/uid 写回调用方可读的数据
      _lastLoginName = res.data?['username']?.toString() ?? '';
      _lastLoginUid = res.data?['uid']?.toString() ?? '';
      return const Res(true);
    } finally {
      _performingLogin = false;
    }
  }

  String _lastLoginName = '';
  String _lastLoginUid = '';
  String get lastLoginName => _lastLoginName;
  String get lastLoginUid => _lastLoginUid;

  Future<Res<bool>> reLoginFromStored() async {
    final data = _readJmData();
    final creds = data?['account'] as List?;
    if (creds == null || creds.length < 2) {
      return const Res.error('no stored credentials');
    }
    return login(creds[0].toString(), creds[1].toString());
  }

  Future<void> logout() async => _cookieJar.deleteAll();

  // ── 搜索 ──────────────────────────────────────────────────────────────────

  Future<Res<List<JmComicBrief>>> search(
      String keyword, String order, int page) async {
    final encoded = Uri.encodeComponent(keyword.trim()).replaceAll('%20', '+');
    final url = page == 1
        ? '$_baseUrl/search?search_query=$encoded&o=$order'
        : '$_baseUrl/search?search_query=$encoded&o=$order&page=$page';
    final res = await _get(url);
    if (res.error) return Res.fromErrorRes(res);
    try {
      final comics = <JmComicBrief>[];
      for (final c in res.data['content'] as List) {
        try {
          comics.add(_parseBrief(c as Map, withDesc: true));
        } catch (_) {
          continue;
        }
      }
      // 分母用原始记录数（含坏项），否则末页短页会把总页数放大。
      final rawContent = res.data['content'] as List;
      return Res(
        comics,
        subData: jmPageCount(
          total: _parseInt(res.data['total']),
          rawCount: rawContent.length,
          page: page,
        ),
      );
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'search: $e\n$s');
      return Res.error(e.toString(), errorCode: ResErrorCode.parse);
    }
  }

  // ── 探索：分类 / 推荐 / 最新 / 每周推荐 ────────────────────────────────────

  /// 分类目录 `/categories`。
  ///
  /// 目录加载失败返回错误（含 `parse`），由调用方显示重试；**不伪造空目录成功**。
  Future<Res<List<JmCategory>>> getCategories() async {
    final res = await _get('$_baseUrl/categories');
    if (res.error) return Res.fromErrorRes(res);
    try {
      return Res(parseJmCategories(res.data as Map));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'getCategories: $e\n$s');
      return Res.error('目录解析失败：$e', errorCode: ResErrorCode.parse);
    }
  }

  /// 分类结果 `/categories/filter?o=&c=&page=`。
  ///
  /// [category] 是站点原始 slug（`0` 表示全部）。空主分类必须在调用方归一到
  /// `0`，本方法不做"空 → 0"的静默兜底，避免把未知子分类错算成全部。
  Future<Res<List<JmComicBrief>>> getCategoryComics(
    String category,
    JmComicsOrder order,
    int page,
  ) async {
    final slug = category.trim();
    if (slug.isEmpty) {
      return const Res.error('分类 slug 为空',
          errorCode: ResErrorCode.invalidArgument);
    }
    final url = '$_baseUrl/categories/filter'
        '?o=${order.value}&c=${Uri.encodeComponent(slug)}&page=$page';
    final res = await _get(url);
    if (res.error) return Res.fromErrorRes(res);
    try {
      final data = res.data as Map;
      final rawContent = data['content'];
      if (rawContent is! List) {
        return const Res.error('分类响应缺少 content 数组',
            errorCode: ResErrorCode.parse);
      }
      final parsed = parseJmListItems(rawContent,
          withDesc: true, coverUrlBuilder: getJmCoverUrl);
      if (rawContent.isNotEmpty && parsed.parsed.isEmpty) {
        return const Res.error('分类响应非空但无有效条目', errorCode: ResErrorCode.parse);
      }
      // 探索分类/榜单按累计原始条数判停，短末页不能反过来改变页容量。
      return Res(parsed.parsed, subData: <String, int>{
        'total': _parseInt(data['total']),
        'rawCount': rawContent.length,
      });
    } catch (e, s) {
      LogManager.addLog(
          LogLevel.error, 'JmNetwork', 'getCategoryComics: $e\n$s');
      return Res.error('分类解析失败：$e', errorCode: ResErrorCode.parse);
    }
  }

  /// 首页概览 `/promote?page=0`。
  Future<Res<List<JmPromoteSection>>> getPromoteSections() async {
    final res = await _get('$_baseUrl/promote?page=0');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final sections = parseJmPromoteSections(
        res.data,
        coverUrlBuilder: getJmCoverUrl,
      );
      if (sections.isEmpty) {
        return const Res.error('推荐概览为空', errorCode: ResErrorCode.parse);
      }
      return Res(sections);
    } catch (e, s) {
      LogManager.addLog(
          LogLevel.error, 'JmNetwork', 'getPromoteSections: $e\n$s');
      return Res.error('推荐概览解析失败：$e', errorCode: ResErrorCode.parse);
    }
  }

  /// 概览分区「更多」：`/promote_list?id=&page=N`（0 起页）。
  Future<Res<JmPromoteList>> getPromoteList(String id, int page) async {
    final promoteId = id.trim();
    if (promoteId.isEmpty) {
      return const Res.error('推荐块 ID 为空',
          errorCode: ResErrorCode.invalidArgument);
    }
    final res = await _get(
        '$_baseUrl/promote_list?id=${Uri.encodeComponent(promoteId)}&page=$page');
    if (res.error) return Res.fromErrorRes(res);
    try {
      return Res(parseJmPromoteList(
        promoteId,
        res.data as Map,
        page: page,
        coverUrlBuilder: getJmCoverUrl,
      ));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'getPromoteList: $e\n$s');
      return Res.error('推荐列表解析失败：$e', errorCode: ResErrorCode.parse);
    }
  }

  /// 最新 `/latest?page=N`。**独立路径**，不得与分类排序混用。
  ///
  /// 该接口不返回总数，也没有可靠页容量：不能编造假页数（原项目的 99999 不可
  /// 复制）。返回 `subData: null` 表示"本页有内容、可继续追问"，遇真实空页时
  /// `subData: 1` 明确终止。
  Future<Res<List<JmComicBrief>>> getLatest(int page) async {
    final res = await _get('$_baseUrl/latest?page=$page');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final raw = res.data;
      if (raw is! List) {
        return const Res.error('最新响应不是数组', errorCode: ResErrorCode.parse);
      }
      final parsed =
          parseJmListItems(raw, withDesc: true, coverUrlBuilder: getJmCoverUrl);
      if (raw.isNotEmpty && parsed.parsed.isEmpty) {
        return const Res.error('最新响应非空但无有效条目', errorCode: ResErrorCode.parse);
      }
      return Res(parsed.parsed, subData: raw.isEmpty ? 1 : null);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'getLatest: $e\n$s');
      return Res.error('最新解析失败：$e', errorCode: ResErrorCode.parse);
    }
  }

  /// 每周推荐期号 `/week`。
  Future<Res<List<JmWeekPeriod>>> getWeekPeriods() async {
    final res = await _get('$_baseUrl/week');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final periods = parseJmWeekPeriods(res.data as Map);
      if (periods.isEmpty) {
        return const Res.error('每周推荐期号为空', errorCode: ResErrorCode.parse);
      }
      return Res(periods);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'getWeekPeriods: $e\n$s');
      return Res.error('每周推荐期号解析失败：$e', errorCode: ResErrorCode.parse);
    }
  }

  /// 每周推荐内容：`/week/filter?id=&page=0&type=`（每次只传一个类型，单页）。
  Future<Res<List<JmComicBrief>>> getWeekComics(
    String periodId,
    JmWeekType type,
  ) async {
    final id = periodId.trim();
    if (id.isEmpty) {
      return const Res.error('期号为空', errorCode: ResErrorCode.invalidArgument);
    }
    final res = await _get('$_baseUrl/week/filter'
        '?id=${Uri.encodeComponent(id)}&page=0&type=${type.value}');
    if (res.error) return Res.fromErrorRes(res);
    try {
      return Res(parseJmWeekComics(
        res.data as Map,
        coverUrlBuilder: getJmCoverUrl,
      ));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'getWeekComics: $e\n$s');
      return Res.error('每周推荐解析失败：$e', errorCode: ResErrorCode.parse);
    }
  }

  // ── 漫画详情 ──────────────────────────────────────────────────────────────

  Future<Res<JmComicInfo>> getComicInfo(String id,
      {bool isRetry = false}) async {
    final res = await _get('$_baseUrl/album?id=$id');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final d = res.data as Map;
      // 游客 200 静默降级兜底：服务端对失效会话/游客的 /album 可能返回 200 但
      // 整体不含 is_favorite/liked 字段（非 false，是 key 缺失），此时 _get 的
      // 401 自愈够不着。若本地已登录且字段整体缺失，视为会话可疑，重登重取一次。
      // containsKey 区分"字段缺失(会话失效)"与"返回 false(真未收藏)"，避免误循环。
      if (!isRetry &&
          _hasStoredLogin &&
          !d.containsKey('is_favorite') &&
          !d.containsKey('liked')) {
        final reRes = await reLoginFromStored();
        if (reRes.success) return getComicInfo(id, isRetry: true);
      }
      final series = <int, String>{};
      final epNames = <String>[];
      var sort = 1;
      for (final s in (d['series'] as List? ?? [])) {
        series[sort] = s['id'].toString();
        var name = s['name']?.toString() ?? '';
        if (name.isEmpty) name = '第${s['sort']}話';
        epNames.add(name);
        sort++;
      }
      if (series.isEmpty) {
        series[1] = id;
        epNames.add('第1章');
      }

      // 解析相关推荐
      final relatedList = (d['related_list'] as List? ?? []);
      final relatedComics = <JmComicBrief>[];
      for (final item in relatedList) {
        final comicId = item['id']?.toString() ?? '';
        if (comicId.isEmpty) continue;
        relatedComics.add(JmComicBrief(
          id: comicId,
          title: item['name']?.toString() ?? '',
          author: parseJmStringList(item['author']).join(', '),
          tags: parseJmListTags(item),
          coverUrl: getJmCoverUrl(comicId),
        ));
      }

      return Res(JmComicInfo(
        id: id,
        title: d['name']?.toString() ?? 'Unknown',
        authors: parseJmStringList(d['author']),
        description: d['description']?.toString() ?? '',
        likes: _parseInt(d['likes']),
        views: _parseInt(d['total_views']),
        comments: _parseInt(d['comment_total']),
        tags: parseJmStringList(d['tags']),
        works: parseJmStringList(d['works']),
        actors: parseJmStringList(d['actors']),
        series: series,
        epNames: epNames,
        isFavourite: d['is_favorite'] == true || d['is_favorite'] == 1,
        isLiked: d['liked'] == true || d['liked'] == 1,
        coverUrl: getJmCoverUrl(id),
        relatedComics: relatedComics,
        // 保真列表口径的分类标签：详情响应的 tags 是全量标签，与列表卡片口径
        // 不同；分类标签是"更新卡片信息"唯一能拿到的列表口径来源。
        categoryTags: parseJmListTags(d),
      ));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'getComicInfo: $e\n$s');
      // 响应已到达但字段/结构不符：归 parse（页面结构变化），不再落网络兜底。
      return Res.error(e.toString(), errorCode: ResErrorCode.parse);
    }
  }

  // ── 章节图片 ──────────────────────────────────────────────────────────────

  Future<Res<List<String>>> getChapter(String chapterId) async {
    final res = await _get('$_baseUrl/chapter?id=$chapterId');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final images = <String>[];
      for (final s in res.data['images'] as List) {
        images.add(getJmImageUrl(s.toString(), chapterId));
      }
      return Res(images);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'getChapter: $e\n$s');
      return Res.error(e.toString());
    }
  }

  // ── 收藏 ──────────────────────────────────────────────────────────────────

  Future<Res<bool>> setFavorite(String comicId, {required bool add}) async {
    final res = await _post('$_baseUrl/favorite', 'aid=$comicId');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final type = res.data['type']?.toString() ?? '';
      final isNowAdded = type == 'add';
      if (add != isNowAdded) {
        final res2 = await _post('$_baseUrl/favorite', 'aid=$comicId');
        if (res2.error) return Res.fromErrorRes(res2);
      }
      return const Res(true);
    } catch (e) {
      return Res.error(e.toString());
    }
  }

  Future<Res<List<JmComicBrief>>> getFavorites(int page) async {
    final res = await _get(
        '$_baseUrl/favorite?page=$page&folder_id=0&o=${appdata.settings[42] == '1' ? 'mp' : 'mr'}');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final rawList = res.data['list'] as List? ?? [];
      final comics = <JmComicBrief>[];
      for (final c in rawList) {
        try {
          comics.add(_parseBrief(c as Map));
        } catch (_) {
          continue;
        }
      }
      return Res(comics,
          subData: jmPageCount(
            total: _parseInt(res.data['total']),
            rawCount: rawList.length,
            page: page,
          ));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'getFavorites: $e\n$s');
      return Res.error(e.toString(), errorCode: ResErrorCode.parse);
    }
  }

  Future<Res<List<JmComicBrief>>> getFolderComicsPage(
      String folderId, int page) async {
    final res = await _get(
        '$_baseUrl/favorite?page=$page&folder_id=$folderId&o=${appdata.settings[42] == '1' ? 'mp' : 'mr'}');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final rawList = res.data['list'] as List? ?? [];
      final comics = <JmComicBrief>[];
      for (final c in rawList) {
        try {
          comics.add(_parseBrief(c as Map));
        } catch (_) {
          continue;
        }
      }
      return Res(comics,
          subData: jmPageCount(
            total: _parseInt(res.data['total']),
            rawCount: rawList.length,
            page: page,
          ));
    } catch (e, s) {
      LogManager.addLog(
          LogLevel.error, 'JmNetwork', 'getFolderComicsPage: $e\n$s');
      return Res.error(e.toString(), errorCode: ResErrorCode.parse);
    }
  }

  /// 获取收藏夹列表（随收藏列表一起返回的 folder_list）
  Future<Res<List<JmFolder>>> getFolders() async {
    final res = await _get(
        '$_baseUrl/favorite?page=1&folder_id=0&o=${appdata.settings[42] == '1' ? 'mp' : 'mr'}');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final folders = <JmFolder>[];
      for (final f in (res.data['folder_list'] as List? ?? [])) {
        final id = f['FID']?.toString() ?? '';
        final name = f['name']?.toString() ?? '';
        if (id.isNotEmpty) folders.add(JmFolder(id: id, name: name));
      }
      return Res(folders);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'getFolders: $e\n$s');
      return Res.error(e.toString());
    }
  }

  /// 将已收藏漫画移动到指定收藏夹
  Future<Res<bool>> moveFavoriteToFolder(
      String comicId, String folderId) async {
    final res = await _post('$_baseUrl/favorite_folder',
        'type=move&aid=$comicId&folder_id=$folderId');
    if (res.error) return Res.fromErrorRes(res);
    return const Res(true);
  }

  // ── 评论 ──────────────────────────────────────────────────────────────────

  /// 获取漫画评论。mode=manhua 为漫画评论。
  Future<Res<List<JmComment>>> getComments(String comicId, int page,
      {String mode = 'manhua'}) async {
    final res =
        await _get('$_baseUrl/forum?mode=$mode&aid=$comicId&page=$page');
    if (res.error) return Res.fromErrorRes(res);
    try {
      final comments = <JmComment>[];
      for (final c in (res.data['list'] as List? ?? [])) {
        try {
          final replies = <JmComment>[];
          for (final r in (c['replys'] as List? ?? [])) {
            replies.add(JmComment(
              id: r['CID']?.toString() ?? '',
              username: r['username']?.toString() ?? '',
              content: _stripHtml(r['content']?.toString() ?? ''),
              timeAgo: r['addtime']?.toString() ?? '',
              avatar: getJmAvatarUrl(r['photo']?.toString() ?? ''),
            ));
          }
          comments.add(JmComment(
            id: c['CID']?.toString() ?? '',
            username: c['username']?.toString() ?? '',
            content: _stripHtml(c['content']?.toString() ?? ''),
            timeAgo: c['addtime']?.toString() ?? '',
            avatar: getJmAvatarUrl(c['photo']?.toString() ?? ''),
            replies: replies,
          ));
        } catch (_) {
          continue;
        }
      }
      final total = _parseInt(res.data['total']);
      final perPage = comments.isEmpty ? 1 : comments.length;
      return Res(comments, subData: total == 0 ? 1 : (total / perPage).ceil());
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, 'JmNetwork', 'getComments: $e\n$s');
      return Res.error(e.toString());
    }
  }

  // ── 工具 ──────────────────────────────────────────────────────────────────

  /// 去除评论 content 中的 HTML 标签（原项目用 html 包 parseFragment，
  /// 这里用正则简化处理，评论内容通常只被 div 包裹的纯文本）。
  static String _stripHtml(String input) {
    final noTags = input.replaceAll(RegExp(r'<[^>]*>'), '');
    return noTags
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .trim();
  }

  static String _statusText(int code) => switch (code) {
        400 => 'Bad request',
        401 => 'Unauthorized',
        403 => 'Forbidden',
        404 => 'Not found',
        _ => 'Error',
      };

  /// 列表接口条目解析入口（= 本文件的公开包装版，已带真实封面域）。
  static JmComicBrief _parseBrief(Map c, {bool withDesc = false}) =>
      parseJmListBrief(c, withDesc: withDesc);

  /// 点赞漫画
  Future<Res<bool>> likeComic(String id) async {
    final res = await _post('$_baseUrl/like', 'id=$id');
    if (res.error) return Res.fromErrorRes(res);
    return const Res(true);
  }

  /// 发送评论
  Future<Res<String>> comment(String aid, String content) async {
    final body =
        'comment=${Uri.encodeComponent(content)}&status=undefined&aid=$aid';
    final res = await _post('$_baseUrl/comment', body);
    if (res.error) return Res.fromErrorRes(res);

    // 检查响应中的 status 字段
    if (res.data is Map && res.data['status'] == 'fail') {
      final message = res.data['msg']?.toString() ?? '发送失败';
      return Res.error(message);
    }

    final message =
        res.data is Map ? (res.data['msg']?.toString() ?? '评论成功') : '评论成功';
    return Res(message);
  }

  /// 回复某条评论。[commentId] 为被回复评论的 ID（即 JmComment.id）。
  /// 尝试用 CID（大写）作为参数名，对齐 API 响应中的字段名。
  Future<Res<String>> replyComment(
      String aid, String content, String commentId) async {
    final body =
        'comment=${Uri.encodeComponent(content)}&aid=$aid&CID=$commentId&is_reply=1&forum_subject=1';
    LogManager.addLog(LogLevel.info, 'JmNetwork',
        'replyComment body: $body (commentId=$commentId)');
    final res = await _post('$_baseUrl/comment', body);
    LogManager.addLog(LogLevel.info, 'JmNetwork',
        'replyComment response: error=${res.error}, data=${res.data}');
    if (res.error) return Res.fromErrorRes(res);
    if (res.data is Map && res.data['status'] == 'fail') {
      final message = res.data['msg']?.toString() ?? '发送失败';
      return Res.error(message);
    }
    final message =
        res.data is Map ? (res.data['msg']?.toString() ?? '回复成功') : '回复成功';
    return Res(message);
  }

  static int _parseInt(dynamic v) {
    if (v is int) return v;
    return int.tryParse(v?.toString() ?? '') ?? 0;
  }

  static Map<String, dynamic>? _readJmData() {
    try {
      final file = File(
        '${App.dataPath}${Platform.pathSeparator}comic_source${Platform.pathSeparator}jm.data',
      );
      if (!file.existsSync()) return null;
      final decoded = jsonDecode(file.readAsStringSync()) as Map;
      return decoded.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      return null;
    }
  }
}
