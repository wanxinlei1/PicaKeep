import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:picakeep/network/app_dio.dart';

/// 发布 PicaKeep 正式版的仓库（GitHub 已把旧 owner 301 到这个名字）。
const githubReleaseRepository = 'cliallo-shiki/PicaKeep';

/// 「最新正式版」的 REST 端点，返回单个 release 的 JSON。
///
/// 不要用 `github.com/.../releases/latest`：那是网页（还会重定向），
/// 本客户端解析的是 `api.github.com` 的 JSON。
const githubReleaseLatestApiUrl =
    'https://api.github.com/repos/cliallo-shiki/PicaKeep/releases/latest';

/// release 列表的 REST 端点：「更新日志」按版本分节的数据源。
///
/// 调用时通过 `?per_page=N` 限制单页条数（GitHub 单页上限 100）；本客户端
/// 不翻页 —— 更新日志只展示最近若干版本，一次请求足够，也少消耗未认证
/// API 的每小时额度。
const githubReleasesApiUrl =
    'https://api.github.com/repos/cliallo-shiki/PicaKeep/releases';

/// 面向用户的 release 列表页；应用内无法直接下载时用浏览器打开它。
const githubReleasesPageUrl =
    'https://github.com/cliallo-shiki/PicaKeep/releases';

/// 读取不到安装包版本时使用的 User-Agent 兜底值。
///
/// GitHub 对**完全没有 User-Agent** 的请求实测返回 403，所以客户端必须显式
/// 携带一个有意义的 UA；能读到版本时会在 [GitHubReleaseClient] 里拼成
/// `PicaKeep/<version> (Flutter; <platform>)`，读不到时用本常量顶上。
/// 兜底值不带平台名，避免在桌面端谎称自己是 Android。
const defaultGitHubUserAgent = 'PicaKeep (Flutter)';

/// release 附带的一个可下载资产（这里只关心 Android APK）。
class GitHubReleaseAsset {
  const GitHubReleaseAsset({required this.name, required this.downloadUrl});

  /// 资产在 GitHub 上的文件名，例如 `PicaKeep-1.9.24-android-arm64-v8a.apk`。
  final String name;

  /// 资产的公开下载地址（`browser_download_url`）。
  final Uri downloadUrl;

  /// 是否是可以交给 Android 安装器的 arm64-v8a APK。
  ///
  /// 同时要求 `.apk` 后缀：桌面 deb/zip 资产名里也可能出现 `arm64-v8a`，
  /// 但只有 APK 能进系统安装流程；这里宁可不给下载入口，也不喂错文件。
  bool get isAndroidArm64Apk {
    final lower = name.toLowerCase();
    return lower.endsWith('.apk') && lower.contains('arm64-v8a');
  }
}

/// `GET /repos/{owner}/{repo}/releases` 系列接口里，检查更新与更新日志
/// 共用的那部分字段。
class GitHubRelease {
  const GitHubRelease({
    required this.tagName,
    required this.body,
    required this.htmlUrl,
    required this.assets,
    this.name = '',
    this.publishedAt,
    this.prerelease = false,
  });

  /// 原始 tag，例如 `v1.10.0`；去 `v` 与解析交给上层 service。
  final String tagName;

  /// release 名称（GitHub 的 `name`）；为空时上层用 [tagName] 当章节标题。
  final String name;

  /// release 正文（更新说明）原始 markdown，尾部可能混有 HTML 下载表。
  final String body;

  /// 发布时间（GitHub 的 `published_at`，UTC 时刻）；缺失或格式不符时为 null。
  ///
  /// 「更新日志」按它倒序排列；「检查更新」不使用该字段。
  final DateTime? publishedAt;

  /// 是否为预发布版本（GitHub 的 `prerelease`）。
  final bool prerelease;

  /// 面向用户的 release 网页地址。
  final Uri htmlUrl;

  final List<GitHubReleaseAsset> assets;

  /// 该 release 中的 Android arm64-v8a APK；没有则返回 null。
  GitHubReleaseAsset? get androidArm64Apk {
    for (final asset in assets) {
      if (asset.isAndroidArm64Apk) return asset;
    }
    return null;
  }
}

/// 检查更新失败的原因；上层据此换文案，但消息本身已可直接展示。
enum GitHubReleaseError {
  timeout,
  network,
  rateLimited,
  notFound,
  invalidResponse
}

/// 检查更新失败。只携带安全的用户文案，绝不包含原始响应或异常对象。
class GitHubReleaseException implements Exception {
  const GitHubReleaseException(this.message, this.kind);

  final String message;
  final GitHubReleaseError kind;

  @override
  String toString() => message;
}

/// release body 里的「下载」章节标题，例如 `### 下载`。
///
/// 实测 v1.9.24 的 body 是「markdown 正文 + `### 下载` + 一个 HTML 表格」，
/// 表格里的 8 个链接仍指向旧 owner，而且 `flutter_markdown` 不保证渲染内嵌
/// HTML。所以应用内展示前先在这里把它整段裁掉（标题及其后全部内容）。
final RegExp _downloadSectionHeading = RegExp(
  r'^#{1,6}[ \t\r]*(?:下载|download)[ \t\r]*$',
  multiLine: true,
  caseSensitive: false,
);

/// 裁掉 release body 尾部的 `### 下载` 章节（标题 + HTML 下载表）。
///
/// 没有该标题时原样返回；只做首尾空白清理，不改正文其它 markdown。
/// 检查更新的说明弹窗与后续「更新日志」页共用本函数，保证两处展示一致。
String trimGitHubReleaseBody(String body) {
  final heading = _downloadSectionHeading.firstMatch(body);
  final kept = heading == null ? body : body.substring(0, heading.start);
  return kept.trim();
}

/// 读取 GitHub Releases 的客户端（最新正式版 + release 列表）。
///
/// 两个调用方：「检查更新」只在用户手动点击时请求一次；「更新日志」页只在
/// 用户打开页面（或点「重试」）时请求一次。都不轮询、不在启动或打开关于页
/// 时自动联网。
///
/// **为什么必须显式设 User-Agent**：GitHub 对完全没有 UA 的请求返回 403
/// （2026-11-28 调研实测）；Dart 自带的 `Dart/<version> (dart:io)` 虽然能过，
/// 但无法标识本应用。有版本信息时 UA 为 `PicaKeep/<version> (Flutter;
/// <platform>)`，读不到版本时退回 [defaultGitHubUserAgent]。
///
/// **为什么跟随重定向（Dio 默认 true）**：release 资产下载会从 `github.com`
/// 跳到 `objects.githubusercontent.com`，未来 API 端点也可能加重定向；旧链路
/// 为安全审计刻意关掉了重定向，但这里没有那条需求，关掉只会埋雷。
///
/// **限流与缓存**：未认证的 GitHub REST API 按来源 IP 限 60 次/小时，所以每次
/// 请求都只发一次（`noRetry`，避免一次操作消耗多份额度），也不做后台刷新。
/// 本客户端保持无状态：是否缓存、何时重试由上层决定——「更新日志」的缓存见
/// `foundation/changelog_service.dart`；「检查更新」目前不缓存，每次手动点击
/// 都会真实请求一次。
class GitHubReleaseClient {
  GitHubReleaseClient({Dio? dio, String? userAgent})
      : _dio = dio ?? (Dio()..httpClientAdapter = RetryHttpClientAdapter()),
        _ownsDio = dio == null,
        _userAgent = userAgent {
    // 显式超时，量级沿用旧更新链路：连接 10s、接收 15s，合计最坏 25s，
    // 而关于页另加 30s 上限兜底，避免用户以为界面卡死。
    _dio.options.connectTimeout ??= const Duration(seconds: 10);
  }

  final Dio _dio;
  final bool _ownsDio;
  final String? _userAgent;

  /// 请求并解析最新正式版。
  ///
  /// 失败一律抛 [GitHubReleaseException]（用户可读文案）；成功才返回模型。
  Future<GitHubRelease> fetchLatestRelease() async {
    final userAgent = await _resolveUserAgent();
    try {
      final response = await _dio.get<String>(
        githubReleaseLatestApiUrl,
        options: _requestOptions(userAgent),
      );
      final data = response.data;
      // Dio 默认只把 2xx 当成功，这里仍显式判一次，避免代理/中间层异常返回。
      if (response.statusCode != 200 || data == null) {
        throw const GitHubReleaseException(
          'GitHub Releases 返回了无法识别的数据，请稍后重试',
          GitHubReleaseError.invalidResponse,
        );
      }
      return _parseRelease(data);
    } on GitHubReleaseException {
      rethrow;
    } on DioException catch (error) {
      throw _mapDioException(error);
    } on FormatException {
      throw const GitHubReleaseException(
        'GitHub Releases 返回了无法识别的数据，请稍后重试',
        GitHubReleaseError.invalidResponse,
      );
    }
  }

  /// 请求 release 列表（默认最新 30 个），供「更新日志」按版本分节展示。
  ///
  /// [perPage] 必须在 `1..100`（GitHub 单页上限）；本方法不翻页，第一页足够
  /// 展示最近若干版本，也避免多次消耗未认证 API 的小时额度。
  ///
  /// 返回顺序沿用 GitHub 的返回顺序（最新在前）。GitHub 列表实际按创建时间
  /// 排序，与展示需要的发布时间不完全一致，所以「按发布时间倒序」由上层
  /// `foundation/changelog_service.dart` 负责，本客户端不做有损重排。
  ///
  /// 单个 release 缺字段或字段类型不符时**跳过该条**：一组坏数据不该让整个
  /// 更新日志不可用。但响应整体不是 JSON 数组、或数组里没有一条可解析时，
  /// 说明接口形态可能已变化，按 [GitHubReleaseError.invalidResponse] 处理，
  /// 由上层降级到缓存而不是显示空页。
  Future<List<GitHubRelease>> fetchReleases({int perPage = 30}) async {
    RangeError.checkValueInInterval(perPage, 1, 100, 'perPage');
    final userAgent = await _resolveUserAgent();
    try {
      final response = await _dio.get<String>(
        githubReleasesApiUrl,
        queryParameters: {'per_page': perPage},
        options: _requestOptions(userAgent),
      );
      final data = response.data;
      if (response.statusCode != 200 || data == null) {
        throw const GitHubReleaseException(
          'GitHub Releases 返回了无法识别的数据，请稍后重试',
          GitHubReleaseError.invalidResponse,
        );
      }
      return _parseReleases(data);
    } on GitHubReleaseException {
      rethrow;
    } on DioException catch (error) {
      throw _mapDioException(error);
    } on FormatException {
      throw const GitHubReleaseException(
        'GitHub Releases 返回了无法识别的数据，请稍后重试',
        GitHubReleaseError.invalidResponse,
      );
    }
  }

  /// 释放底层连接；仅在客户端自己创建了 Dio 时生效。
  ///
  /// 检查更新与更新日志都是低频手动操作，上层每次加载完应调用一次，避免
  /// 连接的 HttpClient 长时间挂在内存里。
  void close() {
    if (_ownsDio) _dio.close(force: true);
  }

  /// 「检查更新」与「更新日志」共用的请求配置（UA、超时、重试策略、响应头）。
  ///
  /// 抽成一处是为了两处展示的行为完全一致：同一 UA 过 GitHub 反爬、同一超时
  /// 量级、同样一次点击只发一次请求（GitHub 按 IP 限 60 次/小时，自动重试会
  /// 把一份额度花多遍；失败后的重试由用户通过界面按钮决定）。
  Options _requestOptions(String userAgent) => Options(
        responseType: ResponseType.plain,
        followRedirects: true,
        sendTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 15),
        extra: const {'noRetry': true},
        headers: {
          'User-Agent': userAgent,
          'Accept': 'application/vnd.github+json',
          'X-GitHub-Api-Version': '2022-11-28',
        },
      );

  /// 构造 User-Agent；读不到安装包版本时退回常量。
  Future<String> _resolveUserAgent() async {
    final configured = _userAgent?.trim();
    if (configured != null && configured.isNotEmpty) return configured;
    var version = '';
    try {
      version = (await PackageInfo.fromPlatform()).version.trim();
    } catch (_) {
      // 版本只用于让 UA 更可追溯；读不到不影响请求，不能因此让检查更新失败。
    }
    if (version.isEmpty) return defaultGitHubUserAgent;
    return 'PicaKeep/$version (Flutter; ${Platform.operatingSystem})';
  }

  /// 把网络异常映射成可直接展示的文案。
  GitHubReleaseException _mapDioException(DioException error) {
    if (error.type == DioExceptionType.connectionTimeout ||
        error.type == DioExceptionType.sendTimeout ||
        error.type == DioExceptionType.receiveTimeout ||
        error.type == DioExceptionType.cancel) {
      return const GitHubReleaseException(
        '连接 GitHub 超时，请检查网络后重试',
        GitHubReleaseError.timeout,
      );
    }
    final statusCode = error.response?.statusCode;
    // 403 可能是限流、也可能是 GitHub 的反爬判定；429 明确是限流。
    if (statusCode == 403 || statusCode == 429) {
      return const GitHubReleaseException(
        'GitHub 暂时限制了更新检查，请稍后再试',
        GitHubReleaseError.rateLimited,
      );
    }
    if (statusCode == 404) {
      return const GitHubReleaseException(
        'GitHub 上还没有发布正式版本，暂时无法检查更新',
        GitHubReleaseError.notFound,
      );
    }
    return const GitHubReleaseException(
      '无法连接 GitHub，请检查网络后重试',
      GitHubReleaseError.network,
    );
  }

  /// 解析单个 release 的 JSON 文本。
  GitHubRelease _parseRelease(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Release payload is not a JSON object');
    }
    return _releaseFromMap(decoded);
  }

  /// 解析 release 列表 JSON 文本。
  ///
  /// 顶层必须是数组；单条 release 解析失败时跳过，保证一组坏数据不会让整页
  /// 不可用。数组非空却一条都解析不出来时抛 [FormatException]（调用处映射为
  /// `invalidResponse`），让上层降级到缓存，而不是显示一页「暂无内容」。
  List<GitHubRelease> _parseReleases(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! List) {
      throw const FormatException('Releases payload is not a JSON array');
    }
    final releases = <GitHubRelease>[];
    for (final item in decoded) {
      if (item is! Map) continue;
      try {
        releases.add(_releaseFromMap(item));
      } on FormatException {
        continue; // 跳过坏条目：更新日志允许少数 release 数据不完整。
      }
    }
    if (releases.isEmpty && decoded.isNotEmpty) {
      throw const FormatException('No usable release entries');
    }
    return releases;
  }

  /// 把一条 release 的 JSON map 映射成模型。
  ///
  /// 只有 `tag_name` 是硬要求：没有版本号的 release 无法成节，按格式异常让
  /// 「检查更新」失败、让列表解析跳过该条。`body` 类型不符沿用 B1 的严格口径
  /// （视为数据不可识别）；`name` / `published_at` / `prerelease` 只影响展示，
  /// 缺失或类型不符时降级为空值，不因此作废整条 release。
  GitHubRelease _releaseFromMap(Map<dynamic, dynamic> decoded) {
    final tagName = decoded['tag_name'];
    if (tagName is! String || tagName.trim().isEmpty) {
      throw const FormatException('Missing tag_name');
    }
    final body = decoded['body'];
    if (body != null && body is! String) {
      throw const FormatException('Invalid release body');
    }
    final name = decoded['name'];
    final htmlUrl =
        _httpsUrl(decoded['html_url']) ?? Uri.parse(githubReleasesPageUrl);
    final assets = <GitHubReleaseAsset>[];
    final rawAssets = decoded['assets'];
    if (rawAssets is List) {
      for (final asset in rawAssets) {
        if (asset is! Map) continue;
        final assetName = asset['name'];
        final downloadUrl = _httpsUrl(asset['browser_download_url']);
        if (assetName is! String ||
            assetName.trim().isEmpty ||
            downloadUrl == null) {
          continue; // 跳过坏项，不让单个异常资产拖垮整次检查。
        }
        assets.add(
          GitHubReleaseAsset(name: assetName, downloadUrl: downloadUrl),
        );
      }
    }
    return GitHubRelease(
      tagName: tagName,
      name: name is String ? name.trim() : '',
      body: body is String ? body : '',
      publishedAt: _parsePublishedAt(decoded['published_at']),
      prerelease: decoded['prerelease'] == true,
      htmlUrl: htmlUrl,
      assets: assets,
    );
  }

  /// GitHub 的 `published_at` 是 ISO-8601 UTC 时刻；缺失/格式不符时按
  /// 「没有发布时间」处理（更新日志把该节排到末尾），不作废 release。
  static DateTime? _parsePublishedAt(Object? value) {
    if (value is! String || value.isEmpty) return null;
    return DateTime.tryParse(value);
  }

  /// 只接受 HTTPS 链接，避免把 HTTP 或非 URL 字符串塞进下载链路。
  static Uri? _httpsUrl(Object? value) {
    if (value is! String || value.isEmpty) return null;
    final uri = Uri.tryParse(value);
    return uri != null && uri.scheme == 'https' ? uri : null;
  }
}
