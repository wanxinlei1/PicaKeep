状态: 已完成
类型: 诊断
# 分析 · TwinTrack 的特别处理对照

- 创建时间: 2026-11-02
- 来源/作者: 跨项目对照代理（**只读**：未改两个项目的任何代码、未构建、未提交、未跑真机）
- 对照对象: `D:\Flutter_Projucts\TwinTrack`（HEAD 工作区）↔ `D:\Flutter_Projucts\PicaComic\PicaKeep`（HEAD 工作区，含 `17:52` 之后的 `_FastCopyQueue`）
- 设备口径: 主力机 22127RK46C / Android 14 / `/dev/fuse`；数据集 5,773 文件 / 1,519,955,557 B
- 前置报告: `00-全景.md`、`11-分析-复制迁移实测史料.md`、`16-分析-可迁移优化方向.md`、`40-测量-真机基线-修复前.md`、`18-分析-目录分布与worker落点.md`、`TwinTrack/docs/架构/transfer.md`、`TwinTrack/docs/计划/round-01/{35,36,62}`

---

## 结论（先看 4 条）

1. **按当前的 PicaKeep 代码，逐文件系统调用序列与 TwinTrack 的差别只剩 1 次 `fstat`。**
   PicaKeep 每文件 = 开源 + 建目标 + ceil(n/512K) 次 `readInto` + ceil(n/128K) 次 `writeFrom` + **2 次 fstat**（源句柄 1 次、目标句柄 1 次）+ 2 次 close（`copy_kernel.dart:292/330/360/382/418/442/458/464`）。
   TwinTrack 每文件 = 建目标 + 开源 + 同样次数的读/写 + **1 次 fstat** + 2 次 close（`copy_worker.dart:328/350/358/372/424/412/434`）。
   PicaKeep 多出的那 1 次是 `detectSourceGrowth` 的源句柄 fstat（`migration_fast_copy.dart:950`）——TwinTrack **没有**源增长复核。按本机实测单价 0.25 ms/次（`40-测量` §组 2 表）折 **0.36 s 墙钟**。

2. **「4–5 秒落在 create 之外」这个判断的算术前提不成立。** 它用的是 `13.5 ms × 5,775 = 78 s`，而 TwinTrack
   **自己的探针**给出 `copyData_ms = 51,842 ms（4 worker 累加）`（`TwinTrack/docs/计划/round-01/36-验收…:24`），
   即**含建目标在内的整个每文件体只有 8.98 ms**。若 create 真是 13.5 ms，`copyData` 至少要 78 s。
   更硬的判据：TwinTrack 那次 `run_ms = 18,761`（同 `:24`）**比 `19.5 s` 的 create 下限还小**——13.5 ms 在这两次真实迁移里一定不成立。
   ⇒ **13.5 ms 是「台架 + 全新空目录 + pthread 齐步起跑」条件下的上限常数**（`40-测量` §0.1/§0.2），不是真实迁移的单价。

3. **把各项按实测单价折成秒，PicaKeep 的「create 之外」不是慢 4.3 s，而是快约 5–6 s**（下表 §C.1）。
   唯一量级够得上 4 s 的项，只有 **create 单价本身**（反推：PicaKeep ≈13.4 ms/次，TwinTrack ≈5.0 ms/次），
   而它是**设备状态变量**（`openOut` 实测在 3.61 ↔ 35.90 ms 之间漂，见 `TwinTrack/docs/测量-2x2矩阵定位.md:176-186`），不是代码差异。

4. **因此本报告的诚实结论是：没有找到能解释 4–5 s 的「PicaKeep 缺失的特别处理」；两条链路在 syscall 层已经等价，且 PicaKeep 的循环开销更低。**
   仍然活着的候选只有两条，且都不是「TwinTrack 有、PicaKeep 没有」的优化，而是**环境/测量**层面的：
   PicaKeep 走**后台 isolate**（TwinTrack 在主 isolate）、以及 **create 单价所处的状态窗口不同**。
   （另有一条**只在「迁移」模式成立**的隐藏成本：删源前的全局 `/system/bin/sync`，见 §C.3。）

---

## A. 逐操作对照表

### A.1 单文件生命周期（生产默认配置）

「每文件」= 5,773 次里每次都会执行；「worker」= 该调用发生在 4 条并发 `async` 链之一上（两条链路都是**单 isolate 内 4 条协程**，不是 4 个 OS 线程）。

| # | 步骤 | TwinTrack | PicaKeep | 差异 |
|---|---|---|---|---|
| 0 | 取任务 | 共享 `Queue.removeFirst()`（`transfer_engine.dart:374-376`、`:389`）；**无排序**，目录先、文件按 DFS | 共享 `_FastCopyQueue.take()`（`migration_fast_copy_queue.dart:24-42`）；**按父目录轮转，优先挑 `active==0` 的目录**；文件按 rel 字典序（`migration_fast_copy.dart:574`） | 落点策略相反（已由 18 号证伪其收益，见 §交叉验证） |
| 1 | 建父目录 | `_mkdirCache.ensure(parentDir)`（`transfer_engine.dart:446`）→ 命中缓存 0 syscall；127 次真实 mkdir 共 624 ms | **worker 内零 mkdir**：复制前一次性预建（`migration_fast_copy.dart:835-850`，mkdir=236 ms） | 都≈0/文件；TwinTrack 残留 0.11 ms/文件 |
| 2 | 打开源 | `openBlockReader` → `File(path).open(FileMode.read)`（`local_file_source.dart:263-269`） | `source.open()`（`copy_kernel.dart:292`） | **等价**。唯一区别是**次序**：TwinTrack 先建目标再开源（`:328` 先于 `:350`），PicaKeep 先开源再建目标（`:292` 先于 `:330`） |
| 3 | 创建目标 | `openRandomWrite` → `File(path).open(FileMode.write)`（`local_file_source.dart:287-292`） | `File(targetPath).open(FileMode.write)`（`copy_kernel.dart:330`） | **逐字等价**（同一个 dart:io 调用、同样的 O_CREAT\|O_TRUNC）。这是最贵的一项，也是两者唯一量级够大的差（见 §B1） |
| 4 | **预分配** | `preallocate && size ≥ 1 MiB` → `truncate(size)` + `setPosition(0)`（`copy_worker.dart:331-337`；阈值 `transfer_config.dart:115`） | **关**（`preallocate: false`，`migration_fast_copy.dart:951`）；内核分支存在但走不到（`copy_kernel.dart:338-344`） | 数据集 **478 个文件 ≥1 MiB**（`36-验收:58`「两个阈值命中同一批 478 个文件」+「256 KiB–1 MiB 区间文件数为 0」）⇒ TwinTrack 多付 478 次 truncate+seek，PicaKeep 0 次。**这条方向对 PicaKeep 有利**，见 §B1 |
| 5 | 读 | `reader.read(min(512 KiB, remaining))`（`copy_worker.dart:358`）→ **每次返回新 Uint8List** | `input.readInto(buffer, 0, maxRead)`（`copy_kernel.dart:360`）→ **每 worker 复用一个 512 KiB buffer**（`migration_fast_copy.dart:915-917`） | 块大小同为 512 KiB（`transfer_config.dart:11` / `copy_kernel.dart:31`）。PicaKeep 无分配；TwinTrack 6,915 次 × 512 KiB ≈ 3.5 GB 分配/拷贝。**PicaKeep 更省** |
| 6 | 读上限 | 只读到 `remaining==0`，**无 EOF 读**（`copy_worker.dart:353`） | `readToEof:false` → 只读到 `knownSize`，**无 EOF 读**（`migration_fast_copy.dart:949`） | **已拉平**。旧版每文件多 1 次 read（`40-测量` 的 12,688 = 5,773×2 + 1,142 可证），现已删掉 |
| 7 | 写 | `writeFrom(chunk, off, off+n)`，n ≤ 128 KiB（`copy_worker.dart:367-376`） | `writeFrom(chunk, off, off+n)`，n ≤ 128 KiB（`copy_kernel.dart:377-392`） | **逐字等价**（`writeChunkBytes=128 KiB`，`transfer_config.dart:18`） |
| 8 | 源复核 | **无** | `input.length()`（`copy_kernel.dart:418`），`detectSourceGrowth` | PicaKeep 多 1 次 fstat / 文件 = 0.25 ms（`40-测量` 组 2） ⇒ **+0.36 s 墙钟**。这是 PicaKeep 唯一的净增 syscall |
| 9 | 校验 | `output.length()`（`copy_worker.dart:424`）= fstat 写句柄，close 前 | `out.length()`（`copy_kernel.dart:442`），close 前 | 等价（TwinTrack `verify_ms` 1,777 ms ÷ 5,775 = **0.31 ms**；PicaKeep 0.25 ms） |
| 10 | 关闭 | 先 close 源（`:410-416` finally），再 close 目标（`:433-437`） | 先 close 目标（`:458`），再 close 源（`:464`） | 等价（各 2 次）。次序差异无 syscall 意义 |
| 11 | 发布 | `_publish`：`workPath == targetPath` 且 C0 开 → **直接返回，0 syscall**（`copy_worker.dart:515`） | **无发布步骤**（直接写最终名） | 等价（都 0） |
| 12 | mtime | `skipMtime=true`（`transfer_config.dart:183-186`）→ `_applyModified` 立即 return（`:539`） | 不写 mtime | 等价 |
| 13 | 媒体通知 | `_publishedFiles.add(path)`（`transfer_engine.dart:554-558`），末尾批量 | 一次性 `applyRoot`，在复制循环外 | 等价（都不在每文件热路径上） |
| 14 | 计数/记账 | `task.setCurrentName` + `markDone` + `accountDelta` 闭包 + `retryCopyAfterMkdirLoss`（`:443/451-460/477-483/499`） | `doneFiles++ / doneBytes+= / doneByEntry[top]++ / 一次时间片判定`（`migration_fast_copy.dart:989-1000`） | **TwinTrack 更重**：本报告反推其「非 syscall 的节点开销」≈3.1 ms/文件（§C.1），PicaKeep ≈0.05 ms |

### A.2 每文件净差异（只列不同项）

| 项 | TwinTrack | PicaKeep | 折墙钟（×5,773÷4） |
|---|---:|---:|---:|
| 源句柄 fstat | 0 次 | 1 次 × 0.25 ms | **+0.36 s**（PicaKeep 付） |
| prealloc（truncate+seek） | 478 次 × ~1.2 ms | 0 | −0.14 s（PicaKeep 省） |
| mkdir | 0.11 ms | 0 | −0.16 s（PicaKeep 省） |
| read 返回新 buffer | 6,915 次分配 | 4 次分配 | −0.1 s 量级（PicaKeep 省，未单独测） |
| 节点记账/循环开销 | ~3.1 ms | ~0.05 ms | −4.4 s（PicaKeep 省，反推） |
| 建目标文件 | 同一 syscall | 同一 syscall | 0（**但单价随状态漂**，见 §B1） |

---

## B. 四个具体问题的回答

### B1. 预分配（truncate）到底有没有用？——**死路，两条独立理由**

**(a) 数据集决定了它只能覆盖 8.3% 的文件。**
`preallocateMinBytes = 1 MiB`（`transfer_config.dart:108-115`），而这份数据集里 **≥1 MiB 的只有 478 个**（`36-验收:58`
把 256 KiB 与 1 MiB 两个阈值都试过，结论是「命中同一批 478 个文件」且「256 KiB–1 MiB 区间文件数为 0」）。
即使 truncate 把这 478 个文件的后续写全部变成免费，上限也只在 478 个文件上兑现。
按 TwinTrack 文档自己的单价 `0.4–0.8 ms/ftruncate`（`TwinTrack/docs/计划/round-01/23-分析…:34`），
478 个文件的 truncate+seek 成本 ≈ 0.14 s 墙钟——**正负都进不了 4 秒的账**。

**(b) 两边的 A/B 都不支持「开着更快」，但证据都不硬（如实记录）。**
- **TwinTrack 侧**：它**没有**在真机上单独 A/B 过 preallocate。唯一相关的是 `23-分析…:263-268`「C5 · preallocate」，
  结论是「**不做**」——理由是阈值 1 MiB 之上本来就要分块，省下的只有两次请求；并明确写「去掉预分配会增大 FUSE 上的碎片/写放大，**可能反而更慢**」。所以 TwinTrack 是「按 MT 语义保留」，不是「测出来更快」。
- **PicaKeep 侧**：110 号 A/B 结论是「开着更慢（4,351/5,329 vs 4,016/4,339）」→ `kCopyPreallocateEnabled=0`（`Z-plan/新需求-主线-第二十轮/111-…:120`）。**如实说：这两组区间是重叠的**（4,351 vs 4,339），只有 5,329 那一轮越界；且它是 **sdcardfs（K30i）上的 App 内迁移**，不是 FUSE。
- **`TwinTrack/docs/测量-2x2矩阵定位.md` 的 C/D 格（prealloc 开）47.4 / 64.0 s 不能用来判死刑**：同一份文档 §变量控制表
  已注明那几格 `openOut` 是 26.1/35.9 ms（而 A 干净态是 3.61 ms），C/D 慢是状态差，不是 prealloc。该文档第 15-18 行自己写了「四个假设全部未命中」。

**(c) 「truncate 让后续 128 KiB 写不再触发块分配」这个假设，机制上不成立。**
ftruncate 只改 `i_size`，**不保证块已分配**（TwinTrack 自己的取证就写了这一条：`22-诊断-MT复制写路径逐指令.md:240`
「`ftruncate` 只改文件长度，**不保证块已分配**；它也不等于 `fallocate`」）。写仍然是每次 128 KiB 走一次 FUSE `write` 请求，
请求数一条不少（14,341 次不变）。要减少块分配只能用 `fallocate(2)`，而**两个项目都没有**（同文档 `:32`：MT 也没有 fallocate/sendfile/copy_file_range）。

**结论**：预分配是死路。它的预期量级是 **±0.2 s**，且方向略偏向 PicaKeep（少付 478 次 truncate）。

### B2. 读的路径差在哪？——**现在几乎不差，而且 PicaKeep 略优**

| 维度 | TwinTrack | PicaKeep |
|---|---|---|
| API | `RandomAccessFile.read(n)`（`copy_worker.dart:358`，经 `openBlockReader`，`local_file_source.dart:263`） | `RandomAccessFile.readInto(buf,0,n)`（`copy_kernel.dart:360`；`readIntoBuffer` 默认 true，`migration_fast_copy.dart:728`） |
| 块大小 | 512 KiB（`transfer_config.dart:11`） | 512 KiB（`copy_kernel.dart:31`） |
| buffer | **每次读新分配**（`read` 的语义） | **每 worker 复用一块**（`migration_fast_copy.dart:915-917`） |
| EOF 读 | 无（`remaining>0` 循环） | 无（`readToEof:false` + 只到 `knownSize`） |
| 源增长复核 | **无** | 有：读满 `knownSize` 后 `input.length()` 一次（`copy_kernel.dart:412-427`） |
| 读者所在 isolate | 主 isolate | 后台 isolate（`migration_fast_copy_isolate.dart:165`） |

**`readInto` vs `read` 的 Dart 内部差异**（写在 `copy_kernel.dart:276-280` 的注释里，本项目自己核过）：
异步 `readInto` 也要先分配 native reply，再拷进调用方 buffer；`read` 则直接返回新分配的 Uint8List。
所以 `readInto` 多一次 512 KiB memcpy，但**没有 GC 压力**；`read` 少一次拷贝，但每次 512 KiB 垃圾。
6,915 次读 × 512 KiB ≈ 3.5 GB 的分配/拷贝量，落在 27 s 里是 **0.1 s 量级**，不是 4 s。
两者都不是「直接 syscall 与流」的差别——**TwinTrack 的生产路径也不是 `openRead()` 流**：
`blockReadEnabled('prod')=true`（`transfer_config.dart:89-90`），流分支（`copy_worker.dart:378-400`）只在 `base/media` 等对照臂才走到。
（`TwinTrack/docs/测量-2x2矩阵定位.md:101-120` 专门撤回「TwinTrack 走 openRead 流」这个前提。）

**关于用户说的「读取也慢点」**：如果指的是**迁移里的读源**，上面的账说它已经不慢（甚至比 TwinTrack 少一次读、少一堆分配）。
如果指的是**浏览/阅读器打开图片**，那是另一条链路（`local_library*` / `image_loader`），本报告没有取证，**不能拿迁移读数外推**（见 §未确认 4）。

**刚改的 `readToEof:false + detectSourceGrowth:true` 值不值？** 值：
- 省的：每文件 1 次 read（旧版 12,688 次 read 里约 5,773 次是 EOF 读）→ 0.99 ms × 5,773 ÷ 4 ≈ **−1.4 s**；
- 付的：每文件 1 次源句柄 fstat → 0.25 ms × 5,773 ÷ 4 ≈ **+0.36 s**；
- 净 **−1.0 s 左右**，且安全阀更强（fstat 是权威长度，不受短读/缓冲影响，`copy_kernel.dart:179-191`）。
  TwinTrack 连这个安全阀都没有：源在扫描后变大时它**照旧按 knownSize 截断**并判成功（`copy_worker.dart:353` 循环 + `_verifyLength` 只比目标长度）。

### B3. worker 的落点——**已被 18 号证伪，本报告确认代码事实并撤销该候选**

代码事实（与 18 号一致）：
- TwinTrack：`Queue()..addAll(directories)..addAll(files)` + 共享 `removeFirst()`（`transfer_engine.dart:374-376, 386-394`），
  **没有任何按目录分组**；文件的入队顺序是 `_scanNode` 的 DFS（`transfer_engine.dart:242-252`）。
- PicaKeep：`_FastCopyQueue`（`migration_fast_copy_queue.dart:5-47`）按父目录建桶，`take()` 优先挑 `active==0` 的桶，
  `release()` 退账；`spreadDirectories` 默认 true（`migration_fast_copy.dart:732`），`workerCount>1` 时生效（`:855`）。
  ⇒ **PicaKeep 确实在跨目录，TwinTrack 确实在挤同目录，而慢的是跨目录那一方。**
  18 号的结论（PicaKeep 5.1% 同目录 / TwinTrack 94.0%，墙钟反着来）与代码一致，**该候选撤销**，
  本报告不再把「worker 落点」列为解释项（见 §交叉验证）。

### B4. 排序策略——**两边都没有按大小排序，前提需订正**

| | TwinTrack | PicaKeep |
|---|---|---|
| 排序 | **完全不排**：扫描即入队，目录在前、文件按 DFS 序（`transfer_engine.dart:374-376`） | `dirs.sort(深度↑, 路径↑)`；`files.sort((a,b)=>a.rel.compareTo(b.rel))`（`migration_fast_copy.dart:569-574`）——**按相对路径字典序升序，不是按大小** |
| 为什么 | 队列顺序对吞吐无影响（它靠 4 worker 并发，不靠调度） | 只为一个目的：同一目录的文件在队列里相邻，`_FastCopyQueue` 才好按目录分桶；**与大小无关** |

「按大小降序」在本仓库里存在，但**不在复制内核**：那是迁移入口预扫的 **LPT 排序**（`_scanAndOrderBySizeDescending`，
供条目级 worker 用），而 `migration_fast_copy.dart:300` 只拿它的 `sizes` 清单，`_composePlan` 随后**又按路径重排**。
PicaKeep 自己的 104 号 A/B 结论是「LPT 排序**无实测收益**」（`11-分析…:204` 第 7 条）。

⇒ 「大文件先跑能把 create 与 write 重叠」在两边的真实实现里**都不存在**；这条不能解释差距。
对进度的唯一影响：按路径序时进度是「一块一块跳」，按大小序时前段快、后段慢——两边都没做，故无差异。

---

## C. 候选清单（按预期量级排序）

### C.0 先把账算清：用实测单价折秒

单位一律「ms / 文件 / 每 worker」，折墙钟 = 值 × 5,773 ÷ 4。

| 项 | TwinTrack（`36-验收:24` 的 prod 轮：`run=18,761`） | PicaKeep（`40-测量` 组 2 的 40.2 s 轮，唯一有分项探针的一轮） | 出处 |
|---|---:|---:|---|
| 建目标 `openOut` | **≤8.98（含在 copyData 里）**，扣掉 open+read+write 后 ≈**5.0** | **21.4** | `36-验收:24` / `40-测量:140` |
| 开源 `openIn` | ~1.5（同上，含在 copyData） | 1.48 | `40-测量:141` |
| read | ~1.1 | 0.99 × 1.2 次 | `40-测量:142` |
| write | ~1.3 | 0.51 × 2.5 次 | `40-测量:143` |
| fstat（目标） | **0.31**（`verify_ms` 1,777÷5,775） | 0.25 | `36-验收:24` / `40-测量:144` |
| fstat（源） | **0** | 0（该轮还是旧 `readToEof`） | — |
| close×2 | 含在其它 | 0.50 × 2 = 0.99 | `40-测量:145` |
| mkdir | 0.11（624÷5,775） | 0 | `36-验收:24` |
| **非 syscall 的节点开销** | **≈3.1**（4,480 ms 未归因 ×4÷5,773，反推） | **≈0.05** | 见下 |
| 六项合计 | copyData 8.98 + verify 0.31 + mkdir 0.11 = **9.40** | **25.9**（六项 /5,773） | |
| 每文件每 worker 墙钟 | 19,090×4÷5,775 = **13.22** | 39,832×4÷5,733… = **27.6** | |

> **「非 syscall 节点开销」是怎么反推的**：TwinTrack 的 `run 18,761` 减去 `scan 721`、`mkdir/4=156`、`copyData/4=12,960`、`verify/4=444`
> 还剩 **4,480 ms**（占 run 的 24%），÷5,775×4 ≈ 3.1 ms/文件；而 PicaKeep 的 `workers 39,832` 与六项累加 ÷4 = 39,721
> **只差 111 ms**（`40-测量:133-135`）——它的 worker 循环几乎全在 syscall 里。这一项 TwinTrack 明显更贵（`markDone`/`setCurrentName`/`retryCopyAfterMkdirLoss`/`await` 都在里面）。

**把 PicaKeep 的读数折到 27.232 s 那一轮**（反推，误差 ±30%）：
18.87 ms/文件 = 5.49（非 create 实测项）+ `openOut` ⇒ **`openOut ≈ 13.4 ms`**。
对照 TwinTrack 的 `≤8.98`（且其中 open+read+write 还要占 3.9）⇒ **create 单价 13.4 vs ~5.0 ms**。
`(13.4−5.0) × 5,773 ÷ 4 = 12.1 s`，被 TwinTrack 更重的节点开销（`(3.1−0.05)×5,773÷4 = 4.4 s`）抵掉一部分，
净 ≈7.7 s；实测差 4.3 s。**在跨轮单价的误差带内，这是唯一能把差值撑满 4 秒的项。**

### C.1 候选 1 · create 单价所处的状态窗口不同（**量级 3–10 s；不是代码差异**）

- **机制**：`open(O_CREAT|O_TRUNC)` 的单价在 FUSE 上由 MediaProvider 的实时状态决定，实测在
  **3.61 ↔ 35.90 ms 间漂 10 倍**（`TwinTrack/docs/测量-2x2矩阵定位.md:176-186`：`openIn` 六次稳在 1.47–2.49，只有 `openOut` 漂）。
  22.9 s（TwinTrack，10-31）/ 27.232 s（PicaKeep，11-02）**不是同一时刻**，且 TwinTrack 自己背靠背两轮就打出 **22.9 / 27.7 s**（`40-测量:161-162`，极差 4.8 s）。
- **可验证的预测**：若这是主因，则①同一分钟内交替跑两边，差值应缩到 <1 s；②PicaKeep 单跑重复 4 轮，极差应 ≥2 s；
  ③`openOut` 探针读数会与墙钟同向变化，而 `openIn/read/write` 不动。
- **验证方法（只测不改）**：`tool/probe_main.dart` 台架连跑 4 轮（每轮全新空靶），读 `openOut=…/5773` 与 `outerWall`；
  同时用 `adb shell top -n 1 -b -o PID,NAME,%CPU` 采 MediaProvider。**同一台机、同一天、同一小时窗内**做。
  （TwinTrack 侧不用动：`36-验收` 已有 18.77/19.09/19.28 三轮。）
- **预期量级**：**3–10 s**。这是唯一能覆盖 4.3 s 的项。

### C.2 候选 2 · PicaKeep 的复制在**后台 isolate**，TwinTrack 在主 isolate（**量级 0–3 s，方向未知**）

- **机制**：PicaKeep `FastCopyExecutionMode.backgroundIsolate` 是默认（`migration_fast_copy.dart:745-749` → `:761-773` →
  `migration_fast_copy_isolate.dart:165`）；TwinTrack 全仓 `Isolate` 只用在**目录统计**（`summary_isolate.dart`），复制在主 isolate。
  差别的落点是 `dart:io` 的 IO 服务线程池与事件循环：两个 isolate 抢同一个池子，而主 isolate 还要跑 MediaProvider 通知回包、帧调度。
- **可验证的预测**：若 isolate 是成本，`currentIsolate` 模式应快 1–3 s；若它是收益（隔离 UI），则应更慢。
  **两个方向都可能，所以这条必须先测再谈。**
- **验证方法（只测不改生产代码）**：台架已留 seam——`FastCopyExecutionMode`（`migration_fast_copy.dart:29`）与
  `debugFastCopyExecutionModeOverride`（`migration_fast_copy.dart:33`）+ `tool/probe_main.dart`，两臂各 3 轮交替。**注意：`hasLocalSeams` 与
  `IOOverrides` 会自动把模式打回 `currentIsolate`（`:742-753`）**，所以台架里不要注入任何 seam。
- **预期量级**：**0–3 s**。

### C.3 候选 3 · 删源前的**全局 `/system/bin/sync`**（**只在「迁移」模式；1–5 s，日志里完全看不见**）

- **机制**：`download_directory_migration.dart:5179` `if (!await syncCopiedDataToDisk(force: fastCopyUsed))`，
  `force: true` 时**无视 fsync 开关**直接跑进程级 `sync`（`file_copy_progress.dart:614-654`，`:629` 执行 `/system/bin/sync`）。
  它被**刻意放在 `cleanupWatch` 之外**（`:5175-5176` 注释），所以 `耗时 … copy=… cleanup=…` 那行日志里**看不到它**，
  但它花的是真实墙钟。它 sync 的是**整机脏页**（含刚写完的 1.4 GiB），不是只 sync 目标目录（`11-分析…:222` 第 2 条已记这条未单独计时）。
  TwinTrack 不删源 ⇒ 从不 sync。
- **可验证的预测**：只在「设置 → 存储位置 → 迁移」模式出现；「复制到本应用」不该有（`copyDownloadEntries` 全程无 sync 调用，
  5629-5786 已核）。出现时，日志里「快速复制完成」行与「cleanup」首行之间应有 1–5 s 空档。
- **验证方法（只读）**：一次迁移抓 `adb logcat -v time -s DownloadMigration`，量两行时间戳差。
- **预期量级**：**0（复制模式）/ 1–5 s（迁移模式）**。
- ⚠️ **若 27.232 s 那次是「复制到本应用」，本条不成立**（本报告按题述假定是复制模式，故排在候选 3）。

### C.4 候选 4 · 多出来的那次源句柄 fstat（**0.36 s，已定量**）

- 机制与验证见 §A.2 / §B2。`copy_kernel.dart` 已有参数 `detectSourceGrowth`，台架传 `false` 即可 A/B（**台架改动，不动生产**）。
- 预期 **0.36 s**。**不足以解释 4 s，但它是有符号的、确定的、PicaKeep 独有的那一笔。**

### C.5 候选 5 · 两次读数不是同一个口径（**0.5–1.5 s**）

- PicaKeep 的 27.232 s 若含预扫（`scan=820 ms`，`40-测量:132`）与两个控制文件、未完成条目撤除循环（`download_directory_migration.dart:5699-5706`），
  而 TwinTrack 的 22.9 s 是**用户秒表 + UI 面板消失**口径（`36-验收:84` 自己就写了「我们的脚本口径更早，19.09 s 是偏乐观的下界，
  按 UI 口径可能 20–21 s」）——**两个 22.9 与 19.09 之间的 3.8 s 就是口径差**，同一份代码。
- 验证：PicaKeep 用日志时间戳重算；TwinTrack 已有两套口径的差可作标尺。
- 预期 **0.5–1.5 s**，但它会把任何跨项目比较**单向放大**。

---

## 与 18 号结论的交叉验证

**1. 「跨目录 / worker 落点」已排除，本报告确认并撤销该候选。**
代码侧证据与 18 号一致（TwinTrack `transfer_engine.dart:374-376` 无分组；PicaKeep `migration_fast_copy_queue.dart:24-42` 有分组且默认开）。
方向相反这件事本身是硬事实：**分组的一方慢 4.3 s**。本报告不再把它列进候选。
附带记录 18 号自己声明的边界：那 94.0% 是**代码复刻 + 模拟**，不是运行观测（`18-…:247-249`），而 `27.232 s` 那一版是否已含
`spreadDirectories` 也未核（`:250-253`）——不影响「分组不是差距原因」这个结论（因为分组只会更分散，不会更慢的机制已被 create 单价解释）。

**2. 「create 之外 4.3 s」这个分解不成立，因为它的 13.5 ms 常数本身不成立。**
- 反证一：TwinTrack 自己的 `copyData_ms = 51,842`（4 worker 累加，含建目标 + 开源 + 全部读写），
  ÷5,775 = **8.98 ms/文件**。create 若真是 13.5 ms，这一项不可能是 8.98。
- 反证二：`5,775 × 13.5 ÷ 4 = 19.49 s` > TwinTrack 的 `run_ms = 18,761`（**连 scan/mkdir/verify 都在里面**）。算术上不可能。
- 反证三：`createbench` 的条件是「**每次全新目录** + `pthread_barrier` 齐步 + 1,000 个文件让目录持续长大」（`40-测量:36-38`），
  这是**峰值条件**，不是迁移的稳态条件；同文档 `:55` 还记了 1 线程 9.6–13.6 ms 的漂移。
- 反证四：`openOut` 单次实测有 3.61–35.90 ms 的十档跨度（`测量-2x2矩阵定位:176-186`），把它当常数乘文件数必然产出假秒数。
⇒ **13.5 ms 只在「台架/冷靶/全新目录」条件下成立。真实迁移里 TwinTrack 付的是 ~5 ms，PicaKeep 那一轮反推 ~13.4 ms。
「78 s ÷ 4 = 19.5 s 的 create 下限」这个推算作废，由此得到的「create 之外 4.3 s」也作废。**

**3. 那么「create 之外」到底差多少？——按实测单价，PicaKeep 反而快约 5–6 s，不是慢 4.3 s。**

| 项 | TwinTrack | PicaKeep | Δ（正 = PicaKeep 更贵） | 折墙钟 |
|---|---:|---:|---:|---:|
| 源句柄 fstat | 0 | 0.25 | +0.25 | **+0.36 s** |
| read（含 EOF 读） | 1.10（1.0 次 × 1.1） | 1.19（1.2 次 × 0.99） | +0.09 | +0.13 s |
| write | 1.30 | 1.27 | −0.03 | −0.04 s |
| close ×2 | ~1.00 | 0.99 | −0.01 | −0.01 s |
| mkdir | 0.11 | 0 | −0.11 | **−0.16 s** |
| prealloc（478 个 ≥1 MiB） | 478×1.2÷5,775 = 0.10 | 0 | −0.10 | **−0.14 s** |
| 节点/循环开销 | 3.10 | 0.05 | −3.05 | **−4.40 s** |
| 开目标（create 单价） | ~5.0 | ~13.4 | **+8.4** | **+12.1 s** |
| **合计** | | | **+5.7** | **+7.7 s**（实测 4.3 s，误差带内） |

**读法（必须一起看）**：
- 若**只在「create 之外」比**，PicaKeep 是**快 4.3 s 左右**（−0.16 −0.14 −4.40 +0.36 +0.13 ≈ **−4.2 s**）。
  **也就是说：把 create 排除后，PicaKeep 不欠任何时间，反而有富余。**
- 全部差值的来源只能落在 create 单价（+12.1 s 量级），再被循环开销的富余抵掉一半 ⇒ 观测到 +4.3 s。
- **误差声明**：TwinTrack 那两列是从 `copyData` 总量反推的（它没有 `openOut` 分项探针），PicaKeep 的 27.232 s 也没有同轮分项。
  两组读数来自不同日、不同热态。所以上表是**量级证明**（`node` 与 `create` 一正一负，都是秒级），**不是可复现的秒数**。
- **凑不满 4.3 s 的部分如实说**：本报告**没有**找到任何一项「PicaKeep 独有的、create 之外的、秒级的」额外开销。
  剩下那部分只能归给 create 单价的状态差（C.1），而它**无法在不改代码、不同窗口重测的前提下证伪或确认**。

---

## D. 已排除（含依据）

| 假设 | 为什么排除 | 依据 |
|---|---|---|
| **跨目录 / worker 落点** | 方向相反：分组的一方慢 4.3 s；且 18 号已单独立案 | `migration_fast_copy_queue.dart:24-42`；`transfer_engine.dart:374-376`；`18-…:186-212` |
| **预分配（truncate）** | ①只覆盖 478 个文件；②PicaKeep 110 A/B「开着更慢」；③ftruncate 不分配块，写请求数不变；④TwinTrack 自己没做过真机 A/B，`23-分析` 的结论是「不做」 | `transfer_config.dart:108-115`；`copy_worker.dart:331-337`；`migration_fast_copy.dart:951`；`111-…:120`；`22-诊断…:240`；`23-分析…:263-268` |
| **排序策略（大小降序）** | **两边都不按大小排**：TwinTrack 完全不排，PicaKeep 按路径字典序；LPT 只在迁移入口、且 104 号实测无收益 | `transfer_engine.dart:374-376`；`migration_fast_copy.dart:569-574`；`11-分析…:204` |
| **EOF 多读一次** | 已修（`readToEof:false`），两边都是「读到 knownSize 就停」 | `migration_fast_copy.dart:949`；`copy_worker.dart:353` |
| **512 KiB 块 / 128 KiB 写切片** | 两边**完全相同**（写切片是 TwinTrack 的生产默认，不是 512 KiB 整写） | `transfer_config.dart:11,18`；`copy_kernel.dart:31,38`；`测量-2x2矩阵定位:111-120` |
| **进度回调** | 台架（`onProgress: (p){}` + 50 ms）25.798/27.511 s ≈ 生产（`progressIntervalMs:0`，每文件一帧）27.232 s ⇒ 5,773 帧与 544 帧的差 ≈ 噪声 | `tool/probe_main.dart:72,76`；`download_directory_migration.dart:5640`；`migration_fast_copy.dart:996-1000` |
| **mkdir / per-file rename / fsync / mtime / 媒体扫描** | PicaKeep 预建目录（比 TwinTrack 的 C6 缓存更彻底）、无 rename、fsync 关、不写 mtime、媒体扫描在循环外 | `migration_fast_copy.dart:835-850`；`copy_kernel.dart:429`；`40-测量` §7 表 |
| **PicaKeep 的「生产路径额外开销」** | 生产与台架同一波动带（25.798/27.511 vs 27.232） | 题述实测 + §C.5 |

---

## 未确认

1. **`27.232 s` 没有同轮分项探针。** 本报告对它的 `openOut ≈13.4 ms` 是**用 40.2 s 那一轮的单价反推**的，误差 ±30%。
   要定案必须让 27 s 那一版**开着 `PICA_FAST_PROBE=1` 跑一轮**（只读日志，不改代码）。
2. **`27.232 s` 的口径未核**：是「复制到本应用」的哪一段？含不含预扫（820 ms）与收尾？`18-…:250-253` 已指出这个数字不在任何文档里，
   而 `migration_fast_copy_queue.dart` 首次提交是 17:52——若该轮早于这个构建，跑的是旧的全局 `next++` 版本（不影响 §A 的结论，但影响落点统计）。
3. **TwinTrack 没有 `openOut` 分项探针**（只有 `copyData` 合计），所以「TwinTrack create ≈5.0 ms」是从 8.98 里扣出来的，不是直读。
   要直读必须给它加探针——**那是改它的代码，需要用户明确授权**，本报告没做。
4. **用户说「读取也慢点」没有归因。** 本报告只核了迁移链的读源（已拉平/略优）。若指的是浏览/阅读器加载图片，
   那是 `local_library*` / `image_loader*` 另一条链路，本报告未取证，**不能拿迁移读数外推**。
5. **后台 isolate 的方向未知**（C.2）。`dart:io` 的 IO 服务线程池与两个 isolate 的相互关系我没有在 Dart SDK 源码里取证，
   所以只把它列为「可测候选」，没有断言它会慢。
6. **C.3 的全局 `sync` 只在「迁移」模式成立**，且从未单独计时（`11-分析…:222`）；它的量级是从「1.4 GiB 脏页 + 整机脏页」推断的，不是实测。
7. **本报告没有跑任何真机命令**（含 `adb`）。所有数字都来自仓库内既有报告与代码。

---

## 附：行号核对表（2026-11-02 对当前工作区）

| 锚点 | 内容 |
|---|---|
| `PicaKeep/lib/foundation/copy_kernel.dart:292` | `final input = await source.open();` |
| `…/copy_kernel.dart:330` | `final out = await File(targetPath).open(mode: FileMode.write);` |
| `…/copy_kernel.dart:338-344` | 预分配分支（生产走不到） |
| `…/copy_kernel.dart:360` | `readInto(buffer, 0, maxRead)` |
| `…/copy_kernel.dart:382` | `out.writeFrom(chunk, offset, offset + n)` |
| `…/copy_kernel.dart:418` | `sourceLength = await input.length();`（detectSourceGrowth） |
| `…/copy_kernel.dart:442` | `handleLength = await out.length();`（fstat 写句柄） |
| `…/copy_kernel.dart:458/464` | close 目标 / close 源 |
| `PicaKeep/lib/foundation/migration_fast_copy.dart:949-951` | `readToEof:false` / `detectSourceGrowth:true` / `preallocate:false` |
| `…/migration_fast_copy.dart:915-917` | 每 worker 一块 512 KiB buffer |
| `…/migration_fast_copy.dart:569-574` | dirs 深度序 + files 路径字典序 |
| `…/migration_fast_copy.dart:732,855-857` | `spreadDirectories` 默认开、>1 worker 生效 |
| `…/migration_fast_copy.dart:745-749,761-773` | 默认 `backgroundIsolate` |
| `…/migration_fast_copy_isolate.dart:165` | `Isolate.spawn` |
| `PicaKeep/lib/foundation/download_directory_migration.dart:5179` | `syncCopiedDataToDisk(force: fastCopyUsed)`（迁移模式） |
| `…/download_directory_migration.dart:5640` | `progressIntervalMs: 0`（复制到本应用，每文件一帧） |
| `PicaKeep/lib/foundation/file_copy_progress.dart:614-654` | `syncCopiedDataToDisk` 实现（`:629` `/system/bin/sync`） |
| `TwinTrack/lib/features/transfer/application/copy_worker.dart:328/350` | 建目标 / 开源 |
| `…/copy_worker.dart:331-337` | 预分配 + `setPosition(0)` |
| `…/copy_worker.dart:358/372` | `read` / `writeFrom` 128 KiB 切片 |
| `…/copy_worker.dart:424/412/434` | fstat / close 源 / close 目标 |
| `…/copy_worker.dart:515` | C0 跳过 self-rename |
| `TwinTrack/lib/features/transfer/application/transfer_engine.dart:374-376,386-394` | 共享 FIFO 队列，无排序、无分组 |
| `…/transfer_engine.dart:446` | `_mkdirCache.ensure(parentDir)` |
| `TwinTrack/lib/features/transfer/domain/transfer_config.dart:11,18,115,211` | 512 KiB 读 / 128 KiB 写 / 1 MiB 预分配阈值 / `copyFastMinBytes=0` |
| `TwinTrack/docs/计划/round-01/36-验收-复制吞吐最终结论.md:24` | prod 轮 `run 18,761`、`copyData 51,842`、`mkdir 640`、`verify 1,777` |
| `TwinTrack/docs/测量-2x2矩阵定位.md:176-186` | `openOut` 3.61↔35.90 ms，`openIn` 稳定 |
| `PicaKeep/docs/迁移交接/40-测量-真机基线-修复前.md:133-145` | 六项分项与单价（21.4/1.48/0.99/0.51/0.25/0.50） |
