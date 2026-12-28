package shiki.picakeep.magnet

import android.app.Application
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.libtorrent4j.SessionManager
import org.libtorrent4j.SessionParams
import org.libtorrent4j.SettingsPack
import org.libtorrent4j.Sha1Hash
import org.libtorrent4j.TorrentFlags
import org.libtorrent4j.TorrentHandle
import org.libtorrent4j.TorrentInfo
import org.libtorrent4j.TorrentStatus
import org.libtorrent4j.swig.torrent_flags_t
import java.io.File
import java.net.URLDecoder
import java.util.concurrent.ConcurrentHashMap

/**
 * Android 应用内 BT 引擎（libtorrent4j）的进程级运行时。
 *
 * 设计要点（与 81 计划 §4 P0-1 一致）：
 * - 会话与任务表挂在 `object` 上而不是 Activity/Service 上：Activity 重建、
 *   前后台切换都不会打断正在跑的种子；前台服务只负责进程重要性与通知。
 * - **所有 libtorrent4j 调用都只在 [ioHandler]（`picakeep-magnet-io`）上执行**：
 *   `SessionManager.start/stop` 会阻塞，`TorrentHandle.status()` 也有成本，
 *   不能放在主线程；主线程只读 [MagnetTask.latest] 这份不可变快照。
 * - Dart 侧 1s 轮询 `status`，原生不推送事件（不新增 EventChannel）。
 */
object MagnetRuntime {
    /** 与 Dart `AndroidMagnetEngine.defaultChannel` 逐字一致。 */
    const val CHANNEL = "shiki.picakeep/magnet_engine"

    private const val TAG = "PicaKeepMagnet"
    private const val IO_THREAD_NAME = "picakeep-magnet-io"
    private const val POLL_INTERVAL_MS = 500L
    private const val FIND_ATTEMPTS = 10
    private const val FIND_RETRY_DELAY_MS = 200L

    private val mainHandler = Handler(Looper.getMainLooper())
    private val tasks = ConcurrentHashMap<String, MagnetTask>()

    @Volatile private var application: Application? = null
    @Volatile private var channel: MethodChannel? = null
    @Volatile private var messengerOwner: BinaryMessenger? = null
    @Volatile private var ioThread: HandlerThread? = null
    @Volatile private var ioHandler: Handler? = null
    @Volatile private var sessionManager: SessionManager? = null
    @Volatile private var polling = false

    /** 前台服务实例（只在主线程读写），供轮询后刷新通知。 */
    @Volatile var service: PicaKeepMagnetService? = null

    /** 服务层的临时提示（任务被划掉、FGS 时限到等），只在通知里展示。 */
    @Volatile var notice: String? = null

    /** 通知聚合模型；只读 [MagnetTask.latest] 缓存，不碰 native。 */
    data class MagnetNotificationModel(
        val running: Int,
        val paused: Int,
        val completed: Int,
        val errored: Int,
        val total: Int,
        val activeName: String?,
        val doneBytes: Long,
        val totalBytes: Long,
        val downloadSpeed: Long,
        val notice: String?,
        val errorMessage: String?,
    )

    /** 任务级状态缓存；native handle 只在 io 线程读写。 */
    private class MagnetTask(
        val taskId: String,
        var taskName: String,
        var downloadDirectory: String,
        var magnetUri: String,
        var expectedInfoHash: String,
        var stopSeedingAfterComplete: Boolean,
    ) {
        @Volatile var handle: TorrentHandle? = null

        @Volatile var latest: Map<String, Any?>? = null

        @Volatile var lastError: String? = null

        /** 完成瞬间只停一次做种，避免每拍都 pause。 */
        @Volatile var seedingStopped = false

        /** 一旦判定下载完成就置位：停做种 pause 后 libtorrent 的状态可能回退，
         * 用粘性标志保证 completed 不会闪回 downloading。 */
        @Volatile var completedOnce = false
    }

    private class MagnetTaskException(message: String) : Exception(message)

    fun connect(context: Context, messenger: BinaryMessenger) {
        application = context.applicationContext as Application
        ensureIo()
        synchronized(this) {
            channel?.setMethodCallHandler(null)
            messengerOwner = messenger
            channel = MethodChannel(messenger, CHANNEL).also { bridge ->
                bridge.setMethodCallHandler { call, result -> handleCall(call, result) }
            }
        }
    }

    fun disconnect(messenger: BinaryMessenger?) {
        if (messengerOwner !== messenger) return
        channel?.setMethodCallHandler(null)
        channel = null
        messengerOwner = null
        // Activity 重建/退后台时不能杀掉正在跑的种子；只有确实没有存活任务时才整套释放。
        if (!hasLiveTasks()) teardownAsync()
    }

    /** 主线程可安全调用：只读缓存状态。 */
    fun hasActiveTasks(): Boolean = tasks.values.any {
        (it.latest?.get("state") as? String) == "downloading"
    }

    private fun hasLiveTasks(): Boolean = tasks.values.any {
        when (it.latest?.get("state") as? String) {
            null, "downloading", "paused" -> true
            else -> false
        }
    }

    /** 前台服务销毁/超时前把所有进行中的任务暂停，避免无 FGS 保护的后台下载。 */
    fun pauseAllForServiceTimeout(message: String) {
        notice = message
        val handler = ioHandler ?: return
        handler.post {
            tasks.values.forEach { task ->
                val handle = task.handle ?: return@forEach
                val status = runCatching { if (handle.isValid()) handle.status() else null }.getOrNull()
                    ?: return@forEach
                if (status.errorCode().isError() || isTerminal(status)) return@forEach
                runCatching { handle.unsetFlags(TorrentFlags.AUTO_MANAGED) }
                runCatching { handle.pause() }
                task.latest = (task.latest ?: emptySnapshot(task, "paused")) + mapOf(
                    "state" to "paused",
                    "downloadSpeed" to 0L,
                    "uploadSpeed" to 0L,
                )
            }
            polling = false
            ioHandler?.removeCallbacks(pollRunnable)
            mainHandler.post { service?.applyLatest() }
        }
    }

    fun showNotice(message: String) {
        notice = message
        mainHandler.post { service?.applyLatest() }
    }

    fun notificationModel(): MagnetNotificationModel {
        var running = 0
        var paused = 0
        var completed = 0
        var errored = 0
        var activeName: String? = null
        var doneBytes = 0L
        var totalBytes = 0L
        var downloadSpeed = 0L
        var errorMessage: String? = null
        for (task in tasks.values) {
            val snapshot = task.latest ?: continue
            when (snapshot["state"] as? String) {
                "downloading" -> {
                    running++
                    if (activeName == null) {
                        activeName = (snapshot["taskName"] as? String)?.takeIf { it.isNotBlank() }
                        doneBytes = (snapshot["receivedBytes"] as? Number)?.toLong() ?: 0L
                        totalBytes = (snapshot["totalBytes"] as? Number)?.toLong() ?: 0L
                        downloadSpeed = (snapshot["downloadSpeed"] as? Number)?.toLong() ?: 0L
                    }
                }
                "paused" -> paused++
                "completed" -> completed++
                "error" -> {
                    errored++
                    if (errorMessage == null) errorMessage = snapshot["errorMessage"] as? String
                }
            }
        }
        return MagnetNotificationModel(
            running = running,
            paused = paused,
            completed = completed,
            errored = errored,
            total = tasks.size,
            activeName = activeName,
            doneBytes = doneBytes,
            totalBytes = totalBytes,
            downloadSpeed = downloadSpeed,
            notice = notice,
            errorMessage = errorMessage,
        )
    }

    private fun handleCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAvailable" -> handleIsAvailable(result)
            "start" -> handleStart(call, result)
            "status" -> handleStatus(call, result)
            "listTasks" -> handleListTasks(result)
            "pause" -> handleTaskCommand(call, result, TaskCommand.PAUSE)
            "resume" -> handleTaskCommand(call, result, TaskCommand.RESUME)
            "cancel" -> handleTaskCommand(call, result, TaskCommand.CANCEL)
            "dispose" -> handleDispose(result)
            else -> result.notImplemented()
        }
    }

    private enum class TaskCommand { PAUSE, RESUME, CANCEL }

    private fun handleIsAvailable(result: MethodChannel.Result) {
        val handler = ensureIo()
        handler.post {
            val payload = try {
                if (!Build.SUPPORTED_64_BIT_ABIS.contains("arm64-v8a")) {
                    mapOf("available" to false, "reason" to "当前设备不是 arm64-v8a 架构，无法加载磁力引擎")
                } else {
                    // 构造一次即可验证 .so 能否加载；失败信息必须是中文包装后的原因。
                    SessionManager()
                    SessionParams()
                    mapOf("available" to true, "reason" to null)
                }
            } catch (error: Throwable) {
                Log.w(TAG, "magnet isAvailable probe failed", error)
                val reason = if (error is UnsatisfiedLinkError) {
                    "磁力原生库未加载（${error.message ?: "UnsatisfiedLinkError"}）"
                } else {
                    describe("磁力引擎不可用", error)
                }
                mapOf("available" to false, "reason" to reason)
            }
            respond(result, payload)
        }
    }

    private fun handleStart(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<*, *>
        val taskId = (args?.get("taskId") as? String)?.trim().orEmpty()
        val directory = (args?.get("downloadDirectory") as? String)?.trim().orEmpty()
        val magnet = (args?.get("magnetUri") as? String)?.trim().orEmpty()
        val expected = (args?.get("expectedInfoHash") as? String)?.trim()?.lowercase().orEmpty()
        val torrentBytes = args?.get("torrentBytes") as? ByteArray
        val stopSeeding = args?.get("stopSeedingAfterComplete") as? Boolean ?: true
        if (taskId.isBlank() || directory.isBlank() || expected.length != 40 ||
            (torrentBytes == null && magnet.isBlank())
        ) {
            respond(result, failurePayload("磁力任务参数不完整"))
            return
        }
        postIo(result) {
            startTask(taskId, directory, magnet, expected, torrentBytes, stopSeeding)
            okPayload()
        }
    }

    private fun startTask(
        taskId: String,
        directory: String,
        magnet: String,
        expected: String,
        torrentBytes: ByteArray?,
        stopSeeding: Boolean,
    ) {
        val dirFile = File(directory)
        if (!dirFile.exists() && !dirFile.mkdirs()) throw MagnetTaskException("无法创建磁力下载目录")
        if (!dirFile.isDirectory) throw MagnetTaskException("磁力下载路径不是目录")
        if (!dirFile.canWrite()) throw MagnetTaskException("磁力下载目录不可写")

        val infoHash = try {
            Sha1Hash.parseHex(expected)
        } catch (_: Throwable) {
            throw MagnetTaskException("任务 infohash 格式不正确")
        }

        var existing = tasks[taskId]
        if (existing != null &&
            (existing.expectedInfoHash != expected || existing.downloadDirectory != directory)
        ) {
            existing.handle?.let { runCatching { sessionManager?.remove(it) } }
            tasks.remove(taskId, existing)
            existing = null
        }

        if (existing != null) {
            existing.magnetUri = magnet
            existing.taskName = magnetDisplayName(magnet)
            existing.stopSeedingAfterComplete = stopSeeding
            val handle = existing.handle
            if (handle != null) {
                val status = runCatching { if (handle.isValid()) handle.status() else null }.getOrNull()
                if (status != null && !status.errorCode().isError() && !isTerminal(status)) {
                    // 幂等三态：运行中直接复用；暂停态按“start 即恢复”处理。
                    if (isPaused(status)) {
                        existing.seedingStopped = false
                        runCatching { handle.setFlags(TorrentFlags.AUTO_MANAGED) }
                        runCatching { handle.resume() }
                        // resume 是异步生效：立刻取快照可能仍是 paused，会让前台服务
                        // 误判「无进行中任务」而秒停。这里等到状态离开 paused 再缓存。
                        var resumed = snapshotOf(existing)
                        var attempts = 0
                        while ((resumed["state"] as? String) == "paused" && attempts < 10) {
                            Thread.sleep(50)
                            resumed = snapshotOf(existing)
                            attempts++
                        }
                        existing.latest = resumed
                    }
                    notice = null
                    ensurePollingOnIo()
                    application?.let { app -> runCatching { PicaKeepMagnetService.start(app) } }
                    return
                }
                // 终态/失效：先移除再重建。
                runCatching { sessionManager?.remove(handle) }
                existing.handle = null
                existing.seedingStopped = false
            }
        }

        val manager = ensureSession()
        val task = existing ?: MagnetTask(
            taskId = taskId,
            taskName = magnetDisplayName(magnet),
            downloadDirectory = directory,
            magnetUri = magnet,
            expectedInfoHash = expected,
            stopSeedingAfterComplete = stopSeeding,
        ).also { tasks[taskId] = it }
        task.taskName = magnetDisplayName(magnet)
        task.magnetUri = magnet
        task.stopSeedingAfterComplete = stopSeeding

        try {
            if (torrentBytes != null) {
                val torrentInfo = TorrentInfo(torrentBytes)
                val actual = torrentInfo.infoHash().toString().lowercase()
                if (actual != expected) {
                    throw MagnetTaskException("种子信息哈希与任务不一致")
                }
                manager.download(torrentInfo, dirFile)
            } else {
                manager.download(magnet, dirFile, torrent_flags_t())
            }
            val handle = findHandle(manager, infoHash)
                ?: throw MagnetTaskException("磁力任务启动超时，未能获取下载句柄")
            task.handle = handle
            // libtorrent 以空 flags 添加的磁力会先进入 paused（待元数据/排队），
            // 必须显式恢复；用户主动暂停走 pauseTask()，不受本路径影响。
            runCatching { handle.setFlags(TorrentFlags.AUTO_MANAGED) }
            runCatching { handle.resume() }
            var firstSnapshot = snapshotOf(task)
            var resumeAttempts = 0
            while ((firstSnapshot["state"] as? String) == "paused" && resumeAttempts < 10) {
                Thread.sleep(50)
                firstSnapshot = snapshotOf(task)
                resumeAttempts++
            }
            task.latest = firstSnapshot
            Log.i(
                TAG,
                "first snapshot task=$taskId state=${task.latest?.get("state")} " +
                    "total=${task.latest?.get("totalBytes")} error=${task.latest?.get("errorMessage")}",
            )
            notice = null
            ensurePollingOnIo()
            val app = application
            if (app != null && !PicaKeepMagnetService.start(app)) {
                throw MagnetTaskException("系统暂不允许后台下载，请保持应用打开后再试")
            }
            Log.i(TAG, "started task=$taskId dir=$directory hash=$expected")
        } catch (error: Throwable) {
            task.handle?.let { runCatching { manager.remove(it) } }
            task.handle = null
            tasks.remove(taskId, task)
            throw error
        }
    }

    private fun handleStatus(call: MethodCall, result: MethodChannel.Result) {
        val taskId = (call.arguments as? Map<*, *>)?.get("taskId") as? String
        if (taskId.isNullOrBlank()) {
            respond(result, null)
            return
        }
        val task = tasks[taskId]
        if (task == null) {
            respond(result, null)
            return
        }
        respond(result, task.latest ?: emptySnapshot(task, "idle"))
    }

    private fun handleListTasks(result: MethodChannel.Result) {
        val ids = tasks.keys.toList()
        val names = tasks.values.associate { it.taskId to it.taskName }
        respond(result, mapOf("taskIds" to ids, "taskNames" to names))
    }

    private fun handleTaskCommand(
        call: MethodCall,
        result: MethodChannel.Result,
        command: TaskCommand,
    ) {
        val taskId = (call.arguments as? Map<*, *>)?.get("taskId") as? String
        if (taskId.isNullOrBlank()) {
            respond(result, failurePayload("缺少任务 id"))
            return
        }
        postIo(result) {
            when (command) {
                TaskCommand.PAUSE -> tasks[taskId]?.let { pauseTask(it) }
                TaskCommand.RESUME -> tasks[taskId]?.let { resumeTask(it) }
                TaskCommand.CANCEL -> cancelTask(taskId)
            }
            okPayload()
        }
    }

    private fun pauseTask(task: MagnetTask) {
        val handle = task.handle ?: return
        val status = runCatching { if (handle.isValid()) handle.status() else null }.getOrNull() ?: return
        if (status.errorCode().isError() || isTerminal(status)) return
        runCatching { handle.unsetFlags(TorrentFlags.AUTO_MANAGED) }
        runCatching { handle.pause() }
        task.latest = (task.latest ?: emptySnapshot(task, "paused")) + mapOf(
            "state" to "paused",
            "downloadSpeed" to 0L,
            "uploadSpeed" to 0L,
        )
        mainHandler.post { service?.applyLatest() }
    }

    private fun resumeTask(task: MagnetTask) {
        val handle = task.handle ?: return
        val status = runCatching { if (handle.isValid()) handle.status() else null }.getOrNull() ?: return
        if (status.errorCode().isError() || isTerminal(status)) return
        runCatching { handle.setFlags(TorrentFlags.AUTO_MANAGED) }
        runCatching { handle.resume() }
        task.seedingStopped = false
        task.latest = (task.latest ?: emptySnapshot(task, "downloading")) + mapOf(
            "state" to "downloading",
            "errorMessage" to null,
        )
        notice = null
        ensurePollingOnIo()
        application?.let { app -> runCatching { PicaKeepMagnetService.start(app) } }
        mainHandler.post { service?.applyLatest() }
    }

    private fun cancelTask(taskId: String) {
        val task = tasks.remove(taskId) ?: return
        task.handle?.let { runCatching { sessionManager?.remove(it) } }
        task.handle = null
        if (!hasActiveTasks()) {
            polling = false
            ioHandler?.removeCallbacks(pollRunnable)
            application?.let { app -> mainHandler.post { PicaKeepMagnetService.stop(app) } }
        }
        mainHandler.post { service?.applyLatest() }
    }

    private fun handleDispose(result: MethodChannel.Result) {
        val handler = ensureIo()
        handler.post {
            val payload = try {
                teardownBlocking()
                okPayload()
            } catch (error: Throwable) {
                failurePayload(describe("磁力引擎释放失败", error))
            }
            respond(result, payload)
        }
    }

    private fun postIo(result: MethodChannel.Result, block: () -> Any?) {
        val handler = ensureIo()
        handler.post {
            val payload = try {
                block()
            } catch (error: MagnetTaskException) {
                failurePayload(error.message ?: "磁力任务失败")
            } catch (error: Throwable) {
                Log.w(TAG, "magnet method failed", error)
                failurePayload(describe("磁力任务失败", error))
            }
            respond(result, payload)
        }
    }

    private fun respond(result: MethodChannel.Result, payload: Any?) {
        mainHandler.post { result.success(payload) }
    }

    private fun okPayload(): Map<String, Any?> = mapOf("ok" to true, "error" to null)

    private fun failurePayload(message: String): Map<String, Any?> = mapOf("ok" to false, "error" to message)

    private fun describe(prefix: String, error: Throwable): String {
        val detail = error.message?.trim().orEmpty()
        return if (detail.isEmpty()) prefix else "$prefix（${detail.take(200)}）"
    }

    private fun ensureIo(): Handler {
        synchronized(this) {
            val current = ioHandler
            val thread = ioThread
            if (current != null && thread != null && thread.isAlive) return current
            val fresh = HandlerThread(IO_THREAD_NAME)
            fresh.start()
            val handler = Handler(fresh.looper)
            ioThread = fresh
            ioHandler = handler
            return handler
        }
    }

    private fun ensureSession(): SessionManager {
        sessionManager?.let { return it }
        val manager = SessionManager()
        try {
            // 显式打开 DHT 与 LSD，并换成多组公共 bootstrap 节点：
            // 默认 router.bittorrent.com 在国内常不可达，只靠 ehtracker announce
            // 时磁力会一直停在「获取种子信息」（metadata 阶段找不到 peer）。
            val settings = SettingsPack()
            settings.setEnableDht(true)
            settings.setEnableLsd(true)
            settings.setDhtBootstrapNodes(
                "router.bittorrent.com:6881,dht.transmissionbt.com:6881," +
                    "dht.libtorrent.org:25401,router.utorrent.com:6881",
            )
            manager.start(SessionParams(settings))
        } catch (error: Throwable) {
            runCatching { manager.stop() }
            throw MagnetTaskException(describe("磁力引擎启动失败", error))
        }
        sessionManager = manager
        return manager
    }

    private fun findHandle(manager: SessionManager, hash: Sha1Hash): TorrentHandle? {
        repeat(FIND_ATTEMPTS) { index ->
            val handle = runCatching { manager.find(hash) }.getOrNull()
            if (handle != null && runCatching { handle.isValid() }.getOrDefault(false)) {
                return handle
            }
            if (index < FIND_ATTEMPTS - 1) {
                try {
                    Thread.sleep(FIND_RETRY_DELAY_MS)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    return null
                }
            }
        }
        return null
    }

    private fun ensurePollingOnIo() {
        if (polling) return
        polling = true
        ioHandler?.post(pollRunnable)
    }

    private var pollTicks = 0L

    private val pollRunnable = object : Runnable {
        override fun run() {
            val handler = ioHandler ?: return
            val snapshotTasks = tasks.values.toList()
            if (snapshotTasks.isEmpty()) {
                polling = false
                return
            }
            var hasActive = false
            val verbose = pollTicks % 30L == 0L
            pollTicks++
            for (task in snapshotTasks) {
                val snapshot = snapshotOf(task)
                if ((snapshot["state"] as? String) == "downloading") hasActive = true
                // 每 30 拍（约 15s）打一条状态，定位「一直获取种子信息」是没 peer
                // 还是连上了但没数据。
                if (verbose) {
                    Log.i(
                        TAG,
                        "poll task=${task.taskId} state=${snapshot["state"]} " +
                            "total=${snapshot["totalBytes"]} done=${snapshot["receivedBytes"]} " +
                            "peers=${snapshot["connectedPeers"]} down=${snapshot["downloadSpeed"]}",
                    )
                }
                // 主线程只读缓存，不直接触碰 native。
                mainHandler.post { task.latest = snapshot }
            }
            mainHandler.post { service?.applyLatest() }
            if (hasActive) {
                handler.postDelayed(this, POLL_INTERVAL_MS)
            } else {
                polling = false
            }
        }
    }

    private fun snapshotOf(task: MagnetTask): Map<String, Any?> {
        val handle = task.handle ?: return task.latest ?: emptySnapshot(task, "idle")
        return try {
            if (!handle.isValid()) return errorSnapshot(task, "磁力任务已失效")
            val status = handle.status()
            val total = status.total()
            val done = status.totalDone()
            // 磁力在拿到元数据前 total=0，libtorrent 的 progress() 此时返回 1.0；
            // 必须先要求 total>0 才认可 progress 兜底，否则会误判「已完成」。
            // 但完成后（做种/已暂停）libtorrent 的 total() 也可能归 0，所以
            // isSeeding()/isFinished() 必须独立成立，不能再套 total>0。
            // completedOnce 是粘性标志：停做种 pause 后状态可能回退，不能闪回。
            val complete = task.completedOnce ||
                status.isSeeding() ||
                status.isFinished() ||
                (total > 0 && status.progress() >= 1.0f)
            if (complete) task.completedOnce = true
            if (complete && task.stopSeedingAfterComplete && !task.seedingStopped) {
                task.seedingStopped = true
                // auto-managed 的种子会被队列自动拉起，必须先取消托管再暂停。
                runCatching {
                    handle.unsetFlags(TorrentFlags.AUTO_MANAGED)
                    handle.pause()
                }
            }
            val errorCode = status.errorCode()
            val state = when {
                errorCode.isError() -> "error"
                complete -> "completed"
                isPaused(status) -> "paused"
                else -> "downloading"
            }
            val name = status.name().takeIf { it.isNotBlank() } ?: task.taskName
            if (name != task.taskName) task.taskName = name
            val message = if (errorCode.isError()) {
                val detail = errorCode.message.trim()
                "磁力种子出错：" + detail.ifBlank { "未知错误" }
            } else {
                null
            }
            task.lastError = message
            mapOf(
                "taskId" to task.taskId,
                "taskName" to name,
                "state" to state,
                "totalBytes" to total,
                "receivedBytes" to done,
                "uploadedBytes" to status.allTimeUpload(),
                "downloadSpeed" to status.downloadRate().toLong(),
                "uploadSpeed" to if (state == "completed" && task.stopSeedingAfterComplete) {
                    0L
                } else {
                    status.uploadRate().toLong()
                },
                "connectedPeers" to status.numPeers(),
                "errorMessage" to message,
            )
        } catch (error: Throwable) {
            Log.w(TAG, "snapshot failed task=${task.taskId}", error)
            errorSnapshot(task, describe("磁力状态读取失败", error))
        }
    }

    private fun errorSnapshot(task: MagnetTask, message: String): Map<String, Any?> {
        task.lastError = message
        val base = task.latest ?: emptySnapshot(task, "error")
        return base + mapOf(
            "state" to "error",
            "downloadSpeed" to 0L,
            "uploadSpeed" to 0L,
            "errorMessage" to message,
        )
    }

    private fun emptySnapshot(task: MagnetTask, state: String): Map<String, Any?> = mapOf(
        "taskId" to task.taskId,
        "taskName" to task.taskName,
        "state" to state,
        "totalBytes" to 0L,
        "receivedBytes" to 0L,
        "uploadedBytes" to 0L,
        "downloadSpeed" to 0L,
        "uploadSpeed" to 0L,
        "connectedPeers" to 0,
        "errorMessage" to null,
    )

    private fun isTerminal(status: TorrentStatus): Boolean =
        status.isSeeding() || status.isFinished() || status.progress() >= 1.0f

    private fun isPaused(status: TorrentStatus): Boolean =
        (status.flags().to_int() and TorrentFlags.PAUSED.to_int()) != 0

    private fun magnetDisplayName(magnetUri: String): String {
        if (magnetUri.isBlank()) return "磁力任务"
        val query = magnetUri.substringAfter('?', "")
        if (query.isEmpty()) return "磁力任务"
        for (part in query.split('&')) {
            if (part.startsWith("dn=", ignoreCase = true)) {
                val decoded = runCatching {
                    URLDecoder.decode(part.substring(3), Charsets.UTF_8)
                }.getOrNull()
                if (!decoded.isNullOrBlank()) return decoded
            }
        }
        return "磁力任务"
    }

    private fun teardownAsync() {
        val handler = ioHandler ?: return
        handler.post { teardownBlocking() }
    }

    /** 必须在 io 线程调用；可重复执行。 */
    private fun teardownBlocking() {
        polling = false
        ioHandler?.removeCallbacks(pollRunnable)
        val manager = sessionManager
        tasks.values.forEach { task ->
            task.handle?.let { handle -> runCatching { manager?.remove(handle) } }
            task.handle = null
        }
        tasks.clear()
        runCatching { manager?.stop() }
        sessionManager = null
        application?.let { app -> PicaKeepMagnetService.stop(app) }
        val thread = ioThread
        synchronized(this) {
            if (ioThread === thread) {
                ioThread = null
                ioHandler = null
            }
        }
        thread?.quitSafely()
        Log.i(TAG, "magnet runtime disposed")
    }
}
