/// `settings[]` 下标：Pixiv 收藏队列数量外显开关（新布局 152；旧布局 166）。
///
/// Only the visible numerical caption is optional; queue state stays intact.
const int pixivBookmarkQueueCountsSettingIndex = 152;

String normalizePixivBookmarkQueueCounts(String? raw) => raw == '1' ? '1' : '0';

bool showPixivBookmarkQueueCounts(List<String> settings) =>
    settings.length > pixivBookmarkQueueCountsSettingIndex &&
    settings[pixivBookmarkQueueCountsSettingIndex] == '1';
