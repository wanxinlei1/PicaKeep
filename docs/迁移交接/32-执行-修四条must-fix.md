# 执行 · 修四条 must-fix（空间预检与三态判定收尾）

- 执行时间：2026-11-01
- 项目：`D:\Flutter_Projucts\PicaComic\PicaKeep`（**不是 TwinTrack**）
- 依据：`docs/迁移交接/21-审查-空间预检与三态判定.md` 的 MF-1 ~ MF-4 + 两处文档订正
- 改动文件（**全部未提交 git**）：
  - `lib/foundation/download_directory_migration.dart`（5,726 → **6,020** 行）
  - `lib/foundation/download_migration_controller.dart`（990 → **1,148** 行）
  - `lib/foundation/migration_task.dart`（1,007 → **1,080** 行）
  - `lib/tools/migration_notification_controller.dart`（416 → **427** 行）
  - `lib/pages/settings/app_settings.dart`（4,380 → **4,406** 行）
  - `test/download_migration_copy_space_and_retention_test.dart`（303 → **701** 行）
  - `test/migration_task_test.dart`（545 → **622** 行）
  - 文档：`docs/迁移交接/31-执行-空间预检与三态判定.md`、`docs/迁移交接/33-执行-修M2与接通提示.md`、
    `docs/迁移交接/30-执行-快路径复用预扫.md`（三处"既有失败"标签订正）
- **未**动 `history.db` / `local_favorite.db`；**未**动 `fsync` / `fstat` / `sendfile` / 块大小；
  **未**提交 git、**未**构建、**未**上真机、**未**跑全量测试

> 行号基线：本报告里 `download_directory_migration.dart` 的行号以 **6,020 行**为准，
> `download_migration_controller.dart` 以 **1,148 行**为准。审查报告里的行号是 5,726 行版，
> 两边会有位移 —— 按符号名对照（下表每条都给了符号）。

---

## 结论（4/4 闭环）

| 条目 | 问题一句话 | 落点 | 红→绿 | 残余 |
|---|---|---|---|---|
| MF-1 | 闸门跑在 seed/建目录/`.nomedia`/清残留之后 | controller 预检 `:686-723`（调用 `:705`）；引擎 create+cleanup 后移 `:3567` / `:3747` | ✅ 见 §1 | 引擎内第二次判定仍有控制文件 |
| MF-2 | 退化路径用一个与磁盘无关的常数估少 | `checkCopyMigrationSpace:1191` + `_measureSourceBytesForCopy:1430` + `_requiredMigrationBytes:1325` | ✅ 见 §2 | 多付一趟遍历；链接不计字节 |
| MF-3 | `finish()` 无条件 done；caveat 只有一个出口 | `migration_task:317` / `:893` / `:1005`；`notification:104` | ✅ 见 §3 | 进度框标签仍是"已失败" |
| MF-4 | 第三条 copy 入口完全不过闸 | `copyDirectoryContents:4683` 调同一道闸（调用在 `:4724`） | ✅ 见 §4 | 该入口必付一趟完整扫描 |

**没有为了让测试变绿放宽任何断言**；唯一被改写的既有断言是"预检未知"那条的 **数值口径**
（`279,445,504` → `11,010,048`），它原本锁的是 MF-2 要删掉的旧估算公式，改后**更严**（见 §2.3）。

---

## 1. MF-1 · 预检必须先于一切写目标

### 1.1 问题（审查证据重核）

审查给的 4 个写动作，在当前代码里逐条成立（改前）：

| 写动作 | 改前位置 | 是否在闸门之前 |
|---|---|---|
| `seedDownloadDatabase`（写 `to/download.db`，旧库改名 `.bak-*`） | `controller:702` | ✅ 是 |
| `media.ensureRoot(to)`（建目标目录） | `controller:846` | ✅ 是 |
| `media.applyRoot(to)`（落 `.nomedia`） | `controller:858` | ✅ 是 |
| `target.create` + `_cleanupPartialArtifacts`（后者是 `delete(recursive:true)`） | `migration:3327-3332` | ✅ 是 |
| 闸门 `checkCopyMigrationSpace` | `migration:3495` | — |

后果：拒绝时目标里已经有 `download.db`（可能还有 `.bak-*`）与 `.nomedia`，
而错误文案写着"源与目标都保持原样"。

### 1.2 修法

1. **controller 增加"写目标之前"的预检**（`download_migration_controller.dart:686-723`）：
   - 位置：`start()` 里 `_preparing = true` 之后、`seedDownloadDatabase` **之前**，
     也就是 `ensureRoot` / `applyRoot` / runner 之前；
   - 前置数据只读：`checkCopyMigrationSpace(scannedBytes: null)` 会走
     `_measureSourceBytesForCopy`（纯读源树），**不依赖任何目标侧副作用**；
   - move 模式（存储紧张）一次都不跑这条闸；源/目标路径结构非法时不跑（让引擎给结构错误，
     见 `downloadMigrationSourceInsideTarget:5971`）；
   - `loadPreferences()` 提到这里（否则应用刚启动时 `_lowStorageMode` 还是默认 false，
     move 模式用户会被白跑一趟 copy 闸）。
2. **引擎内把两个写动作挪到闸门之后**：
   - move 模式（不需要空间闸门）仍在整目录 rename 之前建目录 + 清残留：`:3567-3574`；
   - copy 模式：闸门通过后才建目录 + 清残留：`:3747-3756`。
3. **文案同步纠错**：`DownloadCopySpaceCheck.errorMessage`（`:1010` 起）由
   "源与目标都保持原样" 改成 "本次迁移没有开始，没有复制任何文件" ——
   因为引擎内那道闸是**第二次**判定（见 §1.6 残余 1），那种情况下不能说"目标保持原样"。

### 1.3 零副作用怎么验（MF-1 专项）

只数 `File` 是旧测试漏判的根因。这次用**全量快照**，把目录也当条目：

```dart
// test/download_migration_copy_space_and_retention_test.dart:122
/// **全量**快照：相对路径 + 类型（+ 文件大小）。
///
/// 与 filesUnder 的区别是**目录也算**：MF-1 要证明的是"拒绝时目标里连
/// 目录都没被建出来"（`.nomedia`、`download.db`、空目录都算新建内容），
/// 只数 `File` 抓不到"建出来又删空"的目录。
List<String> snapshotOf(String path) {
  final directory = Directory(path);
  if (!directory.existsSync()) {
    return const <String>[];
  }
  final entries = <String>[];
  for (final entity
      in directory.listSync(recursive: true, followLinks: false)) {
    final relative = p.relative(entity.path, from: path).replaceAll('\\', '/');
    if (entity is Directory) {
      entries.add('$relative|dir');
    } else if (entity is File) {
      entries.add('$relative|file|${entity.lengthSync()}');
    } else {
      entries.add('$relative|link');
    }
  }
  entries.sort();
  return entries;
}
```

断言链（`:375-412`，走**生产链路** `DownloadMigrationController.start`，不注入 runner）：

```dart
createDownloadDb(from.path, <String>['comic']);        // 源根**带 download.db**（触发 seed）
await writeFilled(p.join(from.path, 'comic', 'big.bin'), 10 * mib);
debugMigrationSpaceProbe = (_) async => 5 * mib;

final sourceBefore = snapshotOf(from.path);
final targetBefore = snapshotOf(to);                   // 目标不存在 ⇒ []

await expectLater(controller.start(from: from.path, to: to),
    throwsA(isA<DownloadMigrationException>()...));

expect(snapshotOf(to), targetBefore);                  // 目标全量清单 == 调用前（空）
expect(Directory(to).existsSync(), isFalse);           // 连目录都没建
expect(snapshotOf(from.path), sourceBefore);           // 源逐项原样
// 决策点自身：controller 记下了"预检拒绝"
expect(controller.lastAbort?.precheckRejected, isTrue);
expect(controller.lastAbort?.noticeDetail, contains('空间不足已中止'));
```

外加一条**引擎内**用例（`:414-438`）：目标预置上次中断的 staging 残留
`comic.__picakeep_partial__/half.bin`，拒绝后断言 `snapshotOf(to) == targetBefore` 且
残留目录 `existsSync() == true` —— 证明"清残留"也挪到了闸门之后。

### 1.4 红（改前，真实输出）

```
00:00 +7 -1: MF-1 · copy 预检先于一切写目标 源 10 MiB + 库 + 目标剩 5 MiB ⇒ 拒绝，且目标目录零新建内容 [E]
  Expected: []
    Actual: ['.nomedia|file|0', 'download.db|file|12288']
     Which: at location [0] is ['.nomedia|file|0', 'download.db|file|12288'] which longer than expected
00:01 +7 -2: MF-1 · copy 预检先于一切写目标 引擎内：目标里的暂存残留不得在闸门之前被清掉 [E]
  Expected: ['comic.__picakeep_partial__/half.bin|file|3', 'comic.__picakeep_partial__|dir']
    Actual: []
     Which: at location [0] is [] which shorter than expected
```

读法：改前目标里确实多出了 `.nomedia` 与一个 12,288 字节的 `download.db`
（= seed 产物），正是审查说的"`errorMessage` 里那句'源与目标都保持原样'是假话"；
引擎内那条则显示残留被 `_cleanupPartialArtifacts` 删掉了（`Actual: []`）。

### 1.5 绿（改后，真实输出）

```
00:00 +7: MF-1 · copy 预检先于一切写目标 源 10 MiB + 库 + 目标剩 5 MiB ⇒ 拒绝，且目标目录零新建内容
00:00 +8: MF-1 · copy 预检先于一切写目标 引擎内：目标里的暂存残留不得在闸门之前被清掉
...
00:02 +16: All tests passed!
```

（上面是加这两条时的整文件输出，当时该文件 16 条；交付时该文件共 18 条 ——
后续又补了"目标在源内部"与"续跑无留存不产生噪音"两条，见 §2.4 / §3.4。）

### 1.6 残余风险

1. **引擎内第二次判定的窗口**：controller 预检与引擎闸门之间隔着 seed/建目录/`.nomedia`。
   如果这期间可用空间变少（别的进程写入/用户新下载），引擎会拒绝，而目标里已经留下
   seed 的 `download.db` 与 `.nomedia`（**不会有内容副本** —— 这一点有专门用例锁着：
   `MF-3` 的"引擎内第二次判定拒绝"用例断言目标里除这两个控制文件外 `isEmpty`）。
   这是"两次 df 之间世界会变"的固有权衡：要么接受控制文件残留，要么为省一次 df 承担
   ENOSPC 风险。选前者。
2. **代价**：copy 模式现在多一趟源树遍历（controller 预检），真机 3 万文件约 10 s；
   随后引擎还会做它自己的预扫。这是一次性成本，换来"拒绝时目标零内容"。
3. **源目录不存在时预检直接放行**（`checkCopyMigrationSpace` 的源存在性守卫）：没有内容要写，
   不该报空间不足；随后 controller 的前置检查（源库读不出）会拦住，不会建目标。

---

## 2. MF-2 · 退化路径必须估高，不许用常数混过去

### 2.1 问题（审查证据重核）

`checkCopyMigrationSpace` 在 `scannedBytes == null` 时调 `_requiredMigrationBytes`（**改前**的口径），后者：

1. `_readDownloadDirectorySizes` 在 **0 行**时返回 `{}`（不是 `null`）⇒ `total = 0`
   ⇒ `required = 0 × 1.05 + 256 MiB`，**与磁盘内容完全无关**；
2. 只统计 `download.db.directory` 里出现过的目录 ⇒ 根级文件（`history.db` /
   `local_favorite.db` 确实是待搬条目）与库外的孤儿目录**一个字节都不计**；
3. `_countFilesRecursive` 只判"是不是空壳"，不取字节。

方向是**估少** ⇒ 放行 ⇒ 中途 ENOSPC ⇒ 半个现场 —— 与这道闸存在的唯一理由相反。

### 2.2 修法

1. **copy 闸门改成"真实字节，否则拒绝"**（`checkCopyMigrationSpace:1191`）：
   - `scannedBytes != null`：沿用引擎预扫（不变）；
   - `scannedBytes == null`：**自己只读地重扫一遍**（`_measureSourceBytesForCopy:1430`），
     口径与引擎入口过滤逐条对齐：
     - 顶层 `download.db` / `download.db.bak-*` / `.nomedia` 不计；
     - 目标在源内部时跳过通往目标的子树（否则续跑把已有副本再算一遍，自己判自己放不下）；
     - **链接不计数**（`_copyDirectory`/快路径对链接一律抛错，链接目标的字节永远不会落到
       目标卷），但会打一条 `LogLevel.warning`；
   - 量不出来（IO/权限）⇒ `reason='unknown'` + 拒绝，**不猜**；
   - **copy 闸门不再调用库 `size` 估算**（那条路就是估少的来源）。
2. **`_requiredMigrationBytes`（move 回退闸）也按同一原则收紧**（`:1325`）：
   - 真实递归字节是**下界**（含根级文件与孤儿目录）；
   - 库 `size` 只对**磁盘上确实有文件**的目录采信（空壳/幽灵目录按 0，082 的既有契约），
     且取 `max(库值, 真实值)`；
   - 量不出真实字节 ⇒ `-1`（未知）。
3. **`_readDownloadDirectorySizes` 空表返回 `null`**（`:1488`）：`{}` 与"读不出来"对空间
   判定是同一件事 —— 都不许当 0 用。
4. **结果与日志都标明"这次重扫过"**：`DownloadCopySpaceCheck.rescannedSource`（`:1023` 起），
   `toLogLine` 追加 `；预扫未知，已重扫源树`。

### 2.3 红（改前，真实输出）

三个用例都把 `debugMigrationSpaceMarginBytes` 调到 `0`：那 256 MiB 是给"库估算"兜底的余量，
留着会把"常数与磁盘无关"这个 bug 盖住（10 MiB 源永远 < 256 MiB ⇒ 改前也会拒绝）。
调到 0 之后，改前的 `required` 就是 **0**，bug 才可观测。**断言本身没有放宽**。

```
00:01 +7 -3: MF-2 · 预扫未知时的口径不许估少 空表 + 源 10 MiB + 可用 5 MiB ⇒ 必须拒绝（改前 required=0） [E]
  Expected: throws <Instance of 'DownloadMigrationException'> with `message`: contains '5.0 MiB'
    Actual: <Instance of 'Future<DownloadMigrationResult>'>
     Which: emitted <Instance of 'DownloadMigrationResult'>
00:01 +7 -4: MF-2 · 预扫未知时的口径不许估少 空表 + 源 10 MiB + 可用 20 MiB ⇒ 不误拦（放得下就得搬） [E]
  Expected: <11010048>
    Actual: <0>
00:01 +7 -5: MF-2 · 预扫未知时的口径不许估少 库里有行但磁盘上是孤儿目录/空壳 ⇒ 仍按真实字节拒绝 [E]
  Expected: throws <Instance of 'DownloadMigrationException'>
    Actual: <Instance of 'Future<DownloadMigrationResult>'>
     Which: emitted <Instance of 'DownloadMigrationResult'>
```

读法：
- 第 1 条：空表 + 10 MiB 源 + 只剩 5 MiB ⇒ 改前**根本不拒**，迁移照跑
  （`emitted DownloadMigrationResult`）—— 这就是会放大成真机 ENOSPC 的那条；
- 第 2 条：`requiredBytes == 0` —— 磁盘上有 10 MiB，闸门却说"要 0 字节"；
- 第 3 条：库里的行指向不存在的目录、真实字节全在库外的孤儿目录里 ⇒ 改前同样放行。

### 2.4 绿（改后，真实输出）

```
00:01 +9: MF-2 · 预扫未知时的口径不许估少 空表 + 源 10 MiB + 可用 5 MiB ⇒ 必须拒绝（改前 required=0）
00:01 +10: MF-2 · 预扫未知时的口径不许估少 空表 + 源 10 MiB + 可用 20 MiB ⇒ 不误拦（放得下就得搬）
00:01 +11: MF-2 · 预扫未知时的口径不许估少 目标在源内部（真机配置）⇒ 目标子树不计入 required，不自己判自己放不下
00:01 +12: MF-2 · 预扫未知时的口径不许估少 库里有行但磁盘上是孤儿目录/空壳 ⇒ 仍按真实字节拒绝
```

断言形态（`test/…:451-546`）：
- 拒绝：`throwsA` + `requiredBytes == 11,010,048`（10 MiB × 1.05）+ `rescannedSource == true`
  + `filesUnder(to)` 为空；
- **不误拦**：可用 20 MiB ⇒ 迁移照常搬完（`movedEntries == 1`）+ `requiredBytes == 11,010,048`
  —— 证明精确字节**不叠 256 MiB 余量**（否则 266.5 MiB > 20 MiB 会误拦）；
- **目标在源内部**（真机配置：源 `…/pica`、目标 `…/pica/picakeep/download`，目标里已有
  上一次留下的 10 MiB）：可用 12 MiB ⇒ `requiredBytes == 11,010,048`（**不是 21 MiB**）
  且放行。这条用例在本轮**抓到一个真 bug**：测量函数最初用了 `p.normalize`（Windows 上
  返回反斜杠），而 `_isInside` 按 `'$parent/'` 判前缀 ⇒ "目标在源内部"漏判、目标子树
  被重复计入 ⇒ 真机配置会被误拦。已改成 `_normalize`（见 §6.3 修改清单第 1 条）；
- 孤儿目录：`requiredBytes >= 11,010,048`。

### 2.5 被改写的既有断言（说明，不是放宽）

`test/download_migration_copy_space_and_retention_test.dart:182`（"预扫未知 + 空间不足"）
原来断言 `requiredBytes == (10 MiB × 1.05).ceil() + 256 MiB = 279,445,504`。
那条锁的正是 MF-2 要删掉的旧公式（对精确字节再叠 256 MiB）。改后断言
`requiredBytes == 11,010,048` + `rescannedSource == true` + 日志里出现
`预扫未知，已重扫源树` —— **数值区间收窄了 25 倍，是加严**。

### 2.6 残余风险

1. **退化路径的代价是一趟完整扫描**：真机 3 万文件约 10 s，而 8 s 预算本来就意味着
   "这趟扫描躲不掉"。审查也明确认可这个代价。
2. **链接不计字节**：只含链接的源树，`required` 会偏小。理由是链接条目本来就不会被复制
   （`_copyDirectory` 抛错），它的字节不会写到目标卷；日志里有 warning。
   如果将来给链接加了复制实现，这里必须同步改成"计入或拒绝"。
3. **源树读不动 ⇒ copy 模式整体不可用**（`unknown` ⇒ 拒绝）。与 082「拿不到空间就不冒险」
   同口径；出路是切"存储紧张模式"（move 模式不跑这条闸）。
4. **续跑时的口径仍偏保守**：copy 模式中断后源里还有"已复制到目标"的条目，预检会把它们
   算进 `required`（引擎预扫本来就这样）。方向是**高估**，可能误拦续跑；没有本轮引入的新偏差。

---

## 3. MF-3 · 拒绝不许报"迁移完成"，caveat 覆盖所有完成出口

### 3.1 问题（审查证据重核）

1. `MigrationTaskController.finish()` 无条件 `stage = 'done'` ⇒ 通知
   `buildMigrationNotice` 得到 `finished` / "迁移完成，点按查看结果"；
2. `DownloadMigrationController` 停止时只把 `_running` 置 false，**不带"为什么停"**，
   任务壳无从区分"搬完了"与"被拒了"；
3. `completionCaveat` 唯一消费点是 `app_settings.dart`（设置页完成提示），
   任务面板续跑（`migration_task.dart` 的 `resume`）与通知都不读。

### 3.2 修法

| 出口 | 改法 | 位置 |
|---|---|---|
| 任务壳终态 | `finish(id, {completed = true, detail})`：`completed == false` 落 `failed`（不顶 100%）；新增 `terminalDetail` | `migration_task.dart:317`（handle）/ `:765`（controller）/ `:778`（terminalDetail） |
| controller 记录原因 | 新增 `DownloadMigrationAbort` + `lastAbort` / `lastCompletionNote`；预检拒绝、前置失败、runner 抛异常、结果未落定都写 | `download_migration_controller.dart:226` / `:471` / `:478` / `:633` |
| M4 adapter | `!isRunning` 时按 `lastAbort` 决定 `finish(completed: false, detail: abort.noticeDetail)`；否则 `finish(detail: lastCompletionNote)` | `migration_task.dart:893-913` |
| 通知（出口 1） | `buildMigrationNotice(terminalDetail:)`：`done` 时拼 caveat，`failed` 时整句替换（**不含"迁移完成"**） | `migration_notification_controller.dart:104` |
| 任务面板续跑（出口 2） | 拿到结果后打 `LogLevel.warning`：`任务面板续跑完成：<completionCaveat>（toRoot=…）` | `migration_task.dart:1005` |
| 设置页（出口 3） | 既有 `_reportDownloadMigrationResult` 消费 `completionCaveat`（114 轮已接） | `app_settings.dart` 既有 |
| headless | 结果对象本身带 `completionCaveat` + `_annotateRetainedSourceDatabase` 的 warning（既有） | `download_directory_migration.dart` 既有 |

新增一行短版文案 `DownloadMigrationResult.completionCaveatBrief`（`:1914`）：
通知栏折叠态只有一行，长版的三句话放不下；但 `旧目录仍保留 download.db（N 行）`
这个关键短语**逐字保留**，与长版同源（同一组字段），不会漂移。

### 3.3 红（改前，真实输出）

壳层（`finish(completed:false)` 被无视 + `detail` 被丢掉）：

```
00:00 +0 -1: MF-3 · 终态区分完成与已中止 finish(completed: false) ⇒ 阶段 failed，通知不说「迁移完成」 [E]
  Expected: 'failed'
    Actual: 'done'
     Which: is different.
00:00 +0 -2: MF-3 · 终态区分完成与已中止 完成 + 留存意见 ⇒ 通知必须带「旧目录仍保留 download.db」 [E]
  Expected: contains '旧目录仍保留 download.db（3 行）'
    Actual: '迁移完成，点按查看结果'
     Which: does not contain '旧目录仍保留 download.db（3 行）'
```

链路层（controller → 壳 → 通知）：

```
00:02 +8 -7: MF-3 · 完成/中止的出口覆盖 引擎内第二次判定拒绝（两次探测之间空间变少）⇒ 通知不说完成 [E]
  Expected: throws <Instance of 'DownloadMigrationException'>
    Actual: <Instance of 'Future<DownloadMigrationResult?>'>
     Which: emitted <Instance of 'DownloadMigrationResult'>
```

（这条红是"预检口径"与"终态"叠加的结果：改前闸门根本没拒，所以连"是否报完成"都无从谈起；
§3.4 的绿同时锁住两件事。）

### 3.4 绿（改后，真实输出）

```
00:13 +168: MF-3 · 终态区分完成与已中止 finish(completed: false) ⇒ 阶段 failed，通知不说「迁移完成」
00:13 +169: MF-3 · 终态区分完成与已中止 完成 + 留存意见 ⇒ 通知必须带「旧目录仍保留 download.db」
00:13 +170: MF-3 · 终态区分完成与已中止 完成但无留存意见 ⇒ 通知不带 download.db（提示不变成噪音）
00:01 +14: MF-3 · 完成/中止的出口覆盖 引擎内第二次判定拒绝（两次探测之间空间变少）⇒ 通知不说完成
00:01 +15: MF-3 · 完成/中止的出口覆盖 任务面板续跑完成 ⇒ 日志里必须能读到留存意见（无 UI 出口）
00:01 +16: MF-3 · 完成/中止的出口覆盖 任务面板续跑 + 源根没有库 ⇒ 三个出口都不出现留存提示（不产生噪音）
```

三条出口的断言（真实文本，不是 mock）：

| 出口 | 断言 |
|---|---|
| 设置页 | 既有 `app_settings_migration_panel_test.dart:454-541`：有留存 ⇒ 屏上出现 `download.db`/`3 行`；无留存 ⇒ 两者 `findsNothing` |
| 任务面板续跑 | 走真实 `DownloadMigrationCheckpoint().resume()` ⇒ 日志含 `任务面板续跑完成：旧目录仍保留 download.db（3 行）`，且壳 `terminalDetail` 也带上同一句；源根没有库时——日志**不含**该句、`lastCompletionNote == null`、通知就是默认的"迁移完成，点按查看结果" |
| 通知 | `buildMigrationNotice(terminalDetail:)`：拒绝时 `state=failed`、`detail` 含 `空间不足已中止` 且 **不含** `迁移完成`；成功时 `detail` 含 `旧目录仍保留 download.db（3 行）`；无 caveat 时 `detail == '迁移完成，点按查看结果'` |
| headless | controller 直接调用：`lastCompletionNote` 有值 +（既有）warning 日志，由 §2 的留存用例覆盖 |

**"引擎内第二次判定"这条用例还额外证明**：拒绝时目标里除 `download.db` / `.nomedia`
之外**没有任何内容条目**（`content` 过滤后 `isEmpty`），把 MF-1 的承诺钉在
"内容零副作用"这个可辩护的强度上（而不是"零新建文件"）。

### 3.5 残余风险

1. **进度框的 stage 标签仍是"已失败"**（`migration_progress_dialog.dart:192`）。
   拒绝时用户会看到进度框写"已失败"，紧接着设置页弹"迁移没能开始"。语义不矛盾，
   但"已中止"比"已失败"更准。本轮没加新 stage（会牵动 3 个 UI 文件与既有断言）。
2. **通知一行装不下长版 caveat**：用短版；若要更完整，用户点进设置页能看到长版。
3. **UI 文案只有 widget test**：没有出图、没有真机观感确认（沿用既有残余风险口径）。

---

## 4. MF-4 · 第三条 copy 入口也过同一道闸

### 4.1 问题（审查证据重核）

> 下面这段是**改前**的行号（审查基线 5,726 行版），改后 `copyDirectoryContents` 在 `:4683`。

```
app_settings.dart:4000  _copyOriginalDirIntoApp(from)        // 「复制到本应用」
  → controller.startCopy                                    // download_migration_controller.dart:536
  → copyDirectoryContents(from, to)                          // download_directory_migration.dart:4431
      :4464-4468  建目标目录 + 清残留，然后直接复制
```

全程没有 `checkCopyMigrationSpace`，也没有 `checkDownloadMigrationSpace`。它搬的是
**"原应用下载目录"**（与 16 GB 现场同阶），同样是双份占用，同样会在 ENOSPC 时留下半份副本。

### 4.2 修法（**不复制一份逻辑**）

`copyDirectoryContents`（`:4683`）在"源存在"判定之后、`target.create` / `_cleanupPartialArtifacts`
**之前**调用**同一个** `checkCopyMigrationSpace`（`:4716-4734`，调用在 `:4724`）：

```dart
final copySpace = await checkCopyMigrationSpace(
  from: sourcePath,
  to: targetPath,
  scannedBytes: null,     // 这条入口没有预扫 ⇒ 闸门自己只读地量
);
LogManager.addLog(LogLevel.info, 'DownloadMigration',
    '复制前空间预检（复制到本应用）：${copySpace.toLogLine}');
if (!copySpace.allowed) {
  throw DownloadMigrationException(copySpace.errorMessage);
}
```

三个入口都只是**调用这一个函数**，没有第二份判定：

| 入口 | 调用点 | 数据来源 |
|---|---|---|
| 设置页 / 任务面板续跑（`controller.start`） | `download_migration_controller.dart:705` | `scannedBytes: null`（自己量） |
| 引擎 copy 分支 | `download_directory_migration.dart:3737` | 引擎预扫 `totalBytes`（未知则自己量） |
| 复制到本应用（`copyDirectoryContents`） | `download_directory_migration.dart:4724` | `scannedBytes: null`（自己量） |

`controller.startCopy` 同时补了终态（`_lastAbort`），`app_settings._copyOriginalDirIntoApp`
补了 `try/catch`：拒绝时弹"复制没能开始 + 要多少/剩多少"，不再抛到按钮回调外面
（`app_settings.dart:4042-4065`）。

### 4.3 红（改前，真实输出）

```
00:01 +7 -6: MF-4 · copyDirectoryContents 同样过闸 源 10 MiB / 可用 5 MiB ⇒ 拒绝，目标零新建内容、源不动 [E]
  Expected: throws <Instance of 'DownloadMigrationException'> with `message`: (contains '10.5 MiB' and contains '5.0 MiB')
    Actual: <Instance of 'Future<DownloadMigrationResult>'>
     Which: emitted <Instance of 'DownloadMigrationResult'>
```

### 4.4 绿（改后，真实输出）

```
00:01 +12: MF-4 · copyDirectoryContents 同样过闸 源 10 MiB / 可用 5 MiB ⇒ 拒绝，目标零新建内容、源不动
00:01 +13: MF-4 · copyDirectoryContents 同样过闸 源 5 MiB / 可用 10 MiB ⇒ 照常复制（闸门不误拦）
```

断言：`throwsA` + `snapshotOf(to) == []`（连目录都没建）+ `snapshotOf(from) == before`
（只复制不删源）+ `debugLastCopySpaceCheck.reason == 'insufficient'` + 日志出现
`复制前空间预检（复制到本应用）`；反例锁"放得下就照常复制"。

### 4.5 残余风险

1. 这条入口没有入口预扫，所以**必付一趟完整源树遍历**（首次进入"复制到本应用"时）。
   原应用目录可能与 16 GB 同阶，这趟扫描在真机上是分钟级风险 —— 未实测。
2. 设置页那条弹窗文案（"复制没能开始"）只有代码级接线，**没有 widget test 覆盖**
   （要模拟整页 + 点击，超出本轮范围）；controller 层的 `lastAbort` 已被 §4.4 覆盖。

---

## 5. 两处文档订正

### 5.1 `settings[22]` 的真实依赖（`docs/迁移交接/31-执行-空间预检与三态判定.md` §3.3）

**改前**（错）：`empty` 一旦变成新枚举值 ⇒ `sourceSettled` 恒假 ⇒
"`settings[22]` 永不写" ⇒ "内容全搬完但新目录永不生效"。

**事实**：`settings[22]` 的三个写点只要求 `databaseSettled`，**都不读 `sourceSettled`**：
`app_settings.dart:2953`（`_commitDownloadMigrationRoot` 的 `if (!result.databaseSettled)`）、
`migration_task.dart:943`（续跑前置判断）、`migration_task.dart:973`（真正写设置）。

**真正会坏的是另外两条**：

| 后果 | 位置 |
|---|---|
| `pending` 永不销账（任务面板永远显示"有未完成的迁移"） | `download_migration_controller.dart:922-923` 的 `if (sourceSettled) await _savePending(null)` |
| `media.forgetRoot(from)` 永不调用（旧根的 MediaStore 行永远留着） | `download_migration_controller.dart:949-950` |

**结论不变**（不改 `empty` 语义仍然是对的），但理由已按上面改写，并加了一个显式
"订正（2026-11-01，审查 B6）"块，避免下一个人照着错误因果做决定。

> 上面三个"位置"引用的是**原报告的行号基线**（5,726 / 990 / 1,007 行版）。本轮改动后：
> `pending` 销账在 `download_migration_controller.dart:1074`、
> `media.forgetRoot` 在 `:1101`；任务面板续跑的 `databaseSettled` 判断在
> `migration_task.dart:1016`、写设置 `await writer(pending.to)` 在 `:1046`。

### 5.2 「既有失败」标签（三处报告）

**证据**（审查 C10，已复核）：

```
git show HEAD:lib/foundation/download_directory_migration.dart | Select-String '_canUseFastCopy|runFastCopy|debugFastCopyEnabled'
→ 命中 0 次
```

HEAD 里没有快路径；`debugFastCopyEnabled = true`（`lib/foundation/download_directory_migration.dart:717`）默认开。

**准确说法**：那两条红**不是「既有」**，而是
「**相对于 HEAD 而言是新引入的能力，其测试基线在 HEAD 不存在**」—— 由同工作区**未提交**的
快路径改动引入。

改到了三处（每处都留了带日期的订正块，不删原文，便于追溯）：

| 文件 | 位置 | 改法 |
|---|---|---|
| `docs/迁移交接/31-执行-空间预检与三态判定.md` | §4.2 | 正文"它们是既有失败"→"不是既有失败，而是…"+ 订正块（含 C10 证据命令） |
| `docs/迁移交接/33-执行-修M2与接通提示.md` | §4.2、§5.4 | 同上 + 残余风险 4 改成"两条红仍红，但不是既有" |
| `docs/迁移交接/30-执行-快路径复用预扫.md` | §5.2、§5.3 表格 | 该报告是标签出处，加订正块 + 表格行同步 |

---

## 6. 门禁结果

### 6.1 `flutter analyze`

```
flutter analyze
→ 89 issues found. (ran in 9.1s)      // 0 error / 9 warning / 80 info，exit=1
```

- 逐文件核对：**本次触碰的 7 个文件贡献 0 条**（用 `Select-String` 过一遍全量输出，
  7 个文件名均无命中）；
- 89 与前三轮报告记录的数字**完全一致**；全部落在 `tool/_tmp_*_preview_test.dart`、
  `tool/bench/*` 等本轮未触碰的文件里（他人未提交的既有 lint），本轮没有为了让门禁变绿去动它们。

### 6.2 定向测试（任务书指定的 7 个文件）

```powershell
flutter test test/download_directory_migration_test.dart `
  test/download_migration_copy_safety_test.dart `
  test/download_migration_copy_space_and_retention_test.dart `
  test/migration_fast_copy_test.dart test/migration_fast_copy_plan_reuse_test.dart `
  test/migration_task_test.dart test/app_settings_migration_panel_test.dart --concurrency=1
```

```
00:01 +23 -1: download_directory_migration_test.dart: 默认模式：全部复制成功后才清理旧目录 搬完一本不删一本，全部成功后才清理 [E]
00:01 +30 -2: download_directory_migration_test.dart: 进度模型 按条目回调，最后一条到 100% [E]
00:15 +182 -2: Some tests failed.
```

**182 通过 / 2 失败**。两条失败全部在 `download_directory_migration_test.dart`，
文本与既往报告逐字相同（`at location [2] is cleaningUp instead of copying`；`Expected <6> / Actual <5>`）。

### 6.3 为什么那两条与本次改动无关（比"A/B 关闸"更强的证据）

审查已经证明 HEAD 里没有快路径。本轮再补**两个方向**的证据，都不需要改测试：

**(A) 还原到改动前 → 同样两条红、文本逐字相同**

把本轮触碰的 5 个 lib 文件整体换回改动前版本（`download_directory_migration.dart` 的
`Get-FileHash` = `7CA15F0465411948ABFBA6925A4F0AE00532FF6C6E112CF9A481A9C5FFF44618`，
与 `docs/迁移交接/33-执行-修M2与接通提示.md` §4.2 记录的哈希一致），只跑这两条：

```
00:00 +0 -1: 默认模式：全部复制成功后才清理旧目录 搬完一本不删一本，全部成功后才清理 [E]
  Which: at location [2] is DownloadMigrationPhase:<DownloadMigrationPhase.cleaningUp> instead of DownloadMigrationPhase:<DownloadMigrationPhase.copying>
00:00 +0 -1: 进度模型 按条目回调，最后一条到 100% [E]
  Expected: <6>
    Actual: <5>
```

**(B) 只关掉快路径（`debugFastCopyEnabled = false`，一处一字符）→ 两条都绿**

```
00:00 +0: 默认模式：全部复制成功后才清理旧目录 搬完一本不删一本，全部成功后才清理
00:00 +1: All tests passed!
00:00 +0: 进度模型 按条目回调，最后一条到 100%
00:00 +1: All tests passed!
```

结论：这两条红的充分必要条件是**"目标全新时走文件级快路径"**这个（HEAD 不存在的）
未提交能力 —— 快路径把 3 个条目一次性摊平复制，逐条目 `copying` 回调因此少一次、
`completed` 最大到 5 而不是 6。与空间闸门、与 MF-1~MF-4 的任何一行都无关。

**还原校验**：
- A/B 结束时从 `pk_mf_green` 快照逐文件恢复，哈希与该快照一致
  （`download_directory_migration.dart` = `3ED22667…35D85`、
  `download_migration_controller.dart` = `A06F40F6…B0709`、
  `migration_task.dart` = `3C2151B7…F9B94B`）；
- 之后又做过下面 5 处修改（**交付版哈希必然与上面不同，不再拿哈希当证据**）：
  1. `_measureSourceBytesForCopy` 里 `p.normalize` → `_normalize`（**行为修复**：
     Windows 上 `p.normalize` 返回反斜杠，而 `_isInside` 按 `'$parent/'` 判前缀，
     混用会让"目标在源内部"漏判、目标子树被重复计入 —— 由新增的
     "目标在源内部（真机配置）"用例当场抓到）；
  2. `checkDownloadMigrationSpace` 调 `_requiredMigrationBytes` 时补
     `excludeSubtree: targetPath`（move 模式的回退估算同样排除目标子树）；
  3. `migrateDownloadEntries` 里一段过时注释（"空间预检只在 move 模式算"）改写；
  4. `var current` → `final current`；
  5. controller 里一句注释与文案同步（"源与目标都保持原样"已改）；
- 交付版的**可核查事实**：红臂残留标记（`_redLegacyMeasure` / `redCompleted` /
  `_redReadSizes` / `_redCountFiles` / `if (false` / `if (true)`）
  在三个文件里 `Select-String` 命中 **0** 次；并且上述修改之后**重跑过整个门禁**
  （§6.1/§6.2 的数字就是最后一次重跑的结果）。

### 6.4 追加的邻近回归（不在任务书清单里，但被我改到）

改完后又跑了 3 个**不在门禁清单**、但会碰到本次改动的文件：

```
flutter test test/migration_notification_controller_test.dart `
  test/migration_task_panel_test.dart `
  test/download_migration_controller_database_gate_test.dart --concurrency=1
→ 00:03 +44: All tests passed!
```

第一次跑是 `+43 -1`：`download_migration_controller_database_gate_test.dart`
的「P1-3 文案」用例断言 `contains('前置检查未通过')`，而我一度把
`DownloadMigrationCheckpoint.resume` 的异常文案改成了纯 `lastAbort.message`
（丢了原句式）。已改成"原句式 + 括号里追加具体原因"，既保留既有断言，
又让用户能看到"要多少/剩多少"。**这条是我自己引入又自己修掉的**，不是既有红。

### 6.5 未跑的部分

**未跑全量**（仓库 459 个测试文件，30–60 分钟）。本轮只跑了上面 7 个文件 / 184 个用例，
外加 3 个邻近文件的 44 条与 A/B 时的单条重跑。真机、构建、git 提交一律没做。

---

## 7. 残余风险（汇总）

1. **引擎内第二次判定可能留下控制文件**（`download.db` / `.nomedia`）：两次 `df` 之间空间
   变少时无法避免；内容副本有专门用例证明为零（§3.4）。文案已从"源与目标都保持原样"
   改成"没有复制任何文件"。
2. **copy 模式多一趟源树遍历**（controller 预检）+ 退化路径再一趟（引擎/闸门自量）。
   真机 3 万文件 ≈ 10 s/趟，未实测总耗时。
3. **续跑口径偏保守**：源里"已复制到目标"的条目仍计入 `required`（引擎预扫既有口径），
   可能误拦续跑；方向是高估。
4. **链接不计字节**（只警告）：与"链接条目不会被复制"一致；若将来支持复制链接必须改这里。
5. **`df` 读不到 ⇒ copy 模式不可用**（既有）：用户可切"存储紧张模式"。
6. **进度框终态文案"已失败"**（不是"已中止"）：未改，属文案精度问题。
7. **UI 只到 widget test**：设置页/通知的文本断言都有，但没有出图、没有真机观感确认；
   `_copyOriginalDirIntoApp` 的"复制没能开始"弹窗没有 widget test。
8. **`completionCaveat` 与 `completionCaveatBrief` 是两份字符串**：同源字段、同关键短语，
   但措辞改动要改两处（已用同一个 getter 相邻定义降低漂移概率）。
9. **`DownloadCopySpaceCheck.rescannedSource` 只是标记**：不参与判定，只进日志/结果；
   排查"预检说够、复制却 ENOSPC"时要先看它。
10. **真机未验**：本轮全部证据来自 Windows 单元/集成测试。`df` 的真实路径、预检耗时的
    真机量级、通知栏在 Android 13+ 的截断长度都未实测。

---

## 8. 明确没做

- ❌ 不改 `history.db` / `local_favorite.db`；
- ❌ 不动 `fsync` / `fstat` / `sendfile` / 块大小 / 并发；
- ❌ 不提交 git、不构建、不跑真机；
- ❌ 不跑全量测试；
- ❌ 不为了让测试变绿放宽断言（唯一被改写的既有断言是旧估算公式的数值口径，见 §2.5，方向是加严）；
- ❌ 不在"复制到本应用"的 UI 上加新的开关/文案（只补了失败弹窗）。
