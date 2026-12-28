package shiki.picakeep

import android.content.Context
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * 080 P2-3：迁移/下载根的媒体扫描通道（`shiki.picakeep/migration_media`）。
 *
 * 只做两件事，**都允许失败**：
 * 1. `scanFiles`：用户开启"允许系统相册索引下载内容"后，删掉 `.nomedia` 并批量
 *    通知 MediaStore 重新索引新根（`.nomedia` 只挡后续扫描，已索引的旧记录不会
 *    自己消失）；
 * 2. `forgetPaths`：旧根被删除后，通知 MediaStore 忘掉它的残留记录。
 *
 * ## 为什么单独一个通道
 *
 * `MigrationRuntime`（通知）与 `DownloadRuntime` 是两套状态机，都不该被"扫描相册"
 * 这种一次性动作污染；这里也**不注册 Service/Receiver**，不需要 Manifest 权限。
 *
 * ## 静默降级
 *
 * 任何异常（通道不存在、权限不足、Android 14 的扫描限制）都只返回 0，绝不
 * 让 Dart 侧的迁移流程失败。Dart 侧同样是 try/catch 兜住（080 R9/R12）。
 */
object MigrationMediaScanner {
    const val CHANNEL = "shiki.picakeep/migration_media"

    /** `scanFiles` 的兜底超时：个别路径 MediaScanner 可能不回调，避免 Dart 侧挂死。 */
    private const val SCAN_TIMEOUT_MS = 5_000L

    /** `_id IN (...)` 每批绑定的参数个数：远低于 SQLite 的 999 上限，留足余量。 */
    private const val DELETE_BATCH_SIZE = 500

    private val mainHandler = Handler(Looper.getMainLooper())

    /** `forgetPaths` 要走后台：contentResolver.delete 在主线程是 IO 违规。 */
    private var worker = Executors.newSingleThreadExecutor()

    private var channel: MethodChannel? = null

    fun connect(context: Context, messenger: BinaryMessenger) {
        // 080 复查 should 2：`disconnect()` 会 shutdown 线程池；引擎重建时这里
        // 必须换一个新的，否则 `forgetPaths` 会抛 RejectedExecutionException。
        if (worker.isShutdown) {
            worker = Executors.newSingleThreadExecutor()
        }
        val appContext = context.applicationContext
        channel = MethodChannel(messenger, CHANNEL).also { bridge ->
            bridge.setMethodCallHandler { call, result ->
                val paths = call.argument<List<String>>("paths").orEmpty()
                when (call.method) {
                    "scanFiles" -> scanFiles(appContext, paths, result)
                    "forgetPaths" -> forgetPaths(appContext, paths, result)
                    else -> result.notImplemented()
                }
            }
        }
    }

    fun disconnect() {
        channel?.setMethodCallHandler(null)
        channel = null
        // 080 复查 should 2：Activity 销毁时释放线程池，避免线程泄漏。
        worker.shutdown()
    }

    private fun scanFiles(
        context: Context,
        paths: List<String>,
        result: MethodChannel.Result,
    ) {
        if (paths.isEmpty()) {
            result.success(0)
            return
        }
        // 结果只能成功一次：正常回调与超时兜底会竞争。
        val done = AtomicBoolean(false)
        val completed = AtomicInteger(0)
        val finish: (Int) -> Unit = { count ->
            if (done.compareAndSet(false, true)) {
                mainHandler.post { result.success(count) }
            }
        }
        try {
            MediaScannerConnection.scanFile(
                context,
                paths.toTypedArray(),
                null,
            ) { _, _ ->
                if (completed.incrementAndGet() >= paths.size) {
                    finish(completed.get())
                }
            }
            mainHandler.postDelayed({ finish(completed.get()) }, SCAN_TIMEOUT_MS)
        } catch (_: Throwable) {
            finish(0)
        }
    }

    /**
     * 删掉 [paths] 下**物理文件已经不存在**的 MediaStore 残留行。
     *
     * 088 收官修复：旧实现直接 `contentResolver.delete(selection)` 一把删。
     * 删一行 MediaStore 记录在共享存储上**可能连文件一起删**，而 Dart 侧调用
     * 时机一旦搞错（例如迁移前对刚 seed 完的目标根调），丢的就是 `download.db`
     * 或刚复制好的条目。所以这里不再"按条件删"，而是：
     * 1. query 出匹配行的 `_id` / `_data`；
     * 2. 逐条 `File(_data).exists()`，**只有文件确实不在**的行才保留；
     * 3. 最后按 `_id IN (...)` 批量删。
     *
     * 即使 Dart 侧误调，这里也只可能清掉"文件已经没了"的孤儿行，碰不到真实
     * 文件 —— 这是本通道唯一的安全边界，不能靠调用方自觉。
     */
    private fun forgetPaths(
        context: Context,
        paths: List<String>,
        result: MethodChannel.Result,
    ) {
        if (paths.isEmpty()) {
            result.success(0)
            return
        }
        worker.execute {
            var removed = 0
            for (path in paths) {
                try {
                    // 080 复查 must-fix 3：**不再要求目录已不存在** —— 迁移只删源
                    // 条目、源根目录本身永远保留，那个 gate 会让这里永不执行。
                    // 安全边界改为"只查 owner_package_name 是本包 + DATA 前缀匹配"，
                    // 真正的删除条件由下面的 exists() 过滤决定。
                    val selection: String
                    val args: Array<String>
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        // 用字面列名而不是 `MediaStore.MediaColumns.OWNER_PACKAGE_NAME`：
                        // 后者是 Q 才有的常量，本文件本轮无法编译验证，字面量零风险。
                        selection = "${MediaStore.MediaColumns.DATA} LIKE ? ESCAPE '\\' " +
                            "AND owner_package_name = ?"
                        args = arrayOf("${escapeLike(path)}/%", context.packageName)
                    } else {
                        selection = "${MediaStore.MediaColumns.DATA} LIKE ? ESCAPE '\\'"
                        args = arrayOf("${escapeLike(path)}/%")
                    }
                    val projection = arrayOf(
                        MediaStore.MediaColumns._ID,
                        MediaStore.MediaColumns.DATA,
                    )
                    val staleIds = mutableListOf<String>()
                    context.contentResolver.query(
                        MediaStore.Files.getContentUri("external"),
                        projection,
                        selection,
                        args,
                        null,
                    )?.use { cursor ->
                        val idColumn =
                            cursor.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                        val dataColumn =
                            cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.DATA)
                        while (cursor.moveToNext()) {
                            val data = cursor.getString(dataColumn)
                            // 拿不到路径就没法证明文件不在 —— 宁可留着这行。
                            if (data.isNullOrEmpty()) continue
                            if (File(data).exists()) continue
                            cursor.getString(idColumn)?.let { staleIds.add(it) }
                        }
                    }
                    removed += deleteByIds(context, staleIds)
                } catch (_: Throwable) {
                    // 权限/Android 14 限制：静默降级，不阻断迁移。
                }
            }
            mainHandler.post { result.success(removed) }
        }
    }

    /**
     * 按 `_id IN (...)` 批量删行，返回实际删除数。
     *
     * 分批是因为 SQLite 的绑定参数上限（旧版本 999）会让一次性 IN 列表在
     * 几万条下载记录上直接抛；单批失败只丢这一批，不影响其他批。
     */
    private fun deleteByIds(context: Context, ids: List<String>): Int {
        if (ids.isEmpty()) return 0
        var deleted = 0
        for (chunk in ids.chunked(DELETE_BATCH_SIZE)) {
            try {
                val placeholders = chunk.joinToString(",") { "?" }
                val selection = "${MediaStore.MediaColumns._ID} IN ($placeholders)"
                deleted += context.contentResolver.delete(
                    MediaStore.Files.getContentUri("external"),
                    selection,
                    chunk.toTypedArray(),
                )
            } catch (_: Throwable) {
                // 单批失败静默跳过：剩余批次继续，绝不让整次调用失败。
            }
        }
        return deleted
    }

    /**
     * 080 复查 should 2：路径里的 `%` / `_` 是 LIKE 通配符，作品名里完全可能出现
     * （`100%_原稿`）。不转义会把同前缀的**别的目录**也删掉 —— 必须转义 + `ESCAPE`。
     */
    private fun escapeLike(value: String): String = value
        .replace("\\", "\\\\")
        .replace("%", "\\%")
        .replace("_", "\\_")
}
