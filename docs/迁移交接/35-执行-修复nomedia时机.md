状态: 已完成
类型: 执行

# 执行 · 修复 `.nomedia` 时机（复制期间目标目录裸奔）

- 执行时间：2026-11-02
- 项目：`D:\Flutter_Projucts\PicaComic\PicaKeep`
- 基线：HEAD `3539f39`（工作区原有 1 个未跟踪文档 `docs/迁移交接/15-分析-媒体扫描器未启用.md`，本轮未动）
- 本轮边界：**未提交 git**、未构建 APK、未跑真机、未改 `MigrationMediaScanner.kt`、
  未改空间预检 / 留存判定 / `total` 口径、**未动 `start()`**。
- 文中行号均为**改后**工作区实际行号。

---

## 结论（先看 4 条）

1. **两处都改成"复制前落标记"**，但落点不是调用方，而是 `copyDirectoryContents`
   内部的一个 `beforeCopy` 钩子 —— 空间闸门在这个函数内部，写在调用之前会先建目标
   目录，破坏 MF-1「拒绝时目标零新建内容」。
2. `startCopy()` 新增**失败回滚**：`failures` 非空 / `stopped` / 抛异常三条路径都撤掉
   **我们写的**那份 `.nomedia`；顺手修掉既有缺陷「复制全挂仍写标记 → 假完成」。
3. Pixiv 按上一版结论落地：标记写进 **staging**、发布 rename 后**当场撤掉**、终态仍由
   `cleaned` 段的 `applyRoot(to)` 落。另补一条**崩溃窗口**的续跑判据
   （`_matchesSnapshotAllowingRootMarker`），否则"rename 成功但 journal 还停在 `copy`"
   会撞「迁移目标内容冲突」。
4. 红→绿实跑：下载侧 4 红 → 6 绿；Pixiv 侧 1 红 → 3 绿（含 1 条既有约束守卫）。
   门禁 `flutter analyze` **93**（零新增）、定向测试 **62 全绿**。

---

## 一、为什么这是逻辑错误，不是性能问题

`.nomedia` 的语义是「MediaScanner 跳过整棵子树」（`download_directory_migration.dart:21-30`）。
它的**生效前提是"在第一个文件出现之前就存在"**：

- 晚写 = 复制期间 MediaProvider 已经按"新增文件"逐条登记，图片还要解码生成缩略图；
  这段成本落在**相册/媒体进程**上，本应用既不能暂停也不能分批（用户实测 96.8% CPU / ~90 s）。
- 这不是"标记写得慢"，是**顺序错了**：`start()` 早就写成"复制前"
  （`download_migration_controller.dart:1049` 的 `applyRoot` → runner 在 `:1088` 才开跑），
  另外两条却没跟上。

本轮只改顺序与回滚，**不测性能、不动扫描器**。

---

## 二、修复 1 · `startCopy()`（复制到本应用）

### 2.1 改在哪

| 文件 | 位置 | 改了什么 |
|---|---|---|
| `download_directory_migration.dart` | `:4830` / `:4888` | `copyDirectoryContents` 新增可选参数 `beforeCopy(targetPath)`，在**空间闸门通过 → 建目录 → 清暂存残留之后、列源目录之前**调用一次 |
| `download_migration_controller.dart` | `:611-629` | `startCopy` 传入钩子：`isHidden` 记录"原来有没有" → `hideRoot` 落标记 |
| `download_migration_controller.dart` | `:631-637` | 复制没完成（`failures` 非空 / `stopped`）→ 回滚；完成后才走原来的 `load` + `applyRoot` |
| `download_migration_controller.dart` | `:642` | `catch` 里同样回滚后再 rethrow |
| `download_migration_controller.dart` | `:659-679` | 新增 `_discardCopyMarker(...)`：只撤**我们**写的那份，撤不掉只记日志 |
| `download_media_visibility.dart` | `:245-258` | 新增 `removeRootMarker(root)`：删 `.nomedia` 但**不** `scanRoot` |

### 2.2 改前 / 改后（顺序）

```dart
// 改前：复制完才写（HEAD 行号 :590 → :602）
final result = await copyDirectoryContents(from: from, to: to, ...);
final media = DownloadMediaVisibility.instance;
await media.load();
await media.applyRoot(to);          // ← 第一个文件早就落地了
```

```dart
// 改后：复制前写（:611），复制后再落最终可见性（:636-638）
beforeCopy: (targetPath) async {
  markerPreexisting = await media.isHidden(targetPath);
  final hidden = await media.hideRoot(targetPath);   // ← 第一个文件之前
  markerWritten = hidden && !markerPreexisting;
  ...
},
...
if (result.failures.isNotEmpty || result.stopped) {
  await _discardCopyMarker(media, to, created: markerWritten);
} else {
  await media.load();
  await media.applyRoot(to);        // 终态：隐藏=幂等；可见=删标记+批量通知
}
```

### 2.3 判断依据（每条都说清"为什么在这"）

1. **为什么不直接写在 `startCopy` 里、`copyDirectoryContents` 调用之前？**
   空间闸门在 `copyDirectoryContents` 内部（`download_directory_migration.dart:4867`）。
   提前写就要 `ensureRoot`（建目录）+ 写标记，而闸门拒绝时目标里必须**连目录都没有** ——
   这是 MF-1，且 `test/download_migration_copy_space_and_retention_test.dart:550-571`
   已有断言。`beforeCopy` 的位置是**同时满足两条要求的唯一窗口**：
   闸门已过 → 目录已建 → 还没有任何内容条目。
   新增用例 `空间闸门拒绝 ⇒ 目标里连目录都不建` 直接钉住这一点。
2. **为什么用 `hideRoot` 而不用 `applyRoot` 做复制期标记？**
   `applyRoot` 在「允许相册索引」打开时走 `showRoot`：**删标记 + `scanRoot`**，
   等于复制期主动把半成品送进相册。复制期的目标是"先隔离"，与用户最终偏好无关；
   最终偏好仍由复制后的 `applyRoot` 落（可见模式会在那时删标记并批量通知）。
   这比"提前 `applyRoot`"更严格，且不改终态语义。
3. **为什么失败要撤标记？**
   旧实现复制全挂也照样 `applyRoot`：目标里只有一个 `.nomedia`、内容为空，
   调用方看到 `failures` 时会提示"未完成"，但目录已被伪装成"已隔离的下载根" —— 假完成。
   现规则：**只要这轮不是干净完成，就把我们写的那份撤掉**。
4. **为什么不误删用户原有的标记？**
   `markerPreexisting = isHidden(targetPath)` 在写之前记录；回滚只在
   `markerWritten == true`（我们新建的）时执行。目标根原本就带 `.nomedia` 时保持原样。
5. **为什么回滚用新方法而不是 `showRoot`？**
   `showRoot` 删完标记会 `scanRoot`（`:234`），正好与"回滚"相反 —— 会把半成品
   主动索引进相册。`removeRootMarker` 只删文件、不通知 MediaStore。
6. **成功时为什么标记一定在？**
   复制期已写；复制后 `applyRoot` 在默认（隐藏）模式下是幂等 `hideRoot`。
   可见模式会按用户偏好删除 —— 与 `start()` 的终态语义一致。

### 2.4 既有缺陷（顺带修掉）

改造前：`startCopy` 在 `copyDirectoryContents` 返回后**无条件**写标记。
`result.failures` 全非空时照样写 → 「只有 `.nomedia`、内容为空」。
本轮的回滚用例在改前是**红**（`Expected: false / Actual: <true>`），改后绿。

---

## 三、修复 2 · Pixiv 下载根迁移

### 3.1 改在哪

| 文件 | 位置 | 改了什么 |
|---|---|---|
| `pixiv_library_locations.dart` | `:376` | 复制前把 `.nomedia` 写进 **staging**（`temp`）根 |
| `pixiv_library_locations.dart` | `:408` | 发布 rename 之后、`stage('published')` 之前撤掉复制期标记 |
| `pixiv_library_locations.dart` | `:369` | 复制段预检改用 `_matchesSnapshotAllowingRootMarker` |
| `pixiv_library_locations.dart` | `:505-519` / `:526-545` | `_writeStagingMarker` / `_removeStagingMarker` |
| `pixiv_library_locations.dart` | `:552-564` | `_matchesSnapshotAllowingRootMarker` |

### 3.2 为什么不能"提前写进 `to`"（两条硬约束，照旧成立）

1. `snapshotOf` 会把 `.nomedia` 算进 `files`：`copy` 段
   `matchesSnapshot(to, snapshot)` 会判「迁移目标内容冲突」；
2. `cleaning` 段的 `matchesSnapshot` 会判「迁移目标已变化或缺失」，源已发布却停住。

所以标记只能写进 **staging**（与 `to` 同父目录，MediaScanner 一样会扫它），
发布 rename 后它变成 `to/.nomedia`，必须在进入 `cleaning` **之前**撤掉；
最终标记仍由 `cleaned` 段的 `applyRoot(to)` 落（`:457-472` 原逻辑未动）。

### 3.3 判断依据

1. **写进 staging 而不是 `to`**：staging 就是"未来的目标目录"（rename 后原地变成 `to`），
   在它根上写标记，既不进快照、也不会让 `copySnapshot` 的写入判等失败
   （`snapshotMatches` 只比 `written`，不比目录里多出来的文件）。
2. **快照自带 `.nomedia` 时不删**：源根若上次迁移后已带标记，`snapshotOf(from)` 会把它
   当**内容**，`cleaning` 的 `matchesSnapshot` 期望它在 `to` 里。`_removeStagingMarker`
   先看快照里有没有，有就**原样保留**（新增用例覆盖）。
3. **补一个崩溃窗口的判据**：rename 成功、`stage('published')` 还没写盘时被杀，
   journal 停在 `copy` 而 `to` 里多一个 `.nomedia`。旧判据会直接抛
   「迁移目标内容冲突」。`_matchesSnapshotAllowingRootMarker` 只在**根级**剔除
   `.nomedia` 后再走原来的 `snapshotMatches`（文件集 / size / sha256 / 目录集全部保留），
   让这条半状态能续跑到 `published`。新增用例覆盖。
4. **为什么标记写在 `copySnapshot` 之前而不是 `stage('copy')` 之前**：
   `stage('copy')` 之前还没做「目标已完整 → 跳过复制」的判断，也不该为一次可能
   直接发布的续跑建 staging 目录。写在 `copySnapshot` 紧前面，才是"第一个文件之前"。

---

## 四、不变量核对

| # | 不变量 | 结果 | 证据 |
|---|---|---|---|
| 1 | 迁移成功后目标最终有 `.nomedia` | ✅ | 下载：成功路径仍走 `applyRoot`；新增用例断言终态存在。Pixiv：`cleaned` 段 `applyRoot` 未动，用例断言终态存在 |
| 2 | 复制失败时不留下半成品标记 | ✅ | 下载：三条路径回滚（用例 2/3/4）。Pixiv：复制失败时 staging 标记**保留**（staging 是半成品目录，保留才不被扫），发布成功才撤 |
| 3 | 重复迁移不重复写 | ✅ | `hideRoot`/`_writeStagingMarker` 都是 `exists → 跳过`；用例把 mtime 拨回 2000 年后断言未被刷新 |
| 4 | `start()` 一个字不动 | ✅ | `git diff` 不含 `start()`（`:718` 起）函数体内的任何一行 |

> 说明：不变量 1 指**默认隐藏模式**（`download_root_media_visible = false`）。
> 用户显式允许相册索引时，成功后的 `applyRoot` 会删标记并批量通知 —— 与 `start()` 同语义。

---

## 五、红 → 绿（真实输出）

### 5.1 红（改前，HEAD 逻辑）

命令：

```powershell
flutter test test/download_migration_nomedia_timing_test.dart --concurrency=1 --reporter expanded
```

```
00:00 +0 -1: ... 第一个文件复制完成时目标根已有 .nomedia（中间态取样） [E]
  Expected: contains 'marker=true'
    Actual: 'running=true phase=copying completed=1 marker=false files=comicA/001.jpg'
  复制期间目标根裸奔（.nomedia 写晚了）：running=true phase=copying completed=1 marker=false files=comicA/001.jpg

00:00 +0 -2: ... 复制全部失败 ⇒ 不残留 .nomedia ... [E]
  Expected: false
    Actual: <true>
  复制没完成却留下标记 = 假完成（旧实现的既有缺陷）

00:00 +0 -3: ... 被停止 ⇒ 撤掉复制前写入的 .nomedia [E]
  Expected: false
    Actual: <true>
  停止不是完成：不能留下半成品标记

00:00 +0 -4: ... 复制中途抛异常 ⇒ 撤掉标记 ... [E]
  Expected: contains 'marker=true'
    Actual: 'running=true phase=copying completed=1 marker=false files=comicA/001.jpg'

00:00 +1 -4: Some tests failed.
```

**中间态取样怎么保证不是假绿**：

- 取样发生在 `DownloadMigrationController` 的监听回调里，**只收**
  `isRunning == true && phase == copying && completed > 0` 的帧；
- 断言串里原样带上 `running=true` / `phase=copying` / `completed=1`，并同时打印
  当时 `filesUnder(to)`（红的时候只有 `comicA/001.jpg`，连标记都没有）；
- 终态在 `finally` 里把 `_progress` 置空、`_running=false`，这些帧被过滤掉 ——
  不会用"复制后补写的标记"冒充中间态。

Pixiv（改前）：

```
00:04 +13 -1: 复制期间 staging 根已有 .nomedia；发布后撤掉，终态由 cleaned 落 [E]
  Expected: contains 'marker=true'
    Actual: 'entry=download.db staged=1 marker=false'
     Which: does not contain 'marker=true'
  复制期间 staging 裸奔：entry=download.db staged=1 marker=false
```

> 取证时该文件还有一条 `074 P2` 时序抖动（相邻用例的合并定时器窗口），与本修复无关；
> 新用例移到文件末尾后 `074 P2` 稳定通过（见下）。

### 5.2 绿（改后）

下载侧：

```
00:00 +0: ... 第一个文件复制完成时目标根已有 .nomedia（中间态取样）
00:00 +1: ... 复制全部失败 ⇒ 不残留 .nomedia（不留"只有标记、内容为空"的假完成）
00:00 +2: ... 被停止 ⇒ 撤掉复制前写入的 .nomedia
00:00 +3: ... 复制中途抛异常 ⇒ 撤掉标记（标记先写、异常后回滚）
00:00 +4: ... 重复复制不重复写：已有标记不被重写
00:00 +5: ... 空间闸门拒绝 ⇒ 目标里连目录都不建（标记不能在闸门之前写）
00:00 +6: All tests passed!
```

Pixiv 侧（该文件 26 条全绿，新增 3 条）：

```
+23: 复制期间 staging 根已有 .nomedia；发布后撤掉，终态由 cleaned 落
+24: 源根自带 .nomedia ⇒ 复制期标记不会删掉内容标记
+25: 发布 rename 后被杀的半状态（to 完整 + .nomedia）能续跑
+26: All tests passed!
```

---

## 六、回滚用例（逐条对应实现）

| 用例 | 触发方式 | 断言 | 改前 |
|---|---|---|---|
| 复制全部失败 | `debugMigrationEntryFails = (name) => name == 'comic'` | `failures` 非空；`to/.nomedia` **不存在**；目标为空 | 🔴（旧代码照样写） |
| 被停止 | 第一个文件落地后 `controller.requestStop()` | `stopped == true`；`to/.nomedia` 不存在 | 🔴（旧代码无条件写） |
| 中途抛异常 | 第二个条目"源消失"→ 统计文件数时抛 `FileSystemException` | 中间态取样确实有标记；结束后标记不存在 | 🔴（中间态没有标记） |
| 重复复制 | 连跑两次 | 标记只一份，mtime 未被刷新 | 🟢（既有行为，回归守卫） |
| 闸门拒绝 | 源 10 MiB / 可用 5 MiB | 抛 `DownloadMigrationException`；目标目录都不存在 | 🟢（防回归，防"提前写"） |

Pixiv 侧的回滚语义不同：**复制失败时 staging 标记保留**（staging 是半成品目录，
保留才能继续挡住 MediaScanner）；只有**发布成功**后才撤，之后由 `cleaned` 重落。

---

## 七、门禁结果

```powershell
flutter analyze
# 93 issues found. (ran in 9.4s)     ← 与基线 93 持平，零新增
```

```powershell
flutter test test/download_migration_copy_space_and_retention_test.dart `
  test/pixiv_root_recovery_test.dart `
  test/pixiv_migration_entry_flow_test.dart `
  test/pixiv_migration_dialog_test.dart `
  test/download_migration_nomedia_timing_test.dart --concurrency=1
# 00:16 +62: All tests passed!
```

按影响面追加（都直接调用 `copyDirectoryContents` / 覆盖 M2 全链路）：

```powershell
flutter test test/download_directory_migration_test.dart --concurrency=1
# 00:04 +89: All tests passed!

flutter test test/download_migration_diagnostics_test.dart test/download_migration_bytes_test.dart --concurrency=1
# 00:02 +35: All tests passed!
```

> `download_directory_migration_test.dart` 全绿，说明 `copyDirectoryContents` 新增的
> 可选参数对既有调用方零影响（默认 `null` = 改动前行为逐字一致）。

---

## 八、残余风险

1. **进程被强杀 / 断电时回滚不执行**：`.nomedia` 会留在目标根。下一次
   `startCopy` 会先 `isHidden` 再复制，成功后覆盖回正常终态；失败则保持"原有标记"
   不删。若用户**再也不点**复制，目标里可能是"标记 + 半份副本"（相册看不到它，
   属于偏安全的一侧），但需要手工清理。
2. **"部分失败"也回滚**：只要 `failures` 非空或 `stopped`，标记就撤 ——
   已成功复制的那部分内容会重新暴露给 MediaScanner。这是本轮明确要求的
   「失败 / 停止不留半成品标记」的代价；如果产品更希望"部分完成也先隐藏"，
   需要把判据从 `failures.isNotEmpty` 改成"一个条目都没成功"。
   注意：**目标根原本就有标记**时回滚不删（不替用户改已有状态），
   所以该场景下"失败后无标记"不绝对成立。
3. **Pixiv 的 `cleaning` 段没有标记保护**：发布后到 `cleaned` 之间要跑一遍
   `matchesSnapshot(to)`（全量 hash）+ `removeSnapshot(from)`。这段时间
   `to` 没有 `.nomedia`（必须撤，否则撞第二条硬约束）。本轮没有改
   `matchesSnapshot` 的语义，所以无法把标记留到这一段。
4. **可见模式**：复制期一律隐藏；成功后的 `applyRoot` 会删标记并 `scanRoot`
   （最多 500 条）。这是用户显式选择，不是本轮引入的。
5. **`hideRoot` 失败只降级**：权限/只读导致标记写不进去时，复制照跑，
   只留一条 warning —— 与 `DownloadMediaVisibility` 既有策略一致，不阻断迁移。
6. **未做真机验证**：本轮只跑 `flutter test`。`.nomedia` 对 Android 10 / MIUI
   新建子目录是否 100% 拦截，仍沿用原注释的假设（与 `docs/迁移交接/15-分析-媒体扫描器未启用.md`
   的 U5 相同），没有新增平台层证据。

---

## 九、复现命令（红/绿都可用）

```powershell
cd D:\Flutter_Projucts\PicaComic\PicaKeep

# 下载侧（6 条）
flutter test test/download_migration_nomedia_timing_test.dart --concurrency=1 --reporter expanded

# Pixiv 侧（26 条）
flutter test test/pixiv_root_recovery_test.dart --concurrency=1 --reporter expanded

# 门禁
flutter analyze
flutter test test/download_migration_copy_space_and_retention_test.dart `
  test/pixiv_root_recovery_test.dart `
  test/pixiv_migration_entry_flow_test.dart `
  test/pixiv_migration_dialog_test.dart `
  test/download_migration_nomedia_timing_test.dart --concurrency=1
```

本轮**没有** `git add` / `git commit`；改动全部留在工作区。
