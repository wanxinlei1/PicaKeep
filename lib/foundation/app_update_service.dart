import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/app_update.dart';
import 'package:picakeep/foundation/app_update_version.dart';
import 'package:picakeep/foundation/update_channel.dart';
import 'package:picakeep/network/github_release_client.dart';

/// 关于页「检查更新」的入口：GitHub Releases 是唯一数据源。
///
/// 只在用户手动点击时调用；启动与打开关于页都不联网
/// （test/about_update_section_test.dart 有对应断言）。
///
/// 每次调用都重新读取「更新下载渠道」设置，用户切换渠道后无需重启或重进页面，
/// 下一次检查立即按新渠道请求。
Future<AppUpdateRelease> loadLatestAppUpdate() =>
    AppUpdateService().fetchLatest();

/// 把 GitHub Releases 数据映射成 UI 使用的 [AppUpdateRelease]。
///
/// 网络抓取与 JSON 校验在 [GitHubReleaseClient]；这里只负责：
/// 1. 按「更新下载渠道」取 release：两档都查 releases 列表，正式档再做
///    「`prerelease` 标记 + tag 预发布后缀」双重过滤（见
///    [pickLatestStableRelease]），测试档不过滤；
/// 2. `tag_name` 去 `v` 后解析版本；
/// 3. `body` 裁掉尾部 HTML 下载表后作为更新说明；
/// 4. 从 `assets[]` 里挑 Android arm64-v8a APK 供后续直接下载；
/// 5. 把网络错误统一成 [AppUpdateException]（用户可读文案）。
///
/// **版本判定的口径完全不变**：远端 > 本地才提示新版本，≤ 都算已是最新，无效
/// tag 一律按失败处理；渠道只影响「拿哪一条 release」，不影响比较规则。
class AppUpdateService {
  AppUpdateService({GitHubReleaseClient? client, UpdateChannel? channel})
      : _injectedClient = client,
        _injectedChannel = channel;

  final GitHubReleaseClient? _injectedClient;

  /// 渠道覆盖（测试注入）；为 null 时读 live 设置。
  ///
  /// 为什么不在构造时直接读设置：检查更新是低频手动操作，切换渠道后应当立刻
  /// 生效；构造时快照会让「切到测试渠道 → 检查更新」仍用到旧渠道。生产入口
  /// [loadLatestAppUpdate] 每次 new 一个 service，天然取到最新值。
  final UpdateChannel? _injectedChannel;

  /// 本次检查使用的渠道；设置缺失/短数组/脏值时按 [parseUpdateChannel] 回落正式。
  UpdateChannel get _channel {
    final injected = _injectedChannel;
    if (injected != null) return injected;
    final settings = appdata.settings;
    // 启动早期/导入过程中的短数组按「未设置」处理（与读其它设置槽一致）。
    final raw = kUpdateChannelSettingIndex < settings.length
        ? settings[kUpdateChannelSettingIndex]
        : null;
    return parseUpdateChannel(raw);
  }

  /// 按当前渠道拉取最新版本。失败抛 [AppUpdateException]；成功才返回模型。
  Future<AppUpdateRelease> fetchLatest() async {
    final client = _injectedClient ?? GitHubReleaseClient();
    try {
      final release = await _fetchChannelRelease(client);
      if (release == null) {
        // 与正式渠道「GitHub 上还没有发布正式版本」的 404 同一种结果：没有可用
        // release 时按检查失败提示，绝不能静默当成「已是最新」。
        throw const AppUpdateException('GitHub 上还没有可用的版本，暂时无法检查更新');
      }
      return _toAppUpdateRelease(release);
    } on AppUpdateException {
      rethrow;
    } on GitHubReleaseException catch (error) {
      throw AppUpdateException(error.message);
    } on FormatException {
      throw const AppUpdateException('检查更新失败，GitHub 返回了无法识别的数据');
    } finally {
      // 只关闭自己创建的连接；注入的 client 归调用方管理。
      if (_injectedClient == null) client.close();
    }
  }

  /// 按渠道请求并返回 release；测试渠道列表为空时返回 null。
  Future<GitHubRelease?> _fetchChannelRelease(GitHubReleaseClient client) {
    switch (_channel) {
      case UpdateChannel.stable:
        // **为什么正式渠道也不能用 `/releases/latest`**：该端点只排除 GitHub
        // 标记为 `prerelease` 的条目，而 `prerelease` 是发布时手动勾选的标记、
        // 不会从 tag 名推断。发布者漏勾时 latest 会把 beta 当正式版返回
        // （2026-11-30 实测 `v1.10.1-beta` 的 `prerelease=false`，latest 直接
        // 返回了它）。所以正式渠道同样查 releases 列表，用
        // [pickLatestStableRelease] 按「`prerelease` 标记 + tag 预发布后缀」
        // 双重过滤后取第一条。
        //
        // 成本不变：列表接口与 latest 接口都是一次未认证 API 请求；取前 5 条
        // （与测试渠道一致）足够覆盖「最近几条里混着预发布」的情况，也不增加
        // 小时额度消耗。
        return client.fetchReleases(perPage: 5).then(pickLatestStableRelease);
      case UpdateChannel.beta:
        // **为什么测试渠道不能用 latest**：GitHub 的 `releases/latest` 明确排除
        // 预发布（prerelease）与草稿，选它永远看不到测试版；必须查 releases 列表。
        // 取前 5 条而不是 30：未认证 API 按 IP 限 60 次/小时，单页小一点不增加
        // 次数，也足够覆盖「最新一条就是测试版」的场景。
        return client.fetchReleases(perPage: 5).then(pickLatestRelease);
    }
  }

  static AppUpdateRelease _toAppUpdateRelease(GitHubRelease release) {
    final asset = release.androidArm64Apk;
    return AppUpdateRelease(
      version: versionFromTag(release.tagName),
      notes: trimGitHubReleaseBody(release.body),
      fileName: asset?.name,
      downloadUrl: asset?.downloadUrl,
      releaseUrl: release.htmlUrl,
    );
  }

  /// 把 release tag（如 `v1.10.0`）解析成 [AppUpdateVersion]。
  ///
  /// 只接受可识别的 SemVer；无法识别时抛 [AppUpdateException]，让 UI 显示
  /// 「检查更新失败」而不是崩溃或静默降级成「已是最新」。
  /// 后续「更新日志」页也用它解析各 release 的 tag。
  static AppUpdateVersion versionFromTag(String tagName) {
    final tag = tagName.trim();
    final withoutPrefix =
        tag.length > 1 && (tag.startsWith('v') || tag.startsWith('V'))
            ? tag.substring(1)
            : tag;
    try {
      return AppUpdateVersion.parse(withoutPrefix);
    } on FormatException {
      throw const AppUpdateException('检查更新失败，GitHub 上的最新版本号无法识别');
    }
  }
}

/// 从 release 列表里挑出「最新」的一条（按发布时间倒序），空列表返回 null。
///
/// **为什么还要排一次**：GitHub 列表接口实际按*创建时间*返回，而「新版本」的
/// 语义是*发布时间*；补发/回填 release 时两者可能不一致（「更新日志」页同样
/// 按发布时间倒序，见 `foundation/changelog_service.dart`）。列表已经是发布
/// 时间倒序时本函数等价于「取第一个」，不会改变正常情况下的选择。
///
/// 发布时间缺失的条目排到最后（无法判断新旧，不能顶掉有时间的条目）；时间
/// 完全相同时保持接口原序（`sort` 对相等元素不保证稳定，但同刻的二选一对
/// 「最新」没有可观察差异）。
GitHubRelease? pickLatestRelease(List<GitHubRelease> releases) {
  if (releases.isEmpty) return null;
  final sorted = List<GitHubRelease>.of(releases);
  sorted.sort((left, right) {
    final leftTime = left.publishedAt;
    final rightTime = right.publishedAt;
    if (leftTime == null && rightTime == null) return 0;
    if (leftTime == null) return 1;
    if (rightTime == null) return -1;
    return rightTime.compareTo(leftTime);
  });
  return sorted.first;
}

/// tag 名是否带 SemVer 预发布后缀（`-beta` / `-bata` / `-alpha` / `-rc` /
/// `-pre` / `-dev` …）。
///
/// 判据是「去掉可选的 `v`/`V` 前缀与 `+` 构建元数据后仍含 `-`」：SemVer 2.0.0
/// 的版本串形如 `core[-prerelease][+build]`，`-` 之后就是预发布标识，而正式版
/// 只会有 `+` 构建元数据。因此这条判据既覆盖拼写错误的 `-bata`，也覆盖将来
/// 新增的预发布名（`-nightly` 等），不需要枚举后缀白名单；同时
/// `1.10.0+build-1` 这类构建元数据里含 `-` 的正式版不会被误杀
/// （`-` 在 `+` 之后，剥掉构建元数据后不再含 `-`）。
///
/// **为什么不只看 GitHub 的 `prerelease` 字段**：那是发布时手动勾选的标记，
/// 发布者漏勾时真实 beta 会以 `prerelease=false` 出现（实测 `v1.10.1-beta`）。
/// 正式渠道必须再按 tag 名把这类漏勾的预发布排除掉。
bool hasPrereleaseSuffix(String tagName) {
  var tag = tagName.trim();
  if (tag.length > 1 && (tag.startsWith('v') || tag.startsWith('V'))) {
    tag = tag.substring(1);
  }
  final metadataStart = tag.indexOf('+');
  final withoutBuildMetadata =
      metadataStart < 0 ? tag : tag.substring(0, metadataStart);
  return withoutBuildMetadata.contains('-');
}

/// 从 release 列表里挑出「严格正式版」中按发布时间最新的一条；没有则 null。
///
/// 两条过滤条件**必须同时满足**：
/// 1. `!release.prerelease`——GitHub 显式标记为非预发布；
/// 2. `!hasPrereleaseSuffix(release.tagName)`——tag 名本身不带预发布后缀。
///
/// **为什么两条都要**：`prerelease` 是发布时手动勾选的标记，漏勾时 GitHub（以及
/// `/releases/latest`）都会把 beta 当正式版（实测 `v1.10.1-beta`）；只看
/// `prerelease` 就会把 beta 推给正式渠道用户。反过来只按 tag 名判也不够：作者
/// 可能刻意把 tag 后缀名写成无后缀的样子却勾了预发布，标记是显式信号，保留它
/// 才能尊重作者意图。
///
/// draft 不需要显式过滤：未认证的 GitHub releases 列表不返回草稿（草稿只对
/// 有写权限的账号可见），且 [GitHubRelease] 也不保留 `draft` 字段。
///
/// 排序复用 [pickLatestRelease]（按 `published_at` 倒序，缺失发布时间的排最后）。
GitHubRelease? pickLatestStableRelease(List<GitHubRelease> releases) {
  final stable = <GitHubRelease>[];
  for (final release in releases) {
    if (release.prerelease) continue;
    if (hasPrereleaseSuffix(release.tagName)) continue;
    stable.add(release);
  }
  return pickLatestRelease(stable);
}
