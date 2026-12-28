/// 「更新下载渠道」的档位与设置槽落点：关于页的选择器与「检查更新」的端点
/// 选择共用这里的定义，避免两处各自写字符串字面量而漂移。
library;

/// 「更新下载渠道」在设置数组里的落点（当前布局 222）。
///
/// 为什么是 222：18 计划把旧索引 167 的空占位转正为「其他/系统」段的通用预留，
/// 本功能取用该槽（057 登记表已由「预留」改为「在用」）。**不改 `base.dart` 的
/// 默认值**——222 的默认值保持空串 `''`：项目既有惯例是「预留位默认空串，读取
/// 侧归一化后回落默认档」，占用时不需要动默认数组，也就不会影响布局迁移与
/// `settings_layout_map_test` 对预留槽默认值的约束。
const int kUpdateChannelSettingIndex = 222;

/// 检查更新使用的 GitHub Releases 渠道。
///
/// 两档对「版本」的口径不同：
/// * [stable]（正式）：只认**严格正式版**。不能只靠 `releases/latest`——该端点
///   仅排除发布时手动勾选的 `prerelease` 标记，发布者漏勾时会把 beta 当正式版
///   返回（实测 `v1.10.1-beta` 未勾预发布）。所以正式档同样查 releases 列表，
///   再按「`prerelease` 标记 + tag 预发布后缀」双重过滤，过滤逻辑见
///   `foundation/app_update_service.dart` 的 `pickLatestStableRelease`；
/// * [beta]（测试）：允许预发布版，走 `releases` 列表取最新一条（`latest` 端点
///   会跳过已勾`prerelease` 的条目，看不到测试版）。
enum UpdateChannel {
  /// 正式版渠道。
  stable('stable'),

  /// 测试渠道（包含 GitHub 标记为 prerelease 的预发布版）。
  beta('beta');

  const UpdateChannel(this.value);

  /// 写进 `settings[kUpdateChannelSettingIndex]` 的稳定字符串。
  ///
  /// 落盘值只用于区分档位，不参与语义解析之外的任何逻辑；改名会改变盘上含义，
  /// 属于迁移级变更，不能随手改。
  final String value;
}

/// 默认渠道：设置缺失、为空串或为脏值时使用。
const UpdateChannel defaultUpdateChannel = UpdateChannel.stable;

/// 把设置里的原始值归一化成已知渠道。
///
/// 222 是原「其他/系统」段的预留位，老用户盘上它要么不存在、要么是空串，
/// **空串不代表 beta**；空串的实际含义是「从未选择过」= 保持默认的正式渠道。
/// 所以 null / 缺失 / 空串 / 任何脏值一律回落 [UpdateChannel.stable]，只有
/// 精确的 `beta`（允许首尾空白）才解析成测试渠道。这条归一化与项目其它
/// 预留位「空串=默认档、读侧兜底」的惯例一致，也保证未来若再加档位时旧值
/// 不会意外落进非默认档。
UpdateChannel parseUpdateChannel(String? raw) {
  if (raw == null) return defaultUpdateChannel;
  if (raw.trim() == UpdateChannel.beta.value) return UpdateChannel.beta;
  return defaultUpdateChannel;
}
