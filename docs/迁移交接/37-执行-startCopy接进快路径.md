# 执行 · 把「复制到本应用」接进文件级快路径

- 执行时间：2026-11-02
- 项目：`D:\Flutter_Projucts\PicaComic\PicaKeep`（工作区有他人未提交改动，**一行都没回退**）
- 任务书：`docs/迁移交接/41-测量-验证nomedia修复效果.md`（G1 = 195.6 s / 28.9–30.2 文件/s）
- 改动范围：`lib/foundation/download_directory_migration.dart`、`lib/foundation/migration_fast_copy.dart`；
  新增 `test/download_copy_to_app_fast_path_test.dart`；新增本文件
- **未做**：未提交 git、未构建 APK、未跑真机、未动用户数据、未用 `mv`、未跑全量 459 个测试文件
- **未碰**：`.nomedia` 时机修复、重复 stat 消除、`docs/架构/*.md`（含他人未提交的架构注释）、
  `_copyThenCleanUp` 的复制语义

> **行号基线**：本文件按改动后的工作区给出（引擎 `download_directory_migration.dart`
> **6,746** 行；快路径 `migration_fast_copy.dart` **908** 行）。本仓没有
> `tool/check_doc_anchors.dart`，**按函数名定位优先，行号只作当前快照**。

---

## 结论（先看 4 条）

1. **G1 的根因就是"没接快路径"，本轮已接上**：`copyDirectoryContents` 在列出条目后先做一次
   分派，目标根全新时把**内容条目**交给 `runFastCopy`（4 worker / 128 KiB 切片 / 每 worker
   复用 buffer / 复用入口预扫清单）；`isFastCopyTargetFresh` 判 false 或源里任一测试注入 seam
   生效时返回 null，**逐条目循环原样执行**。
2. **真实计数（不是估算）**：`startCopy` 路径下 `runFastCopy` 调用次数 **0 → 1**；
   同时在飞文件数 **串行 1 → 快路径 4**。两条都是单测里实测打印的。
3. **行为等价**：同一份源（嵌套目录 / 空目录 / 0 字节文件 / 中文名 / 根级文件 / `download.db`），
   旧串行臂与新快路径臂的目标**文件集合、总字节、逐文件大小、逐字节内容全等**；
   冲突（目标非空）、单文件失败、取消、源变大四类场景逐条验证；既有迁移相关测试
   分三轮 **213 / 146 / 122 条次**全部保持绿（见 §4）。
4. **门禁**：`flutter analyze` **93 → 93（零新增）**；定向测试 **156 条全绿**；更宽的迁移集合
   **213 + 146 + 122 条**分三轮全绿。

---

## 1. 改了什么

### 1.1 总览

| 位置 | 改前 | 改后 |
|---|---|---|
| `copyDirectoryContents`（引擎 `:4994`） | 列条目后直接进 `for` 串行循环 | 列条目后先调 `_copyToAppByFastPath`；返回非 null 直接返回，null 则**原样**走旧循环 |
| 入口预扫（引擎 `:5043`） | 闸门 `scannedBytes: null` → 自己遍历 + 逐文件 stat 一遍 | 先做一次**只读** `scanDownloadMigrationSource`；闸门吃 `totalBytes`，快路径吃 `_fastCopyTree` |
| `_copyToAppByFastPath`（引擎 `:5262`，新增） | — | 内容/控制文件分流、`_canUseFastCopy` 判定、`runFastCopy`、半成品清理、控制文件条目级复制、进度与结果 |
| `_discardIncompleteCopyTarget`（引擎 `:5520`，新增） | — | 取消/失败后撤掉**未完成顶层条目**（源不动） |
| `runFastCopy`（快路径 `:408/:439/:448/:662/:781/:831`） | 无调用计数、无在飞计数 | 两个**测试探针**：`debugFastCopyInvocationCount`（始终 +1）与 `debugFileCopyEnter/Leave`（默认关闭）。复制语义、worker 数、切片、`knownTree` 处理**一行未改** |
| `_copyEntityRaw` / `_copyDirectory`（引擎 `:6071/:6083/:6188/:6201`） | 无在飞计数 | 叶子文件复制前后 `debugFileCopyEnter/Leave`，与快路径量同一个单位（文件） |
| `test/download_copy_to_app_fast_path_test.dart` | — | 9 条用例，覆盖下面所有红→绿与等价性证据 |

### 1.2 分派逻辑（为什么这样切）

```text
copyDirectoryContents
  ├─ 只读预扫 scanDownloadMigrationSource（T11 允许：只 list + statSync）
  ├─ checkCopyMigrationSpace(scannedBytes: 预扫字节)   ← 闸门仍在任何写目标之前
  ├─ target.create + _cleanupPartialArtifacts
  ├─ beforeCopy → 写 .nomedia（T12：先于任何内容文件）
  ├─ 列 entries（含 download.db，排除 .nomedia / 通往目标的分支）
  └─ _copyToAppByFastPath
       ├─ 分流：isFastCopyMetaName → meta（download.db*）；其余 → content
       ├─ content 为空 ⇒ null（回旧循环）
       ├─ !_canUseFastCopy(...) ⇒ null（回旧循环；内部含 isFastCopyTargetFresh）
       ├─ runFastCopy(knownTree: 预扫清单, progressIntervalMs: 0)
       ├─ 未完成顶层条目整条撤掉（源不动）
       ├─ meta 条目按旧语义复制（download.db 存在即跳过；其它按 _entityMatches）
       └─ 最后一帧补齐到 completed == total（取消除外）
```

**为什么 `download.db*` 不进快路径**：`runFastCopy` 的 plan 会把**根级** `.nomedia` /
`download.db*` 当元数据过滤（迁移路径由 seed 单独处理，是既定契约）。但本入口的契约是
**`download.db` 要一起复制**（`download_directory_migration_test.dart` 有专门用例）。
所以按 `isFastCopyMetaName` 分流：内容走快路径，`download.db*` 仍走条目级——不是复制一份
新逻辑，而是沿用旧循环那套"存在即跳过 / 匹配即跳过 / 不匹配记失败"的语义。

**Windows 大小写不敏感**：内容条目若与根级控制文件**仅大小写不同**
（`Download.db` vs `download.db`），快路径直接写正式名会覆盖目标里的控制文件。
所以 Windows 上检测到这类源时直接回退逐条目（Android 的 ext4/FUSE 区分大小写，
不触发这条）。

**为什么预扫放在 `copyDirectoryContents` 内部而不是 controller**：不扩公开 API、不改
`startCopy` 的调用形状；闸门与快路径消费的是**同一份** `DownloadMigrationScanPlan`
（与 `start` 的 "一次 stat 喂两处" 同款）。预扫**不转发进度帧**（传 null），因此
`copyDirectoryContents` 的进度阶段仍是纯 `copying`，既有断言"不预扫（无 scanning 帧）"保持绿。

**为什么取消/失败要撤掉未完成条目**：快路径直接写正式名，且开跑前就建好所有目录；不清理
就会在目标里留下"半份副本"。本入口对"目标已存在且内容不匹配"**只记失败、不覆盖、不隔离**
（078 §6.3），所以半成品会让下一次重跑永久卡住。条目级路径本来用 staging + rename 保证
"正式名要么完整、要么不存在"；这里用删除把同一语义补回来。已完成条目原样保留，源一个
字节都不动。

---

## 2. 红 → 绿（真实输出）

### 2.1 快路径真的被走到：0 次 → 1 次

用例：`快路径被调用次数：startCopy 改前 0 次 → 改后 1 次`

- **改前臂**：同一条 `startCopy` 入口 + `debugFastCopyEnabled = false`。
  旧 `copyDirectoryContents` 本来就从不调用 `runFastCopy`，这条臂逐字复刻 HEAD 的复制实现，
  差别只在分派开关（与 `migration_prescan_shared_pass_test.dart` 的"改前等价重建"同款）。
- **改后臂**：分派打开，同一条 `startCopy` 入口。

```text
[FAST-CALL] startCopy 改前=0 改后=1 log=快速复制完成（复制到本应用）：files=2/2 bytes=3/3 cancelled=false failures=0 plan=reused
```

断言：`beforeCalls == 0`、`afterCalls == 1`、改后恰好留下 **1 条**「快速复制完成（复制到本应用）」
日志、改前一条都没有。日志行本身也证明 `plan=reused`（复用了入口预扫，复制期零 stat）。

### 2.2 并发度：1 → 4

用例：`并发度：条目级串行恒为 1，快路径 > 1`（6 × 2 MiB，避免小文件毫秒级跑完导致窗口不重叠）

```text
[CONCURRENCY] 串行 maxInFlightFiles=1 快路径 maxInFlightFiles=4
```

- 两个臂用**同一个探针**（`debugFileCopyEnter/Leave` 包住真正的单文件复制），量的是
  "同时在飞的文件数"，不是条目数。
- 串行臂 `1`：`copyDirectoryContents` 的 `for` 循环一次只 `await` 一个 `_copyEntity`。
- 快路径臂 `4`：`runFastCopy` 的 4 个 worker 共享索引，各自持 buffer 并发写。

### 2.3 行为等价（最重要）

用例：`行为等价：旧串行 vs 新快路径，目标文件集合/总字节/逐文件大小/逐字节全等`

源包含：`comicA/001.jpg`（1000 B）、`comicA/002.jpg`（**0 B**）、`comicB/nested/deep.bin`
（4096 B 伪随机）、`单行本/封面.png`、根级 `cover.jpg`、`download.db`、空目录 `empty-dir/`。

断言全部通过：

- 目标文件集合（相对路径排序后）与源**全等**；
- `Map<相对路径, 字节内容>` 两臂**逐项相等**（同时钉住逐文件大小与逐字节内容）；
- `movedEntries` / `skippedEntries` 两臂相等；
- 空目录保留；
- 源目录快照前后全等（本入口**绝不删源**）。

同一用例还断言：旧臂 `runFastCopy` 0 次、新臂 1 次。

### 2.4 冲突（目标非空）→ 仍然走逐条目，语义不变

用例：`目标非空（冲突）：快路径 0 次，逐条目语义原样（记失败/不覆盖/不隔离）`

- 目标已有 `comic/001.jpg`（内容不同）⇒ `isFastCopyTargetFresh` 为 false；
- `debugFastCopyInvocationCount == 0`（快路径一次都没调）；
- `failedNames` 含 `comic`、`movedEntries == 0`、`skippedEntries == 0`；
- 目标文件**原样保留**（`TARGET-OLD`），没有 `.conflict_*`（不隔离）；
- 源完整。

既有 `download_directory_migration_test.dart` 的冲突三选项、`download_migration_copy_space_and_retention_test.dart`
的 MF-1/MF-4 也全部继续绿（见 §4）。

### 2.5 单文件失败 → 隔离并计入 failures

用例：`单文件失败：只撤掉该条目，其它条目完整，源不动`

- `debugFastCopyFileFails` 让 `B/002.jpg` 必失败；快路径调用 1 次；
- `failures` 恰好 1 条、`failedNames` 含 `B`；
- `A/001.jpg` 完整保留；`B/` 整条撤掉（目标里没有半份副本）；
- 源 3 个文件一个不少、`B/002.jpg` 内容未变；
- `movedEntries == 1`。

### 2.6 取消 → 已复制的保留、未复制的跳过、不出现半搬状态

用例：`取消：不留半搬状态，重跑能补齐且无冲突失败`

- 8 个文件（4 个顶层条目 × 2 文件），`shouldStop` 在第三个检查点返回 true；
- `stopped == true`，源 8 个文件完整；
- 目标里**每个已存在的顶层条目都是完整的 2 个文件**（没有 1/2 的半份副本）；
- 重跑：`failures` 为空、`stopped == false`、`runFastCopy` 0 次（目标已非新鲜 ⇒ 逐条目）；
- 重跑后目标文件集合 == 源；没有 `.conflict_*`。

### 2.7 源比 knownSize 大 → 安全阀抓住

用例：`源比 knownSize 大：安全阀抓住并判失败，源一个字节都不丢`

- 预扫拿到 `big.bin = 200 KiB`；空间探针（预扫之后、复制之前）把它撑到 300 KiB；
- 快路径调用 1 次；`failures` 恰好 1 条且含「变大」；`failedNames` 含 `comic`；
- 源 `big.bin` 仍是 **300 KiB**（一字节不丢）；
- 目标 `comic/` 不存在（失败条目是半份副本，整条撤掉）。

### 2.8 目标在源内部 → 不自嵌套

用例：`目标在源内部：快路径不自嵌套，目标分支不参与复制`

真机配置：源 `/pica`、目标 `/pica/picakeep/download`。预扫（目标尚未创建）与条目列举
（目标已创建）都与旧路径用同一条过滤规则跳过"通往目标的那条分支"；快路径的
`_planFromKnownTree` 也会再过滤一次。断言：快路径调用 1 次、目标里只有 `comic/001.jpg`、
没有 `picakeep/` 自嵌套。

### 2.9 进度口径：total 是文件数，最后一帧 100%

用例：`进度：total/completed 仍是文件数，失败时最后一帧仍 100%`
（源 = 3 个内容文件 + `download.db`，其中 `B/002.jpg` 必失败）

```text
[PROGRESS] frames=4 last=4/4
```

- `last.total == 4`（文件数，含 `download.db`；不是条目数）；
- 即使 `B/002.jpg` 失败，最后一帧仍 `completed == total`（与旧循环"失败条目也算处理过"一致）；
- `completed` 序列**跨"快路径内容段 → 控制文件段"单调不减**：控制文件那一帧从
  `fastResult.files` 接上账本，不是从 1 重新开始（这是本轮自查发现并修掉的一个真 bug：
  不接账本时 `completed` 会从 2 掉回 1，分数被 controller 的单调钳制托住、但 UI 的
  "已复制 N 个文件"会跳回去）。
- 既有 `078 复查 S1：copyDirectoryContents 进度回调不重复`（3 个单文件条目 ⇒ 恰好
  `[1,2,3]` 三帧）**未改一行仍然绿**——见 §3 的取舍说明。

---

## 3. 关键取舍（写下来免得下一个人重踩）

### 3.1 `progressIntervalMs: 0`（每文件一帧），不是默认 50 ms

`runFastCopy` 默认按 50 ms 合并进度。但 `startCopy` 的**取消**在既有测试里是靠进度监听
触发的（监听者看到 `completed > 0` 才 `requestStop`）；50 ms 合成会把小数据集的中间帧压掉，
取消用例会假失败。为了让"取消"这条行为等价，本入口显式传 `progressIntervalMs: 0`：
每个文件完成一帧（与 P13 之前的快路径同款）。

代价：按 `docs/...` 里 P11 的实测口径，5,775 次上报的算术本身约 1 秒（约为 40 s 复制段的
2–3%）。**后续**：把"停止"从"进度帧"解耦（用户点按钮直接置位）后，可改回 50 ms 拿回这 1 秒；
本轮不改，避免动到既有取消用例。

### 3.2 未完成条目"整条撤掉"，而不是保留半份文件

`runFastCopy` 直接写正式名，没有 staging。取消/失败时若保留半份文件，本入口对"目标已存在
且内容不匹配"只记失败、不覆盖、不隔离 ⇒ 该条目**永久卡住**。所以：

- **已完成**的顶层条目：保留（"已复制的保留"）；
- **未完成**的顶层条目：整条删除（源不动；旧路径的 staging 语义就是"正式名要么完整、要么不存在"）。

粒度是**条目**，不是文件：取消时一个 99% 的大文件也会被丢弃重来。这是为了不改变冲突语义
（不允许覆盖/合并）而做的保守选择。

### 3.3 只在 `runFastCopy` 里加了两个计数探针

硬约束是"不改 `_copyThenCleanUp` 那条已有快路径"。本轮对它**复制语义零改动**：

- `debugFastCopyInvocationCount++`：一次整数自增，用来证明分派发生；
- `debugFileCopyEnter/Leave`：默认 `debugTrackFileCopyInFlight == false`，生产每个文件只多
  一次布尔判断；
- worker 数、128 KiB 切片、buffer 复用、`knownTree` 复用、失败/取消语义**一行未改**。
  `migration_fast_copy_test.dart`、`migration_fast_copy_plan_reuse_test.dart` 全绿。

---

## 4. 门禁结果

```powershell
flutter analyze
# 93 issues found.（改动前 93，同一份 issue 集合，零新增）
```

```powershell
flutter test test/app_settings_migration_panel_test.dart `
  test/download_migration_copy_space_and_retention_test.dart `
  test/download_directory_migration_test.dart `
  test/migration_fast_copy_test.dart `
  test/copy_kernel_test.dart `
  test/download_copy_to_app_fast_path_test.dart --concurrency=1
# 00:12 +156: All tests passed!
```

更宽的迁移相关集合（分三轮，均为 `--concurrency=1`，全绿）：

| 轮 | 文件数 | 用例数 | 覆盖 |
|---|---:|---:|---|
| A | 16 | **213** | controller（含单调/合并/库闸）、nomedia 时机、bytes、静默进度、诊断、引擎、并发覆盖、copy 安全、fraction、checkpoint、任务壳、plan reuse、预扫共用 |
| B | 11 | **146** | 整目录 rename、rename 库优先级、库闸、任务壳合并/面板、进度对话框/布局、通知、本地库扫描残留、file_copy_progress、Windows rename |
| C | 4 | **122** | 新增 9 条 + 目录迁移 + nomedia 时机 + copy 空间闸（复跑确认） |

没有跑全量 459 个文件（按任务书）。

---

## 5. 残余风险

1. **进程被杀（不是 `stop`）会留下一个"半写的正式名文件"**。旧串行路径用 staging +
   `_cleanupPartialArtifacts`，进程死亡后重跑能自动清掉 staging；快路径直接写正式名，
   进程在单文件写入途中被杀时，下次重跑该条目会被判"目标已存在且内容不匹配"并**永久记失败**
   （本入口不隔离、不覆盖）。优雅取消/单文件失败已由 `_discardIncompleteCopyTarget` 覆盖；
   **force-stop / 崩溃 / 断电**这条窗口没有覆盖。缓解：用户删掉目标里那个条目重试；或后续给
   这条入口加一个"快路径进行中"marker，重跑时把不匹配条目隔离（而不是删除/覆盖）。
2. **取消粒度是条目**：半份的大文件会被丢弃重来（源不受影响）。见 §3.2。
3. **预扫 8 s 预算**：超大源树（3 万文件+）上预扫可能被截断 ⇒ 闸门自己重扫、快路径自己再扫
   （3 趟），与迁移路径同一条退化路径；仍因 4 worker 复制而快于旧串行，但本轮**没有真机数据**。
4. **入口预扫不转发进度帧**：预扫期间 UI 没有"正在统计大小…"（旧实现的闸门扫描同样没有帧），
   不算回归；但在 FUSE 上这段可能占几秒。
5. **`progressIntervalMs: 0` 的 ~1 s 上报成本**（见 §3.1）。
6. **`download.db*` 仍串行复制**（1 个文件，KB 级，可忽略）；它们在内容之后复制，顺序与旧
   `source.list()` 的任意顺序不同——没有任何消费者依赖该顺序。
7. **`docs/架构/transfer.md` 仍描述旧的 `copyDirectoryContents` 流程**（`:46-49`）。该文件带着
   另一条线的未提交改动，本任务按硬约束**没碰**；接手者需要补：预扫、分派、快路径、半成品清理。
8. **`currentEntry` 的粒度变细**：旧逐条目路径报顶层条目名（`comic`），快路径报文件
   相对路径（`comic/001.jpg`）。`total` / `completed` 的单位仍是文件数，只是 UI 文案更细；
   既有测试不断言该字段。
9. 未做真机验证：FUSE 上 `create` 单价高，且**同 4 worker 的有效并发仍有差距**
   （`docs/迁移交接/40-测量-真机基线-修复前.md` §0.4：同一份源 TwinTrack 252 文件/s、PicaKeep 迁移段 144 文件/s）。
   本轮只把 G1 接到与 G2 相同的 4 worker 快路径，**没有**再提高 worker 数/跨目录并行；
   实际收益可能低于 143.7 文件/s 的折算值，绝对秒数不可跨时刻比较。

---

## 6. 预期收益

按任务书给的 G2 参考吞吐折算（**复制段**，不是整轮）：

```text
5,775 文件 ÷ 143.7 文件/s = 40.2 s
G1 改前 195.6 s ÷ 40.2 s ≈ 4.9×
```

整轮还要加一次源树预扫 + 闸门（旧轮次里这段也没拆开；同机 5,775 文件的"遍历 + 同步 stat"
量级按 2–10 s 估）：

- **乐观**：约 **43–50 s**（3.9–4.5×）；
- **保守**：即使预扫/闸门/UI 吃掉 15–25 s，落在 **55–65 s**，仍进入任务书的 60–80 s 目标区间，
  是 **3.0–3.6×**。

本轮没有真机数据，以上是**按既有实测吞吐的折算**，不是新测墙钟。

---

## 7. 交给下一个 agent

1. 真机跑一次 G1（同数据集 5,775 文件），确认墙钟与 4 worker 在 FUSE 上的实际收益；需要
   `flutter build apk --release --dart-define=PICA_FAST_PROBE=1` 看 `fastProbe(...)` 行。
2. 若要把 `progressIntervalMs` 改回 50 ms：先把 `requestStop` 与进度帧解耦，再改
   `test/download_migration_nomedia_timing_test.dart` 的停止触发方式。
3. 给快路径加一个"进行中"marker，解决 §5.1 的进程被杀窗口。
4. 同步 `docs/架构/transfer.md` 的 `copyDirectoryContents` 流程与行号锚点。
