/// JM 图片重组**调度策略**的设置槽读写：纯定义 + 纯函数，不碰 IO / UI / `appdata`。
///
/// ## 槽位（已核实，不是拍脑袋）
///
/// 占 **`settings[132]`** —— 布局「阅读器与图像」段（125..134）的预留区
/// 132..134 的**第一格**。核实依据：
/// 1. `settings_layout_map.dart` 的 `kSettingsLayoutReservedRanges` 对该段的登记
///    是「startSlot 132 / endSlot 134」，并明确写「禁止占用 128–130（159/160/165
///    派生组）与 131（179）」；
/// 2. 段尾规则「模块内从低索引向高索引依次占用，保持尾部连续空位」
///    ⇒ 第一格是 132；
/// 3. 132 当前是 `''` 预留（`base.dart` 默认数组 `//132 预留：阅读器与图像段`），
///    且全仓库 grep 没有任何 `= 132` 的设置索引常量占用它。
///
/// 本项与 `settings[131]`（056 JM 重组内存上限）**同段相邻**，语义也相邻；
/// 131 是「准入上限」（单页能拼多大），132 是「调度策略」（开几路、给多少预算），
/// 两者正交、不复用同一个槽。
///
/// ## 为什么编码成 JSON 单槽
///
/// 策略是三个字段（模式 / 并发 / 预算）的**组合**，拆成三个槽会占掉 132..134
/// 全部预留位。布局维护规则（057 R12）允许「优先把多项合并进一个版本化 JSON
/// 槽」，本项取这条路：`'{}'` 表示全部取默认，缺字段 / 脏字段逐项回落默认，
/// 因此**任何**解析失败都不会把用户卡在无效设置上。
///
/// ## 快照语义（照抄 [jmDownloadImageEncodingSettingIndex]）
///
/// - 阅读侧（`JmPageLoader` / 本地补图）读**当前**设置，改完即生效；
/// - 下载任务在入队时把策略**快照**进 `OnlineDownloadTask`，切设置不影响已入队
///   的任务（与 `jmImageEncoding` / `jmRecombineMemoryLimit` 同一约定）。
library;

import 'dart:convert';

import 'image_pipeline/jm_recombine_schedule_policy.dart';

/// 设置索引：阅读器与图像段的预留区首格（132）。
const int jmRecombineScheduleSettingIndex = 132;

/// 默认值（产品拍板）：智能 / 3 路 / 768 MiB。
const JmRecombineSchedulePolicy defaultJmRecombineSchedulePolicy =
    JmRecombineSchedulePolicy.defaultPolicy;

/// 解析 JSON 编码的策略。
///
/// 逐字段吸附而不是整体丢弃：用户把并发改坏只应该丢这一个字段，不该把已经
/// 选好的 768 MiB 预算也一起重置。非 Map / 坏 JSON 一律回落默认。
JmRecombineSchedulePolicy parseJmRecombineSchedulePolicy(Object? raw) {
  if (raw is! String || raw.trim().isEmpty) {
    return defaultJmRecombineSchedulePolicy;
  }
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    return defaultJmRecombineSchedulePolicy;
  }
  if (decoded is! Map) return defaultJmRecombineSchedulePolicy;
  return JmRecombineSchedulePolicy(
    mode: JmRecombineScheduleMode.parse(decoded['mode']),
    maxConcurrent: snapJmRecombineConcurrency(decoded['maxConcurrent']),
    memoryBudgetMib: snapJmRecombineBudgetMib(decoded['memoryBudgetMib']),
  );
}

/// 编码成设置槽字符串。字段名是落盘契约，不得随意改名。
String encodeJmRecombineSchedulePolicy(JmRecombineSchedulePolicy policy) =>
    jsonEncode(<String, Object>{
      'mode': policy.mode.value,
      'maxConcurrent': policy.maxConcurrent,
      'memoryBudgetMib': policy.memoryBudgetMib,
    });

/// 读取当前设置；短数组（180/231 项以外的历史盘）/ 空串 / 脏值都回落默认。
JmRecombineSchedulePolicy readJmRecombineSchedulePolicy(
        List<String> settings) =>
    parseJmRecombineSchedulePolicy(
        settings.length > jmRecombineScheduleSettingIndex
            ? settings[jmRecombineScheduleSettingIndex]
            : null);

/// 写入当前设置数组（**只改内存里的 live 数组**，落盘由调用方的
/// `appdata.updateSettings()` / `ComicSourcePreferences.save` 负责）。
///
/// 为什么给这个函数：归一化与设置页保存必须用**同一份**编码逻辑，
/// 否则「读出来的值」与「写进去的值」可能不是同一个字符串。
void writeJmRecombineSchedulePolicy(
    List<String> settings, JmRecombineSchedulePolicy policy) {
  settings[jmRecombineScheduleSettingIndex] =
      encodeJmRecombineSchedulePolicy(policy);
}

/// `readSettings` / `updateSettings` / `readDataFromJson` 共用的归一化。
String normalizeJmRecombineSchedulePolicy(Object? raw) =>
    encodeJmRecombineSchedulePolicy(parseJmRecombineSchedulePolicy(raw));
