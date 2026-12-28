/// JM 图片重组的**并发 / 内存预算策略**：纯 Dart、纯函数。
///
/// ## 为什么需要这个文件
///
/// 重组调度器原来的两道锁叠在一起把 JM 内页压成了串行：
/// 1. `ImageWorkScheduler.maxConcurrent = 1`（硬串行）；
/// 2. 每个任务按**整个档位**（128/256 MiB）预占 `estimatedBytes`，
///    256 MiB 的预算因此只够 1 张。
///
/// 实测单张 386 ms，26 张串行约 10 秒。本文件只负责回答「这张设备该开几个
/// 并发、最多给多少预算」这两个纯计算问题；把策略从调度器、平台探测、设置读取
/// 里拆出来，才能不改 `ImageWorkScheduler`（公共设施，别的模块在用）就做到
/// 可单测、可解释。
///
/// ## 分层
///
/// - 本文件：**只算数与编码**。不 import flutter、不碰 IO、不读全局残留状态；
/// - `jm_image_recombine.dart`：把本文件的结果交给调度器，负责准入/执行/重试；
/// - `jm_recombine_schedule.dart`：策略的设置槽读写（纯函数，同样不碰 IO）；
/// - `lib/pages/settings/download_settings.dart`：呈现与保存。
library;

/// 调度模式。
///
/// 智能模式按「系统实时可用内存」推算并发；固定模式严格使用用户所选并发，
/// 但仍受内存预算夹住——否则用户选了 6 而预算只够 2 张，调度器会永久排队。
enum JmRecombineScheduleMode {
  smart('smart'),
  fixed('fixed');

  const JmRecombineScheduleMode(this.value);

  /// 设置槽 / JSON 的字符串编码。**不复用 enum 名**：`smart` 与 `fixed` 是
  /// 落盘契约，改 enum 名字不应该改盘上取值。
  final String value;

  /// 设置页展示名。
  String get label => switch (this) {
        smart => '智能',
        fixed => '固定',
      };

  /// 设置页说明。智能/固定各说清「谁在决定并发」，避免用户以为固定模式
  /// 可以突破内存上限。
  String get description => switch (this) {
        smart => '按系统实时可用内存自动决定并发；下载进行中阅读侧减半',
        fixed => '严格使用下方并行数；可用内存不足时仍会按预算下调',
      };

  static JmRecombineScheduleMode? tryParse(Object? value) {
    for (final mode in values) {
      if (mode.value == value) return mode;
    }
    return null;
  }

  /// 缺失 / 非法值一律回落默认模式（设置槽只由本应用写入，不做模糊解析）。
  static JmRecombineScheduleMode parse(Object? value) =>
      tryParse(value) ?? JmRecombineSchedulePolicy.defaultPolicy.mode;
}

/// 并发范围：3~6，粒度 1。
///
/// 为什么下限是 3 而不是 1：单张 386 ms，串行读一话要 10 秒；下限 3 是
/// 「打开就知道该并发」的默认体验。想要退回串行是**没有被产品化**的场景——
/// 真正内存吃紧时由 [JmRecombineSchedulePolicy.resolveConcurrency] 按预算自动
/// 降到 2/1，而不是让用户手动选 1。
const int minimumJmRecombineConcurrency = 3;
const int maximumJmRecombineConcurrency = 6;

/// 内存预算：256 MiB ~ 1.2 GiB，步长 256 MiB（256/512/768/1024/1280）。
const int minimumJmRecombineBudgetMib = 256;
const int maximumJmRecombineBudgetMib = 1280;
const int jmRecombineBudgetStepMib = 256;

/// 预算可选档位（设置页下拉直接用它，保证 UI 与解析器同一份真相）。
List<int> jmRecombineBudgetMibOptions() => <int>[
      for (var mib = minimumJmRecombineBudgetMib;
          mib <= maximumJmRecombineBudgetMib;
          mib += jmRecombineBudgetStepMib)
        mib,
    ];

/// 合法预算档位吸附：往下取到最近档，再夹到 [最小值, 最大值]。
///
/// 为什么**往下**取：预算是硬上限，往上取会把脏值「升级」成更多内存消耗；
/// 往下取最坏只是保守一点。`0` / 负数 / 非 256 倍数（旧盘脏值）都能安全落地。
int snapJmRecombineBudgetMib(Object? raw) {
  final parsed = raw is int
      ? raw
      : raw is String
          ? int.tryParse(raw.trim())
          : null;
  if (parsed == null || parsed <= minimumJmRecombineBudgetMib) {
    return minimumJmRecombineBudgetMib;
  }
  if (parsed >= maximumJmRecombineBudgetMib) {
    return maximumJmRecombineBudgetMib;
  }
  return (parsed ~/ jmRecombineBudgetStepMib) * jmRecombineBudgetStepMib;
}

/// 并发吸附：夹到 [minimumJmRecombineConcurrency, maximumJmRecombineConcurrency]。
int snapJmRecombineConcurrency(Object? raw) {
  final parsed =
      raw is int ? raw : raw is String ? int.tryParse(raw.trim()) : null;
  if (parsed == null) return JmRecombineSchedulePolicy.defaultPolicy.maxConcurrent;
  return parsed.clamp(
      minimumJmRecombineConcurrency, maximumJmRecombineConcurrency);
}

/// JM 重组的并发 / 内存策略。
///
/// 不可变值对象：相等性按字段比较，便于设置页「值没变就不写盘」和测试断言。
///
/// ## 三个字段各自回答什么
///
/// * [mode]：谁来决定并发（实时内存 / 用户选的数）；
/// * [maxConcurrent]：**并发上限**，任何模式下都是硬顶；
/// * [memoryBudgetMib]：调度器总预算**上限**，任何模式下都是硬顶。
///
/// 单张图的预留额度**不是**这三个字段之一，而是
/// [perImageWorkingBytes] —— 这一点是本次改动的核心，见它的注释。
class JmRecombineSchedulePolicy {
  const JmRecombineSchedulePolicy({
    this.mode = JmRecombineScheduleMode.smart,
    this.maxConcurrent = 3,
    this.memoryBudgetMib = 768,
  });

  /// 产品默认：智能 / 3 路 / 768 MiB。
  ///
  /// 768 MiB ÷ 128 MiB = 6 张名义上限，但被 `maxConcurrent = 3` 夹住，
  /// 所以智能模式在内存充足的设备上实际并发就是 3。
  static const defaultPolicy = JmRecombineSchedulePolicy();

  /// 每张图在调度器里预占的工作内存。
  ///
  /// **这是「单张最多吃多少」，不是并发分母。** 取值沿用
  /// `JmRecombineLimits.maximumWorkingBytes`（128 MiB）——056 的
  /// `JmRecombineLimits.admit` 保证：任何被准入的页，其估算工作集
  /// `<= ceilingBytes`；而设置里的重组上限最高只到 256 MiB，128 MiB 覆盖
  /// 绝大多数页。超过 128 MiB 的页照样能跑，只是实际占用会短时超过预留值。
  ///
  /// 为什么必须是它而不是整个档位：旧代码传
  /// `estimatedBytes: maximumWorkingBytes`（128/256 MiB），256 MiB 预算下
  /// 只够 1 张 —— 只改 `maxConcurrent` 而不改这里，并发永远起不来。
  ///
  /// 为什么不抽到 [JmRecombineLimits] 里：那个文件为了 056 的 JSON 兼容
  /// 保持「默认 128 MiB」的历史语义不变，新策略不该反向依赖它。
  static const int perImageWorkingBytes = 128 << 20;

  /// 原生可用内存不可用（`PicakeepImageEngine.isAvailable == false`，
  /// 或读数为 0）时的并发上限：`min(maxConcurrent, 2)`。
  ///
  /// 为什么是 2 而不是 1：拿不到内存读数就退回合围串行，等于新功能在
  /// Linux/未打包环境完全失效；2 是「至少证明并发通路有效、又不至于凭空调
  /// 太满」的保守值（每张 128 MiB，2 张 256 MiB < 默认 768 MiB 预算）。
  static const int unknownMemoryConcurrency = 2;

  final JmRecombineScheduleMode mode;

  /// 并发上限（3~6）。构造时不做断言，由 [snapJmRecombineConcurrency] /
  /// 设置解析保证合法；直接构造非法值只影响自身计算结果，不会污染全局。
  final int maxConcurrent;

  /// 内存预算上限（MiB，256~1280，步长 256）。
  final int memoryBudgetMib;

  /// 内存预算（字节）。
  int get memoryBudgetBytes => memoryBudgetMib << 20;

  /// 并发上限的**字节**形式：`maxConcurrent * perImageWorkingBytes`。
  ///
  /// 用于把「用户选的绝对并发」翻译成调度器要的字节预算。见
  /// [resolveMemoryBudgetBytes] 的注释。
  int get concurrencyBudgetBytes => maxConcurrent * perImageWorkingBytes;

  /// 模式相关的分支：固定模式下预算是「并发上限的字节形式」与可用内存的较小值
  /// （见 [resolveMemoryBudgetBytes]），智能模式下预算就是用户选的档位。
  bool get isFixed => mode == JmRecombineScheduleMode.fixed;

  /// 本次应开的并发数。
  ///
  /// [availableMemoryBytes]：系统可用内存（原生读数，不可用传 0）。
  /// [isReading]：调用方是阅读侧（`true`）还是下载侧（`false`）。
  /// [downloadActive]：是否有 JM 下载任务正在跑。
  ///
  /// 算法：
  /// 1. 原生读数不可用 → `min(maxConcurrent, 2)`（固定模式同样适用：
  ///    拿不到内存就没法证明预算成立，只降不升）；
  /// 2. `reserve = 256 MiB + available / 4`（沿用
  ///    `OrdinaryJpegCoverPlan.fitsAvailableMemory` 的储备公式）；
  /// 3. `budget = min(memoryBudgetMib << 20, available - reserve)`；
  /// 4. `budget <= 0` → 1（可用内存已经低于储备线，只保留最小并发）；
  /// 5. `budget / perImageWorkingBytes` → clamp 到 `[1, maxConcurrent]`；
  /// 6. 只有**智能模式**才按 `downloadActive` 给阅读侧减半；固定模式是用户
  ///    明确指定，不做隐式降档（但仍受第 5 步的预算夹取）。
  ///
  /// 第 6 条的语义：下载在跑时**阅读侧**拿到的并发减半，下载侧不变——
  /// 两者共用一个调度器，谁被叫到就按谁的视角算。
  int resolveConcurrency({
    required int availableMemoryBytes,
    required bool isReading,
    required bool downloadActive,
  }) {
    final cap = snapJmRecombineConcurrency(maxConcurrent);
    // 第 1 步：原生不可用（0 或负数）与 Linux 等未支持平台同路。
    if (availableMemoryBytes <= 0) {
      return cap < unknownMemoryConcurrency ? cap : unknownMemoryConcurrency;
    }
    final budget = resolveMemoryBudgetBytes(
        availableMemoryBytes: availableMemoryBytes);
    if (budget <= 0) return 1;
    // 第 5 步：预算能装下几张。整数除法即向下取整（装不满一张不算一张）。
    final byBudget = budget ~/ perImageWorkingBytes;
    var concurrency = byBudget.clamp(1, cap);
    if (mode == JmRecombineScheduleMode.smart &&
        isReading &&
        downloadActive) {
      // 第 6 步：ceil(concurrency / 2)，且至少 1。
      concurrency = (concurrency + 1) ~/ 2;
    }
    return concurrency < 1 ? 1 : concurrency;
  }

  /// 折算后的调度器内存预算（字节）。
  ///
  /// `ImageWorkScheduler` 的准入只有一条：`活跃 < maxConcurrent &&
  /// _reserved + job.bytes <= memoryBudgetBytes`，而每个 job 只预留
  /// [perImageWorkingBytes]。所以「能开几路」= 预算能装下几个 perImage。
  ///
  /// * **智能**：预算 = `min(用户档位, available - reserve)`。用户档位（如 768 MiB）
  ///   通常比 `maxConcurrent * 128 MiB` 大，多出来的余量是**故意的**：极少数
  ///   超过 128 MiB 的大页在运行时实际占用更多，余量让它们不至于把后面排队的
  ///   小页一起堵死；实际并发仍由 `maxConcurrent` 硬夹。
  /// * **固定**：并发是用户拍板的绝对数。若仍按档位给预算而档位又小于
  ///   `maxConcurrent * 128 MiB`（比如固定 6 路 + 256 MiB 档），`_drain` 会在
  ///   预算上卡死，实际并发永远低于设置页显示的数字。所以固定模式取
  ///   `min(available - reserve, max(档位, maxConcurrent * 128 MiB))` ——
  ///   固定的**是并发**，可用内存这条安全上限依然成立。
  ///
  /// 原生读数不可用（`<= 0`）时只能退回「不依赖可用内存」的口径：智能模式给
  /// 用户档位，固定模式给 `max(档位, 并发上限字节)`；此时并发本身已被
  /// [resolveConcurrency] 压到 2。
  int resolveMemoryBudgetBytes({required int availableMemoryBytes}) {
    final configured = memoryBudgetBytes;
    if (availableMemoryBytes <= 0) {
      return _max(configured, concurrencyBudgetBytes);
    }
    final reserve = (256 << 20) + availableMemoryBytes ~/ 4;
    final affordable = availableMemoryBytes - reserve;
    // 可用内存已经低于储备线：不做「按可用内存打折」，因为打折会算出 0 或负数，
    // 而调度器断言要求预算 > 0。调用方此时拿到 1 路并发（见 resolveConcurrency）。
    if (affordable <= 0) return _max(configured, concurrencyBudgetBytes);
    if (isFixed) {
      return _min(affordable, _max(configured, concurrencyBudgetBytes));
    }
    return _min(configured, affordable);
  }

  /// 设置页上「智能模式实际会开几路」的预测，用于给用户解释。
  ///
  /// 与 [resolveConcurrency] 同一份算术，只是把调用方视角固定为阅读侧、
  /// 无下载（也就是用户打开设置页时的典型状态）。
  int predictedSmartConcurrency(int availableMemoryBytes) =>
      resolveConcurrency(
          availableMemoryBytes: availableMemoryBytes,
          isReading: true,
          downloadActive: false);

  /// 值相等：设置页用它判断「用户没改」，避免无意义写盘与调度器重建。
  @override
  bool operator ==(Object other) =>
      other is JmRecombineSchedulePolicy &&
      other.mode == mode &&
      other.maxConcurrent == maxConcurrent &&
      other.memoryBudgetMib == memoryBudgetMib;

  @override
  int get hashCode => Object.hash(mode, maxConcurrent, memoryBudgetMib);

  /// 诊断/日志用，不带任何用户隐私（只有三个数字与一个模式名）。
  @override
  String toString() => 'JmRecombineSchedulePolicy(mode: ${mode.value}, '
      'maxConcurrent: $maxConcurrent, memoryBudgetMib: $memoryBudgetMib)';
}

int _min(int a, int b) => a < b ? a : b;

int _max(int a, int b) => a > b ? a : b;
