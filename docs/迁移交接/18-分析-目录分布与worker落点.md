状态: 已完成
类型: 诊断
# 分析 · 目录分布与 worker 落点

> 只读调查：未改任何代码、未构建、未安装；对设备只做 `find` / `du` / `ls` / `logcat -d` 查询，
> 未对 `/sdcard/1/pica/test/` 下任何条目写入、移动或删除。
>
> 设备：`192.168.5.71:5555` = **22127RK46C / Android 14 (SDK 34)**，即 `40-测量` §0.2 的「主力机」。
> 同一台 adb 上还挂着 K30i（`192.168.5.33`，SDK 29），**它没有这份数据集**，本报告数据全部来自 5.71。

## 结论（先看 4 条）

1. **目录分布：不是「一个大目录吃掉全部」，但同目录块足够长。**
   5,775 文件落在 **115 个含文件目录**里（另有 12 个目录不含文件，`find -type d` 共 **127**）。
   平均 **50.2** 文件/目录、中位 **28**、最大 **574**（占 9.9%）。最长一段连续同目录文件就是 574 个。
2. **同目录并发比例：TwinTrack ~94%，PicaKeep ~5%。**
   按「路径序 + 共享索引 + 齐步」模拟 4 worker：TwinTrack 模型 **94.0%** 的时刻 4 个 worker 全在同一目录
   （按字节加权 **91.8%**）；PicaKeep 现行队列 **5.1% / 5.0%**。
3. **「跨目录假设」不成立——而且方向是反的。**
   慢的那个（PicaKeep 27.232 s）**已经**在跨目录；快的那个（TwinTrack 22.9 s）**94% 挤在同一目录**。
   所以「PicaKeep 因 4 worker 挤同一目录而慢 4.3 s」被证伪；`70-勘误` §78 开的方子
   （「先按目录分组再分发」）**代码里早已实现并默认开启**（`spreadDirectories = true`），却没有换来领先。
4. **该不该按目录分组：对 PicaKeep 不该再往这个方向改（已经做了，且更慢）；对 TwinTrack 结构上有空间，
   但拿不出现有实测支持的秒数。** 定量收益被一处口径矛盾挡住：若 13.5 ms/create 成立，5,775 文件光 create
   就要 **78 s**，而 TwinTrack 实测 22.9 s。见 §4 与「未确认 1」。

## 1. 数据集目录分布（实测）

**路径更正（重要）**：任务书给的 `/sdcard/1/pica/test/测试集/测试集` **不是**这份数据集 —— 它现在只剩
`download.db` + `.nomedia` 两个文件。真正的 5,775 文件在**同级**的 `/sdcard/1/pica/test/测试集/3`：

```
$ adb -s 192.168.5.71:5555 shell ls -la '/sdcard/1/pica/test/测试集/'
drwxrws---   2 ... 24576 2026-11-02 20:22 2          ← 2 个文件（本轮某次复制的落点，非数据集）
drwxrws--- 110 ... 45056 2026-11-02 20:22 3          ← 5,775 文件 / 1.43 GiB ← 就是它
drwxrws---   2 ... 24576 2026-11-02 20:21 测试集      ← 2 个文件（空的）
```

统计命令（只用 `find`/`du`，全部只读）：

```powershell
adb -s 192.168.5.71:5555 shell "find '/sdcard/1/pica/test/测试集/3' -type f | wc -l"   # 5775
adb -s 192.168.5.71:5555 shell "find '/sdcard/1/pica/test/测试集/3' -type d | wc -l"   # 127
adb -s 192.168.5.71:5555 shell "find '/sdcard/1/pica/test/测试集/3' -type d -empty | wc -l"  # 9
adb -s 192.168.5.71:5555 exec-out sh -c "du -a '/sdcard/1/pica/test/测试集/3'"          # 每文件 KiB
```

> `toybox find` **不支持 `-printf`**（任务书第一条命令会静默返回空），所以走 `find | sed` 与 `du -a` 两条路。

| 指标 | 值 |
|---|---:|
| 文件数 | 5,775 |
| 目录数（含根） | 127 |
| **含文件的目录** | **115** |
| 不含文件的目录 | 12（其中 `-empty` 9 个，另 3 个只含空子目录） |
| 平均文件/目录 | **50.22** |
| 中位数 | 28 |
| 最大 | **574**（占 9.9%） |
| 最小 | 1 |
| 总字节 | 1,461.4 MiB（≈1.43 GiB），平均 **259.1 KiB/文件** |

**每目录文件数分布**

| 文件数区间 | 目录数 |
|---|---:|
| 1 | 14 |
| 2–4 | 1 |
| 5–16 | 15 |
| **17–64** | **67** |
| 65–256 | 14 |
| >256 | 4 |

**集中度**：top1 = 9.9%、top3 = 19.3%、top10 = 44.1% 的文件；按字节 top1 = 8.2%、top10 = 42.4%。
⇒ **没有单一目录垄断**（最大只有 574/5775），但**平均连续块 50 个文件**远超 4，
所以「按排序顺序取号」几乎必然让 4 个 worker 连续落在同一目录 —— 这就是 §3 的机制。

TOP5 目录（均为一部漫画/一套图）：

| 文件数 | 大小 | 目录 |
|---:|---:|---|
| 574 | 64.4 MiB | `[misoya]-我裤子脱了也能叫独角兽…[AI Generated]` |
| 277 | 28.9 MiB | `[misoya]-晓爷赏你一炮…` |
| 264 | 23.0 MiB | `[misoya] ❤【爱如此刻永恒】…` |
| 258 | 26.8 MiB | `[misoya]·塞西莉亚…` |
| 237 | 27.8 MiB | `[misoya]·椎名真昼…` |

## 2. 两边的文件分配策略（代码）

### 2.1 TwinTrack：**DFS 顺序 + 全局 `removeFirst()`，不按目录聚类**

`lib/features/transfer/application/transfer_engine.dart`

```dart
374:    final queue = Queue<_ScanNode>()
375:      ..addAll(context.directories)   // 127 个目录先入队
376:      ..addAll(context.files);        // 再全部文件
377:    var count = workerCount;          // 控制器默认 4；clamp 到 1..4
386:    final workers = List<Future<void>>.generate(count, (_) async {
387:      while (queue.isNotEmpty) {
389:        final node = queue.removeFirst();       // ← 共享队列，同步取号
```

- `context.files` 的入队顺序 = 扫描的 **DFS 顺序**：`_scanDirectory` 里 `for (final child in children)`
  递归，`_scanFile` 就地 `context.files.add(node)`（`:272-296`）。**同一目录的文件天然连续成块。**
- `_source.list()` 用 `Directory.listSync()`，**不排序**（`lib/data/fs/local_file_source.dart:99`），
  返回文件系统原始顺序 —— 但「同目录连续」这一点与顺序无关，恒成立。
- 无任何「按父目录分组 / 优先空目录」逻辑。`copy_worker.dart` 是单文件事务，不参与取件。

⇒ **TwinTrack 就是任务书假设的那个形状：按顺序 `next++`，不按目录聚类。**

### 2.2 PicaKeep：**按父目录分组 + 优先 `active == 0`，默认开启**

`lib/foundation/migration_fast_copy.dart`

```dart
574:  files.sort((a, b) => a.rel.compareTo(b.rel));   // 计划按相对路径升序
732:  bool spreadDirectories = true,                    // ← 默认 true
855:  final directoriesSpread = spreadDirectories && workerCount > 1;
857:  final queue = _FastCopyQueue(plan.files, spreadDirectories: directoriesSpread);
```

`lib/foundation/migration_fast_copy_queue.dart`（全文 53 行，`take()` 是核心）

```dart
 24:  _FastCopyFile? take() {
 25:    if (!_spread) return _next < files.length ? files[_next++] : null;   // 对照组：纯 next++
 26:    _FastCopyParent? selected;
 27:    var selectedIndex = -1;
 28:    for (var offset = 0; offset < _parents.length; offset++) {
 29:      final index = (_cursor + offset) % _parents.length;    // 轮转，不总挑第一个
 30:      final parent = _parents[index];
 31:      if (parent.next >= parent.files.length) continue;
 32:      if (selected == null || parent.active < selected.active) {   // ← 挑「在飞最少」的目录
 33:        selected = parent; selectedIndex = index;
 34:        if (parent.active == 0) break;                        // ← 有空闲目录就立刻用
 35:      }
 36:    }
 38:    if (selected == null) return null;
 39:    _cursor = (selectedIndex + 1) % _parents.length;
 40:    selected.active++;
 41:    return selected.files[selected.next++];
 42:  }
```

- 构造时按 `p.dirname(rel)` 建 `_byParent` 桶（`:8-14`）。
- `worker()` 在 `await` 前同步 `queue.take()`，`finally` 里 `queue.release(file)` 减 `active`。
- 上层调用点 `download_directory_migration.dart` **不传** `spreadDirectories`（只传 `knownTree`/`shouldStop`/
  `onProgress`），⇒ 生产走的就是 **默认 true**。

⇒ **PicaKeep 不是全局 `next++`：它已经是「按目录分组 + 负载均衡」的队列。**
`docs/迁移交接/00-全景.md:194`、`70-勘误-架构文档与历史报告.md:78` 里写的
「4 个 worker 共享索引 `next++`（`migration_fast_copy.dart:772`）」是**旧状态**，与当前代码不符（见「未确认 4」）。

## 3. 模拟：4 worker 同目录比例

**方法**：把 `find -type f` 拿到的 5,775 条真实相对路径（+ `du -a` 的真实字节数）灌进两个调度器的复刻实现，
4 worker，统计「每个采样时刻 4 个在飞文件分布在几个目录」。

- **TwinTrack**：`files` 按路径序（`sort by rel`）切块，`queue.removeFirst()` 等价于连续取号。
  TwinTrack 真实是 DFS 序，但**块内容与块长一致**（都是同目录连续），故该指标对「块内/块间顺序」不敏感。
- **PicaKeep**：逐行复刻 `migration_fast_copy_queue.dart:24-46`，包含 `_cursor` 轮转与 `active` 计数。

**模型 A：等耗时（齐步，即 `createbench` 的 pthread_barrier 场景）**

| | TwinTrack（路径序 + 共享索引） | PicaKeep（`spread=true`，生产默认） | PicaKeep（`spread=false`，对照组） |
|---|---:|---:|---:|
| 采样时刻 | 1,444 | 1,444 | 1,444 |
| 平均同刻目录数（有效并行度 E） | **1.068** | **3.834** | 1.068 |
| **4 个 worker 全在同一目录** | **94.0%** | **5.1%** | 94.0% |
| ≥3 个同一目录 | 97.6% | 5.2% | 97.6% |
| ≥2 个同一目录 | 100.0% | 5.9% | 100.0% |
| 同刻目录数 = 1/2/3/4 | 94.0/5.1/0.8/0% | 5.1/0.5/0.3/94.1% | 94.0/5.1/0.8/0% |

**模型 B：按真实字节加权（离散事件，不再齐步）**

| | TwinTrack | PicaKeep（`spread=true`） |
|---|---:|---:|
| 采样点 | 5,526 | 5,609 |
| 有效并行度 E | 1.085 | **3.835** |
| 全部在飞文件同目录 | **91.8%** | **5.0%** |
| 同刻目录数 = 1/2/3/4 | 91.8/8.0/0.2/0% | 5.0/0.6/0.1/94.2% |

**自检**：等耗时模型给出 94.0%，与切块解析值一致；两个时间模型（齐步 vs 字节加权）差异 2.2 个百分点，
不影响结论方向。

**关键读数**：
- TwinTrack 的时刻里，**只有 5–8% 的机会出现第二个目录**，94% 的时间 4 个 worker 在同一个目录排队。
- PicaKeep 反过来：**94% 的时间 4 个 worker 在 4 个不同目录**。
- `spread=false` 对照臂与 TwinTrack 逐位相同（94.0%）—— 说明**队列策略**就是两者落点差异的唯一来源，
  与文件数、排序键无关。

## 4. 「按目录分组」能省多少：结构上成立，定量上无据

### 4.1 分组能改什么（已证）

| | 同刻同目录比例 | 有效并行度 E |
|---|---:|---:|
| TwinTrack（不分组） | 94.0% | 1.068 |
| PicaKeep（分组） | 5.1% | 3.834 |

结构上，分组把「4 worker 挤一个目录」从 94% 压到 5%，E 提高 **3.6 倍**。这部分是模拟能证的。

### 4.2 但没有证据显示它换来了墙钟

同一台机、同一份源、同样 4 worker：

| | 墙钟 | 每文件 | 队列落点 |
|---|---:|---:|---|
| PicaKeep | 27.232 s | 4.72 ms | **分组（E=3.83）** |
| TwinTrack | 22.900 s | 3.97 ms | **不分组（E=1.07）** |

**分组的那一方慢了 4.3 s。** ⇒ 在当前实现里，「按目录分组」不是差距的原因，也不是免费的提速。

### 4.3 为什么不能把 13.5 ms 折成秒数（内部矛盾）

`40-测量` §0.2 在**这台机**上量到同目录 create **13.5 ms/文件**（1/2/4/8 线程总耗时恒定 13.1–13.8 s）。
但把这系数套到 5,775 文件：

```
5,775 × 13.5 ms = 77.96 s   ≫   TwinTrack 实测 22.9 s
```

三条互相矛盾，必有一条不成立于这两次迁移：

1. create 不是 13.5 ms（目标目录可能不在 MediaProvider 的扫描范围，或 create 与写入被重叠到不叠加）；
2. 22.9 s / 27.232 s 不是「5,775 个新建文件」的口径（例如含增量/覆盖，或目标已部分存在）；
3. 齐步台架（barrier + 全新建 + 目录持续变大）与真实迁移的 create 成本不同源。

**旁证（支持第 1 条）**：`40-测量` 的跨目录换算率是 4 线程 153 文件/s、8 线程 254 文件/s；
而 TwinTrack 用 **4 个** worker 跑出 **252 文件/s**，已经追平 8 线程跨目录。
若 create 真是 13.5 ms/文件，4 worker 同目录的上限是 **74 文件/s**，不可能到 252。
⇒ **这两次真机迁移没有付到 13.5 ms 的 create 单价**，create 排队不是 22.9/27.2 的主因。

**因此**：给不出「按目录分组能省 X 秒」。凡是用 13.5 ms 直接乘文件数得到的秒数，都与实测墙钟冲突。

### 4.4 可做的下一步（不改代码）

- `runFastCopy(..., spreadDirectories: false)` 已留好对照组参数（`migration_fast_copy.dart:732`），
  一次 `--dart-define` 外的显式传参 A/B 就能量出 PicaKeep 自己「分组 vs 不分组」的真实差值。
- 更值得先查的是**为什么慢的一方更快**：两者差 4.3 s（19%），落点已排除，剩下的候选（读路径 / 预分配 /
  `.nomedia` / 进度回调 / 后台 isolate）超出本报告范围。

## 未确认

1. **13.5 ms/create 与 22.9 s 墙钟的矛盾未解。** 本报告只证「两条读数不能同时按字面成立」，
   没有证据判定是哪一条口径偏离。要定论需记录被测那一次迁移的**目标绝对路径** + `openOut` 分项探针。
2. **TwinTrack 运行时落点无直接证据。** 设备上 `/sdcard/Android/data/app.twinfile.twintrack/files/` 为空，
   `adb logcat -d -t 4000` 里没有任何 `twintrack|picakeep|copy=` 行（日志已滚掉或无持久化）。
   本报告的 94% 是**代码复刻 + 模拟**，不是运行观测。**「无证据」的是运行观测，不是结构结论。**
3. **27.232 s 这一版 PicaKeep 是否含 `spreadDirectories`。** 该数字不在 `docs/迁移交接/` 任何文档里
   （只找到 27.7 s）；`migration_fast_copy_queue.dart` 首次提交是今天 **17:52**、`migration_fast_copy.dart`
   改于 **18:10**，而 `40-测量` 写于 **11:34**。若 27.232 s 早于 17:52 的构建，它跑的是旧的全
   局 `next++`，此时「PicaKeep 也挤同目录」才成立 —— 但这与「当前代码已分组」是两件事，需按 APK 构建时间核对。
4. **`docs/迁移交接` 有文档漂移**：`00-全景.md:194` 与 `70-勘误-架构文档与历史报告.md:78` 仍写
   「共享索引 `next++`（`migration_fast_copy.dart:772`）」，与现行 `_FastCopyQueue` 不符。
   本报告未改这两份文档（任务限定只产出新文档），建议下一轮勘误修掉，否则下一个人会照旧结论重复做已完成的改动。
5. **数据集位置与任务书不一致**：任务书写 `/sdcard/1/pica/test/测试集/测试集`（现仅 2 文件），
   实际 5,775 文件在 `/sdcard/1/pica/test/测试集/3`。本报告全部统计基于后者。
6. **未做**：未在设备上跑 create 台架（会产生写入，超出「只读」授权）、未构建、未安装、未改任何代码。
