# 执行 · 消除重复 stat 与 EOF 探测读

- 执行时间：2026-11-02
- 项目：`D:\Flutter_Projucts\PicaComic\PicaKeep`（非 TwinTrack）
- 任务书：`docs/迁移交接/13-分析-计数口径与额外读取.md`（§D.1 可省清单 #1 与 #3）
- 改动范围：`lib/foundation/download_directory_migration.dart`、`lib/foundation/download_migration_controller.dart`、
  `lib/foundation/copy_kernel.dart`、`lib/foundation/migration_fast_copy.dart`；新增
  `test/migration_prescan_shared_pass_test.dart`；扩展 `test/copy_kernel_test.dart`
- **未做**：未提交 git、未跑真机、未构建 APK、未动用户数据、未用 `mv`。
- **未碰**（工作区里另一条线的未提交改动）：`download_media_visibility.dart`、`pixiv_library_locations.dart`、
  `test/pixiv_root_recovery_test.dart`、`docs/架构/*.md`、`test/download_migration_nomedia_timing_test.dart`。

> **行号基线**：本文件按改动后的工作区给出（引擎 6,244 → **6,393** 行；controller 1,236 → **1,289**；
> 内核 412 → **484**；快路径 824 → **852**）。本仓没有 `tool/check_doc_anchors.dart`，
> 所以**按函数名定位，不要按行号硬找**。

## 结论（先看 4 条）

1. **同一棵源树现在只被 stat 一遍**：预扫从「引擎入口」前移到「controller 的空间闸门之前」，闸门吃
   `totalBytes`、复制引擎吃同一份 `scansByPath` / `fastCopyTree`。6 个文件的整链路实测 **12 → 6 次
   `statSync`**（2N → N），`plan=reused` 仍为真（复制期零 stat）。
2. **EOF 探测读没了**：快路径从 `readToEof: true` 改成「读到 `knownSize` 就停」，安全阀换成读完对
   **源句柄** fstat 一次。5 个文件（0 / 10 B / 512 KiB / 512 KiB+1 / 1 MiB）**11 → 6 次 `read`**，
   逐文件正好 `ceil(size/512KiB)`；每文件代价从「+1 次 read」降到「+1 次 fstat」。
3. **安全阀没有关掉，而是换成了更强的判据**：源在预扫之后变大 ⇒ 源句柄 fstat 比写入量大 ⇒
   该文件判失败、**源保留**、计入 `failures`（改动前是"照实复制多出来的字节并成功"）。
   链路上真跑过：预扫后把源从 200 KiB 撑到 300 KiB，迁移报「源文件在统计大小之后变大了」，源 300 KiB 原样保留。
4. **门禁**：`flutter analyze` **93 → 93（同一份 issue 集合，零新增）**；定向测试 **172 条全绿**
   （162 条既有 + 8 条新增 + 2 条内核新增）。

---

## 1. 改动 1 · 同一棵源树只 stat 一遍

### 1.1 问题复述（改前）

同一次 copy 迁移里，源树被 stat 了两趟，**只有一趟在日志里**：

| # | 谁 | 入口 | 是否在 `scan=` 里 |
|---|---|---|---|
| 1 | controller 的空间闸门 | `checkCopyMigrationSpace(scannedBytes: null)` → `_measureSourceBytesForCopy`（`Directory.list(recursive)` + 每文件 `_statFileSize`） | **否**（无任何计时探针） |
| 2 | 引擎入口预扫 | `_scanAndOrderBySizeDescending` → `scanEntryForCopy`（每文件 `statSync`） | 是（`scan=887ms`） |

引擎自己那道闸（`:3788`）已经用 `scannedBytes: scanPlan.totalBytesKnown ? totalBytes : null` 复用了第 2 趟，
所以重复的是 **1 与 2 之间**。

### 1.2 改法：预扫前移，一次只读扫描喂两处

**新增公开 API**（`download_directory_migration.dart:3948`）：

```dart
Future<DownloadMigrationScanPlan?> scanDownloadMigrationSource({
  required String from,
  required String to,
  void Function(DownloadMigrationProgress progress)? onProgress,
})
```

- 只做 `list` + `statSync`，**零副作用**（T11 允许它排在闸门之前）；
- 返回 `null` = 连条目清单都没列出来（源不可读）⇒ 调用方退回引擎自己的列举，错误文案不变；
- 清单列出来了但有条目读失败 / 撞 8 s 预算 ⇒ 仍返回计划，只是 `totalBytesKnown == false`。

**产物类型**：`_MigrationScanPlan` → 公开的 `DownloadMigrationScanPlan`（`:3886`），
带私有构造与私有 `_scansByPath` / `_fastCopyTree`（避免把私有类型 `_EntryScan` 暴露到公开面），
外部只读 `orderedEntries` / `totalBytes` / `totalBytesKnown`。

**条目列举抽成一处**（`_listMigrationEntries`，`:4012`）：`download.db*` / `.nomedia` / 「通往目标的分支」
三条过滤从 `migrateDownloadEntries` 原样搬出来，供预扫与引擎共用 —— 两处各写一份的话，
预扫字节与真正复制的字节口径会分叉，空间闸门就会按错的基数判。

**扫描进度帧抽成一处**（`_emitScanProgress`，`:3989`）：预扫现在有两个入口（controller 的公开预扫、
引擎自己的回退预扫），「正在统计大小… N/M」逐字一致。

### 1.3 controller 侧（`download_migration_controller.dart`）

| 位置 | 改前 | 改后 |
|---|---|---|
| `:742` | — | 新增 `DownloadMigrationScanPlan? prescan;`（声明在两个 `try` 之外，runner 那里也要用） |
| `:806-815` | — | `prescan = await scanDownloadMigrationSource(from, to, onProgress: …)`，**只在 copy 模式且未注入 runner 时**执行 |
| `:819-828` | `checkCopyMigrationSpace(scannedBytes: null)`（闸门自己重扫） | `scannedBytes: prescan != null && prescan.totalBytesKnown ? prescan.totalBytes : null` |
| `:1090-1122` | `final runner = debugDownloadMigrationRunner ?? migrateDownloadEntries;` + 直接调用 | 新增局部 `runMigration()`：真实引擎分支把 `prescan` 交下去，注入 runner 分支保留 7 参签名 |
| `:1181` | `await runner(...)` | `await runMigration()` |

**为什么 gate 仍然早于 seed / ensureRoot / applyRoot（T11）**：预扫只 `list` + `statSync`，
不建目录、不写文件、不删残留；闸门块的位置一像素都没动（仍是 `loadPreferences()` 之后的第一个动作），
只是它前面多了一次**只读**扫描。拒绝时的零副作用由既有用例
`download_migration_copy_space_and_retention_test.dart` 的 MF-1 那条继续钉着（本次跑绿），
新增用例 `预检零副作用：预扫只 list + stat…` 另外钉住"预扫自己不建目录"。

**为什么不在 move 模式预扫**：move 模式不吃空间，且整目录 rename 必须排在任何扫描之前
（引擎里"整目录快路径必须插在预扫之前"那段注释：先扫再 rename 会白付 6.4 s + 18.6 s）。
预扫只在 `!_lowStorageMode` 时发生；move 模式一次都不跑闸门（既有用例继续绿）。

**为什么注入 runner 时不预扫**：`DownloadMigrationRunner` 的 7 参签名是 16 处测试闭包共同的编译契约，
不为一个内部计划扩签名；而且注入 runner 的用例用 `/old` `/new` 这种不在磁盘上的路径。

### 1.4 引擎侧（`download_directory_migration.dart`）

| 位置 | 改前 | 改后 |
|---|---|---|
| `:3501` | `migrateDownloadEntries({…})`（7 参） | 多一个 `DownloadMigrationScanPlan? prescan`（`:3514`） |
| `:3519` | — | `final usablePrescan = deleteSourceAsWeGo ? null : prescan;`（move 模式忽略，防御直接调用方） |
| `:3627-3650` | 无预扫时现场列举 + 过滤 | 有预扫时直接取 `usablePrescan.orderedEntries`，**不再 readdir**；无预扫时走抽出来的 `_listMigrationEntries` |
| `:3729-3745` | `final scanPlan = await _timedBy(… _scanAndOrderBySizeDescending(ordered, retryEntries, …))` | 有预扫时 `scanPlan = usablePrescan`（**不再扫第二遍**），否则原样 |
| `:3751-3753` | `final orderedLpt = scanPlan.orderedEntries;` | 有预扫时叠一层 `_stablePriorityOrder(scanPlan.orderedEntries, retryEntries)` |

**排序为什么等价**：预扫清单只按 `(bytes desc, index asc)` 排（它拿不到 pending）；
引擎消费时再按 `retryEntries` 做一次稳定分区。原比较器是 `(isRetry desc, bytes desc, index asc)` 一次排完 ——
两级都是稳定排序，合成的结果逐项相同。这条不是推理就算数，新增用例
`排序等价：预扫清单 + retryEntries 与引擎自己预扫排出同一个顺序` 把两条路径的**实际复制顺序**录下来逐项比对
（`A` 失败过 ⇒ 两臂都是 `A, C, B`）。

---

## 2. 改动 2 · 读到 `knownSize` 就停，安全阀换成源句柄 fstat

### 2.1 改前

`migration_fast_copy.dart:716`：`readToEof: true` ⇒ 内核 `remaining = null`，一直读到 `read == 0`。
每文件**固定多一次 read**（含 0 字节文件与正好整块的文件）。

### 2.2 改后

**调用点**（`migration_fast_copy.dart:741-742`）：

```dart
readToEof: false,
detectSourceGrowth: true,
```

**内核**（`copy_kernel.dart`）新增 `bool detectSourceGrowth = false`（`:257`）。读完上界后（`:392-408`）：

```dart
if (detectSourceGrowth && !readToEof) {
  try { sourceLength = await input.length(); }   // 源句柄 fstat
  catch (error) { sourceLengthError = error; }   // 量不出就判失败，不猜
}
```

**判据**（`copy_kernel.dart:183-200`）：

```dart
bool get sourceGrewBeyondKnown => sourceLength != null && sourceLength! > writtenBytes;
bool get isSuccess => writtenEnough && lengthMatches && !sourceGrewBeyondKnown && sourceLengthError == null;
```

`failureReason` 为源变大单独给一条文案（扫描时 X 字节 / 实际 Y 字节 / 已按扫描时的大小停读、源保留），
失败走既有链路：`runFastCopy` 把它包成 `FileSystemException` → `failures` / `failedEntries` →
`_copyThenCleanUp` 早退、`readyToClean` 不含该条目 ⇒ **源一个字节都不删**。

**为什么不是"关掉安全阀"**：`readToEof` 防的是"源在扫描后变大，多出来的字节被静默截断"。
bounded + 源句柄 fstat 用**权威长度**判同一件事，而且比短读/缓冲区大小更可靠；
唯一的语义变化是"变大时照实复制"变成"变大时判失败并保留源" —— 方向更保守，符合本文件既有口径
（宁可多跑一轮，也不让一份与扫描快照不符的副本进入删源流程）。

**`readToEof` 还有谁在用**：`file_copy_progress.dart:764`（`copyFileWithProgress(knownTotal:)` 的
"knownTotal 只影响进度分母，绝不截断输出"契约，`copy_kernel_test.dart` 有专门用例钉着）——
那条契约与本次目标相反，**不动**。入口级路径另有 `_verifyCopied` 在删源前重走源树，安全阀本来就在。

**新增可观测项**（不改生产日志）：`CopyKernelMetrics.sourceFstatUs/sourceFstatCalls`（`:84`）、
`FastCopyProbe.sourceFstatUs/sourceFstatCalls`（**不进 `suffix`**，`fstat=` 仍是"写句柄 fstat"，
历史日志保持可比）。

---

## 3. 计数证据（实测，不是估算）

### 3.1 stat 次数

台架：`test/migration_prescan_shared_pass_test.dart` 第 1 条用例。`IOOverrides` 拦
`FileStat.statSync`，只数**源根之下**的路径；`controller.start` 全链路（含空间闸门、seed、
`.nomedia`、快路径）。

| 臂 | 构造方式 | 文件数 | 源根下 `statSync` |
|---|---|---|---|
| 改前（等价重建） | 先 `checkCopyMigrationSpace(scannedBytes: null)`（= 旧闸门自己量一遍）再 `controller.start` | 6 | **12** |
| 改后 | 只 `controller.start`（预扫在闸门之前） | 6 | **6** |

```text
[STAT] files=6 旧顺序=12 新顺序=6
```

- 两臂都 `fastCopyUsed=true`、`fastCopyPlanReused=true` ⇒ 复制阶段本身**零 stat**，12/6 全是扫描段的账。
- 改动前后**同一份台架的真实输出**：临时台架（跑完即删）在改动前打印
  `[BASE-STAT] files=6 statSync.underSource=12 statSync.total=12 … fastCopyUsed=true planReused=true`，
  改动后同一条打印 `statSync.underSource=6 statSync.total=6`。
  永久用例保留了"旧顺序"那一臂，所以这个 12 随时可复现。
- 结构性证据：`downloadRenameDiagnostics.fastCopyPlanReused == true` 表示引擎把清单交给了快路径；
  预扫只发生一次由 `usablePrescan != null` 分支保证（引擎在 `prescan` 非 null 时既不列举也不扫描）。

### 3.2 read 次数

`IOOverrides` **拦不到** `RandomAccessFile.readInto`（`IOOverrides` 只有 `statSync` / `fseGetType`
这类文件系统钩子，没有读写钩子），所以改用内核自己的计数 + 一个只加计数的读探针
`debugFastCopyReadProbe`（`migration_fast_copy.dart:408`，默认 null ⇒ 内核直接 `readInto`，生产零变化）。

链级（`controller.start`，5 个文件，单 worker，512 KiB 读块）：

```text
[READ] files=5 旧 readToEof=11 新 bounded=6 理论 ceil 合计=6
```

逐文件（同一条内核、同一份源，只差读取上界模式）：

```text
[READ-PER-FILE] {0B: eof=1 bounded=0, 10B: eof=2 bounded=1, 524288B: eof=2 bounded=1,
                 524289B: eof=3 bounded=2, 1048576B: eof=3 bounded=2}
```

| 文件大小 | `ceil(size/512KiB)` | 改前（`readToEof`） | 改后（bounded + fstat） | 源句柄 fstat |
|---|---|---|---|---|
| 0 B | 0 | **1** | **0** | 1 |
| 10 B | 1 | **2** | **1** | 1 |
| 512 KiB | 1 | **2** | **1** | 1 |
| 512 KiB + 1 | 2 | **3** | **2** | 1 |
| 1 MiB | 2 | **3** | **2** | 1 |
| 合计 | 6 | **11** | **6** | 5 |

- 读次数正好 `ceil(size/512KiB)`，**0 字节文件一次都不读**；
- 每文件多出 1 次**源句柄 fstat**（`sourceFstatCalls == 1`，用例已断言），写句柄那次 fstat 不变；
- 内核级用例（`copy_kernel_test.dart`）另外钉住"512 KiB 正好一块 ⇒ 只读 1 次"。

### 3.3 计数口径的两个坑（写下来免得下一个人重踩）

1. **`IOOverrides` 在 Dart 3.11 / Windows 上会让异步 `FileSystemEntity.type` 恒返回 `notFound`**
   （同步 `typeSync` 正常）。迁移链的 `_nearestExistingPath` 用它探路径 ⇒ 不补一刀，空间闸门会以
   "无法确认目标位置的可用空间（unknown）"拒绝，全链路根本跑不到复制。台架里用
   `fseGetType → typeSync` 还原真实语义（不经过 `statSync`，不影响计数）。
2. **`debugMigrationConcurrencyOverride > 0` 会关掉快路径**（`_canUseFastCopy` 的既有条件），
   第一版台架因此测到 3N（条目级 `_verifyCopied` 又一趟）。要测快路径就别设它。

---

## 4. 行为等价证据

### 4.1 目标 == 源（文件集合 / 总字节 / 逐文件大小 / 逐字节内容）

`行为等价：目标文件集合/总字节/逐文件大小/内容与源完全一致`：6 个文件 + 1 个空目录 + 源库，
跑 `controller.start` 后逐项比对目标与**改动前取下的源快照**：文件名集合、逐文件大小、总字节、
每个文件的字节内容全部相等；源侧内容清空、`download.db` 按 T9 留在旧根。

`stat 次数` 那条用例还做了**两臂对照**（旧顺序 vs 新顺序）：两臂的目标内容文件集合与逐文件大小也完全一致
（`sizesUnder(toNew) == sizesUnder(toOld) == 源快照`）。

### 4.2 源比 `knownSize` 大（安全阀，链级 + 内核级）

- **链级**（`源比 knownSize 大：能被发现、按失败隔离，源一个字节都不丢`）：利用"空间探针在预扫之后、
  复制之前被调用"这个时序，在探针里把 `comic/big.bin` 从 200 KiB 撑到 300 KiB。
  结果：`failures` 恰好 1 条、含「变大了」，`failedNames` 含 `comic`，源 `big.bin` 仍是 300 KiB
  （同条目里的 `other.bin` 也还在）—— 说明失败是**隔离**的、没有误删源。
- **内核级**（`copy_kernel_test.dart` 新增两条）：`knownSize=200 KiB` / 实际 300 KiB ⇒
  `writtenBytes=200 KiB`、`sourceLength=300 KiB`、`sourceGrewBeyondKnown=true`、`writtenEnough=true`、
  `lengthMatches=true`，但 `isSuccess=false`，`failureReason` 同时带两个数字。

### 4.3 空间不足 ⇒ 拒绝且零副作用

- 既有 MF-1 用例（`download_migration_copy_space_and_retention_test.dart`，走真实 `controller.start`）：
  源 10 MiB + 源库 + 可用 5 MiB ⇒ 抛 `DownloadMigrationException`，目标**目录本身都不存在**，
  源逐字节原样。本次改动后仍绿（预扫只是提前读了一次，没有写任何东西）。
- 新增 `预检零副作用：预扫只 list + stat…`：直接调 `scanDownloadMigrationSource`，断言
  `Directory(to).existsSync() == false` 且源快照不变。

### 4.4 预扫超 8 s 预算的退化路径

`预扫超预算 ⇒ 闸门自己重扫并拒绝，目标零新建内容（不估少）`：预算置 0 ⇒ 预扫返回
`totalBytesKnown == false`、`totalBytes == 0`；`controller.start` 时闸门拿到 `scannedBytes: null`，
**自己重扫**（`rescannedSource == true`），`requiredBytes == 11,010,048`（10 MiB × 1.05），
拒绝且目标零新建。

全树 stat 趟数：改前 3 趟（闸门量 + 引擎预扫 + 引擎闸重扫），改后仍 **3 趟**（预扫 + 闸门重扫 +
引擎复用不完整计划、但引擎闸自己再重扫）—— 退化路径**没有变差**，常态才从 2 趟降到 1 趟。

### 4.5 move 模式

`move 模式：仍然不跑 copy 空间闸，也不受预扫影响`：低存储模式 + 可用空间 0 ⇒ 迁移成功、
源被搬走，`debugLastCopySpaceCheck == null`（copy 闸一次都没跑）。controller 侧 `!_lowStorageMode`
才预扫；引擎侧 `usablePrescan = deleteSourceAsWeGo ? null : prescan` 再兜一层。

---

## 5. 门禁结果

```powershell
flutter analyze
# 93 issues found.（改动前 93，逐行 diff = IDENTICAL ISSUE SET，零新增）

flutter test test/download_directory_migration_test.dart `
  test/download_migration_copy_space_and_retention_test.dart `
  test/migration_fast_copy_test.dart test/migration_fast_copy_plan_reuse_test.dart `
  test/copy_kernel_test.dart test/download_migration_bytes_test.dart `
  test/migration_prescan_shared_pass_test.dart --concurrency=1
# 00:16 +172: All tests passed!
```

- 172 = 162 条既有 + 8 条新增（`migration_prescan_shared_pass_test.dart`）+ 2 条内核新增（`copy_kernel_test.dart`）。
- 另跑了一轮**更宽**的迁移相关集合（17 个文件，242 条：整目录 rename、controller、copy 安全、engine、
  `.nomedia` 时机、静默进度、db 优先级、file_copy_progress、checkpoints、并发覆盖、task 壳…）：
  `00:29 +242: All tests passed!`
- 没跑全量 459 个文件（按任务书）。

---

## 6. 残余风险

1. **预扫清单比"引擎自己列举"更早**（中间隔 seed / `ensureRoot` / `applyRoot`，几十到几百毫秒）。
   这段窗口里源树若被外部改动：**变大的文件能被 `detectSourceGrowth` 抓住并保留源**；
   **新增的文件不在清单里，不会被复制**，而条目级清理会删掉整个源条目 ⇒ 这个新文件有丢失风险。
   改动前窗口更小，但同一类风险本来就存在（快路径本来就不跑 `_verifyCopied`，也不做整树复核）。
   缓解：迁移期间下载应当是停的（现状）；要根除得在删源前给快路径补一次存在性复核，属另一个改动。
2. **源句柄 fstat 失败 ⇒ 该文件判失败**（fail-closed）。概率极低（同一个 fd 刚读完），
   但语义确实从"能读完就算成功"收紧成"拿不到证据就不许成功"。
3. **`fstat` 次数从 1/文件 涨到 2/文件**（源句柄 + 写句柄）。这是拿回那 3.4% 读的代价，
   净收益仍是正的（见 §7），但真机台架里 `fstat=` 字段不会变（源那次单列、不进 `suffix`），
   想核这条得读 `FastCopyProbe.sourceFstatCalls` 或 `CopyKernelMetrics.sourceFstatCalls`。
4. **`copyDirectoryContents`（设置页「复制到本应用」）仍自己量一遍源树**：它没有预扫环节，
   不在本次范围。要一起省，需要把 `scanDownloadMigrationSource` 也接到那条入口上。
5. **架构文档锚点会漂移**：`docs/架构/transfer.md` 里 `download_directory_migration.dart` /
   `copy_kernel.dart` / `download_migration_controller.dart` 的行号锚点全部后移（见 §8）。
   该文件当前带着另一条线的未提交改动，**本任务按约束没碰它**。
6. `flutter analyze` 仍是 93（既有 issue 一条没减）——本次没有顺手清理既有 lint。

---

## 7. 预估收益

单价取自 `docs/迁移交接/13-分析-计数口径与额外读取.md`（主力机 22127RK46C / Android 14 / FUSE；
read `1.87 / 1.14 ms`、fstat `0.59 / 0.18 ms`、`p_io = 3.99`，r1/r2 两轮冷靶）。
**这是把实测单价折算到两种库规模，不是本轮新测的真机数据**（本轮不跑真机）。

### 7.1 按 5,773 文件（263 KiB/文件，1.52 GB）

| 项 | 改前 | 改后 | 省 |
|---|---|---|---|
| 源树 stat 趟数 | 2 | 1 | 一趟 ≈ **0.88 s**（同机 `scan=887ms` 为同一形状的一趟） |
| read 次数 | 12,688 | 6,915（−45.5%） | 每文件 1 次 read → 1 次 fstat：<br>r1 `1.87−0.59=1.28 ms` × 5,773 = 7.39 s 累加 ÷ 3.99 = **1.85 s 墙钟**<br>r2 `1.14−0.18=0.96 ms` × 5,773 = 5.54 s ÷ 3.99 = **1.39 s 墙钟** |
| **合计** | | | **2.3–2.7 s**（47–80 s 墙钟的 **3–6%**） |

### 7.2 按 30,731 文件（5.32×）

| 项 | 省 |
|---|---|
| 源树 stat 一趟 | **4.7 s**（线性折算）– **10.9 s**（30k 真树实测的同一形状） |
| read → fstat | 每文件 1.28 / 0.96 ms × 30,731 = 39.3 / 29.5 s 累加 ÷ 3.99 = **9.9 / 7.4 s 墙钟** |
| **合计** | **12–21 s** |

### 7.3 与整链成本的关系（别把它当"2× 的那一半"）

`openOut` 一项（每文件建 inode，4 worker 下 25.9–40.3 ms）仍占六类 syscall 的 74%，
是 47–80 s 墙钟里最大的一块。本次省下的是**扫描段 + 读调用次数**，量级 3–6%（5.7k）/ 十几秒（30k），
与 `docs/迁移交接/13-分析-计数口径与额外读取.md` §D 的结论一致：**这两项解释不了 2×，但确实是白丢的时间。**

---

## 8. 未做与后续（交给下一个 agent）

1. **`docs/架构/transfer.md` 需要同步**（本任务按约束未碰）。漂移量：

   | 锚点 | 改前 | 改后 |
   |---|---|---|
   | `migrateDownloadEntries` | :3486 | **:3501** |
   | copy 分支的空间闸门调用 | :3768 | **:3788** |
   | copy 分支 `target.create` | :3785 | **:3805** |
   | `_copyThenCleanUp` | :4306 | **:4455** |
   | `copyDirectoryContents` | :4844 | **:4993** |
   | `scanEntryForCopy` | :5754 | **:5903** |
   | controller `start` | :730 | 未变 |
   | controller 闸门块（`loadPreferences` → 闸门） | :790-811 | **:793-833** |
   | `copy_kernel.dart` 的读块常量 | :29 / :36 | **:31 / :38** |

   文档正文还要补三件事：① 空间预检的字节**来自 controller 的预扫**（不再是闸门自己量）；
   ② `migrateDownloadEntries` 多了 `prescan`；③ 快路径是「读到 `knownSize` 就停 + 源句柄 fstat」，
   不再是 `readToEof`。

2. **`copyDirectoryContents`**（「复制到本应用」）仍是一趟独立测量，可以复用同一份预扫。
3. **§6.1 的"新增文件不在清单里"**：要给快路径在删源前补一次廉价复核，或显式规定"迁移期间暂停下载"。
4. **`/system/bin/sync`**（删源前的全盘 writeback）仍未分段计时 —— `docs/迁移交接/13-分析-计数口径与额外读取.md` §D.1 #6，
   与本次无关但同样是"日志里看不见的 IO"。