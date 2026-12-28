import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';

/// EH 站点过滤器旁路开关的唯一持久化读写点。
///
/// 存在 EH **源数据**（`comic_source/ehentai.data`）里而不是全局定长
/// `appdata.settings` 槽位：源数据本来就有完整的读/写/失败回滚链路，退出登录
/// 只清 `token` 与 `name`，开关值不会随退出丢失。
///
/// 键不存在即 `false`（默认关闭，行为与 036 之前一致），无需迁移脚本。
const ehSiteFilterBypassDataKey = 'ehSiteFilterBypass';

/// 两处开关（源设置 / 搜索选项）共用的副标题文案。
const ehSiteFilterBypassDescription =
    '打开后忽略 EH 账号侧的排除语言 / 标签 / 上传者过滤；不影响 App 本地屏蔽词';

/// [source] 缺省时取已注册的 `ehentai` 源；源尚未注册时按默认关闭处理。
bool readEhSiteFilterBypass({ComicSource? source}) =>
    (source ?? ComicSource.find('ehentai'))
            ?.data[ehSiteFilterBypassDataKey] ==
        '1';

/// 写入并落盘。失败时 [ComicSourcePreferences.saveSourceData] 会把内存值回滚
/// 后 rethrow，调用方只需处理错误提示。
///
/// [notify] 为 `false` 时不广播"源可用性变化"，用于提交搜索选项这种"只改偏好、
/// 不希望触发列表重建 / 额外重搜"的场景。
Future<void> writeEhSiteFilterBypass(ComicSource source, bool enabled,
        {bool notify = true}) =>
    ComicSourcePreferences.saveSourceData(
        source, ehSiteFilterBypassDataKey, enabled ? '1' : '0',
        notify: notify);
