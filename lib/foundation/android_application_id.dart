import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

/// `storage_access` 通道名。**唯一出处**：换包名 / 改通道名只改这里。
///
/// 通道名是 Dart / Kotlin 两侧约定的标识符，**技术上不要求等于 applicationId**；
/// 但本项目的通道前缀刻意跟随包名，换前缀必须**同时**改 `MainActivity.kt` 的
/// 各 `*_CHANNEL` 常量，否则通道直接不通。
const String kStorageAccessChannelName = 'shiki.picakeep/storage_access';

/// 运行时查询「自身 applicationId（Android 包名）」。
///
/// ## 为什么需要它
///
/// `.../Android/data/<pkg>/...`、`.../Android/obb/<pkg>/...` 这类路径必须判断
/// 「这个容器属不属于自己」：别的应用的容器只有 root / Shizuku 才碰得到。这个
/// 判断过去把 applicationId 写死成字面量，一旦换包名，新包**自己**
/// 的容器就会被误判成「别的应用」，被推去走特权路径。
///
/// 这里通过既有的 `storage_access` MethodChannel（`MainActivity` 里的
/// `MethodCallHandler`）新增的 `getApplicationId` 方法取 `context.packageName`
/// ——即运行时真正的 applicationId。以后换包名只需改
/// `android/app/build.gradle.kts` 一行。
///
/// 通道名见 [kStorageAccessChannelName]。
///
/// ## 取不到时的取舍（调用方必须遵守）
///
/// 非 Android、通道未注册 / 不可用、返回空或空白 → 返回 `null`，表示
/// 「不知道自己的包名」。调用方**必须按安全侧**处理：把路径当作「自己的」容器，
/// 不启用 root / Shizuku。理由是两条错误的代价不对称：
///
///   - 把「别人的」当「自己的」：直接 IO 只会失败或权限不足，走既有的失败 /
///     回退分支，最坏是这一次操作报错，不会越权碰别人的数据；
///   - 把「自己的」当「别人的」：会主动去申请 root / Shizuku 特权写删，判断
///     一旦出错就是越权操作，还会把本不需要特权的正常流程掩盖成特权流程。
///
/// 所以这里宁可「不知道」也不猜，且**不保留任何写死的旧包名兜底**——那等于把
/// 换包名的问题留一半。
class AndroidApplicationId {
  AndroidApplicationId._();

  static const MethodChannel _channel =
      MethodChannel(kStorageAccessChannelName);

  /// 已成功解析的自身包名；`null` 表示「未知」（含尚未解析）。
  static String? _resolved;

  /// 进行中的解析：并发调用共享同一次通道往返，避免重复 invoke。
  static Future<String?>? _pending;

  /// 测试用：覆盖平台判断（单测跑在桌面上，`Platform.isAndroid` 恒为 false）。
  @visibleForTesting
  static bool? androidPlatformOverride;

  /// 测试用：清空缓存与平台覆盖。
  @visibleForTesting
  static void debugResetForTest({String? resolved}) {
    _resolved = resolved;
    _pending = null;
    androidPlatformOverride = null;
  }

  static bool get _isAndroid => androidPlatformOverride ?? Platform.isAndroid;

  /// 解析自身包名；非 Android 或取不到时返回 `null`（未知）。
  ///
  /// 只缓存成功结果，失败不缓存：通道可能尚未就绪，下次调用可重试。
  static Future<String?> resolve() async {
    final cached = _resolved;
    if (cached != null) {
      return cached;
    }
    final pending = _pending;
    if (pending != null) {
      return pending;
    }
    final future = _load();
    _pending = future;
    try {
      return await future;
    } finally {
      if (identical(_pending, future)) {
        _pending = null;
      }
    }
  }

  static Future<String?> _load() async {
    if (!_isAndroid) {
      return null;
    }
    try {
      final value = await _channel.invokeMethod<String>('getApplicationId');
      final normalized = value?.trim() ?? '';
      if (normalized.isEmpty) {
        return null;
      }
      _resolved = normalized;
      return normalized;
    } catch (_) {
      // 通道不可用 / 原生侧未实现：保持「未知」，由调用方走安全侧。
      return null;
    }
  }
}
