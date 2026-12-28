import 'package:picakeep/base.dart';

/// Pixiv 详情页作者横排作品数（新布局 153；旧布局 168）。
const int pixivAuthorPreviewCountSettingIndex = 153;

/// 相关推荐自定义每轮数量（新布局 154；旧布局 169）。
const int pixivRelatedBatchSizeSettingIndex = 154;

/// 相关推荐模式（新布局 155；旧布局 170）。
const int pixivRelatedModeSettingIndex = 155;
const String pixivRelatedModePixiv = 'pixiv';
const String pixivRelatedModeCustom = 'custom';
const int pixivDetailFeedDefaultCount = 5;
const int pixivAuthorPreviewMaximumCount = 30;
const int pixivRelatedMaximumBatchSize = 18;

int _normalizeCount(Object? raw, int maximum) {
  final int? value;
  if (raw is int) {
    value = raw;
  } else if (raw is String && RegExp(r'^[0-9]+$').hasMatch(raw.trim())) {
    value = int.tryParse(raw.trim());
  } else {
    value = null;
  }
  return value != null && value >= 1 && value <= maximum
      ? value
      : pixivDetailFeedDefaultCount;
}

int normalizePixivAuthorPreviewCount(Object? raw) =>
    _normalizeCount(raw, pixivAuthorPreviewMaximumCount);

int normalizePixivRelatedBatchSize(Object? raw) =>
    _normalizeCount(raw, pixivRelatedMaximumBatchSize);

String normalizePixivRelatedMode(Object? raw) =>
    raw is String && raw == pixivRelatedModeCustom
        ? pixivRelatedModeCustom
        : pixivRelatedModePixiv;

String readPixivRelatedMode([List<String>? settings]) =>
    normalizePixivRelatedMode((settings ?? appdata.settings)
        .elementAtOrNull(pixivRelatedModeSettingIndex));

/// null lets Pixiv determine this round's size; the stored manual count remains
/// available when the user switches back to custom mode.
int? readPixivRelatedRequestedCount([List<String>? settings]) =>
    readPixivRelatedMode(settings) == pixivRelatedModePixiv
        ? null
        : readPixivRelatedBatchSize(settings);

int readPixivAuthorPreviewCount([List<String>? settings]) =>
    normalizePixivAuthorPreviewCount((settings ?? appdata.settings)
        .elementAtOrNull(pixivAuthorPreviewCountSettingIndex));

int readPixivRelatedBatchSize([List<String>? settings]) =>
    normalizePixivRelatedBatchSize((settings ?? appdata.settings)
        .elementAtOrNull(pixivRelatedBatchSizeSettingIndex));
