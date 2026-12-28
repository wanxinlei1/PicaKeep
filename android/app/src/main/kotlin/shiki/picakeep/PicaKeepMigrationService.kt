package shiki.picakeep

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 迁移通知的原生侧状态（079 P1-1）。
 *
 * 刻意**不复用** `DownloadRuntime`：那是"单槽位 + 固定 id 9528 + 固定通道"，
 * 而 `OnlineDownloadManager._notify()` 每次队列变化（含空队列 → `empty` →
 * `cancel`）都会写同一个槽位。把迁移塞进去会和下载互相取消/覆盖。
 *
 * 9527 = 服务端保活，9528 = 下载，**9529 = 迁移**。
 */
object MigrationRuntime {
    const val CHANNEL = "shiki.picakeep/migration_notification"
    const val EXTRA_ROUTE = "picakeep.migration.route"
    const val NOTIFICATION_ID = 9529
    const val CHANNEL_ID = "picakeep_migration"
    private const val TERMINAL_AUTO_CANCEL_MS = 8_000L

    private var channel: MethodChannel? = null
    private var messengerOwner: BinaryMessenger? = null
    private val handler = Handler(Looper.getMainLooper())

    /**
     * 终态自动消失用**独立** Handler：服务 `onDestroy` 会
     * `handler.removeCallbacksAndMessages(null)`，而终态流程紧接着 `stopSelf()`
     * —— 挂在服务的 handler 上会让延迟 cancel 立刻被清掉，通知永远不消失。
     * 这个 object 活到进程结束，且只持有 `applicationContext`。
     */
    private val terminalHandler = Handler(Looper.getMainLooper())
    private var terminalCancel: Runnable? = null

    var service: PicaKeepMigrationService? = null
    var starting = false
    var latest = emptyMap<String, Any?>()
    var failure: String? = null
    var lastHeartbeat = SystemClock.elapsedRealtime()
    var pendingRoute: String? = null

    fun connect(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        channel?.setMethodCallHandler(null)
        messengerOwner = messenger
        channel = MethodChannel(messenger, CHANNEL).also { bridge ->
            bridge.setMethodCallHandler { call, result ->
                when (call.method) {
                    "update", "finish", "cancel" -> {
                        val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                        latest = args.entries.associate { it.key.toString() to it.value }
                        if (call.method == "cancel") latest = mapOf("state" to "idle")
                        lastHeartbeat = SystemClock.elapsedRealtime()
                        val state = latest["state"] as? String ?: "idle"
                        Log.i(
                            "PicaKeepMigration",
                            "notification ${call.method}: state=$state percent=${latest["percent"]}",
                        )
                        // 新的进度到达 → 取消上一次的终态延迟 cancel。
                        cancelTerminalCancel()
                        if (state == "running") {
                            if (service != null) {
                                service?.applyLatest()
                            } else if (!starting && failure == null) {
                                starting = true
                                try {
                                    val intent = Intent(app, PicaKeepMigrationService::class.java)
                                    if (Build.VERSION.SDK_INT >= 26) app.startForegroundService(intent)
                                    else app.startService(intent)
                                } catch (error: Exception) {
                                    Log.w("PicaKeepMigration", "Could not start migration foreground service", error)
                                    starting = false
                                    fail("系统暂不允许后台迁移，请保持应用打开")
                                }
                            }
                        } else if (service != null) {
                            service?.applyLatest()
                        } else {
                            publishTerminal(app)
                        }
                        result.success(status(app))
                    }
                    "status" -> result.success(status(app))
                    "getInitialIntent" -> {
                        val route = pendingRoute
                        pendingRoute = null
                        result.success(route)
                    }
                    "foregrounded" -> {
                        failure = null
                        // 回前台立即清残留终态通知。
                        if (isTerminal()) cancelNotification(app)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    fun disconnect(messenger: BinaryMessenger?) {
        if (messengerOwner !== messenger) return
        channel?.setMethodCallHandler(null)
        channel = null
        messengerOwner = null
    }

    fun captureIntent(intent: Intent?) {
        val route = intent?.getStringExtra(EXTRA_ROUTE)
        if (route == "settings") {
            pendingRoute = route
            intent.removeExtra(EXTRA_ROUTE)
            // 只是提示；冷启动永远靠 `getInitialIntent` 拉取保留的 payload。
            event("intentAvailable", null)
        }
    }

    fun event(name: String, payload: Any?) {
        handler.post { channel?.invokeMethod(name, payload) }
    }

    fun fail(message: String) {
        failure = message
        event("serviceStopped", message)
    }

    fun status(context: Context): Map<String, Any?> = mapOf(
        "failure" to failure,
        "serviceRunning" to (service != null),
        // 13+ 授权过、后来在系统设置里关掉：`areNotificationsEnabled()` 为 false
        // —— 这正是"要提示"的场景，不能只看权限是否授予过。
        "notificationsEnabled" to notificationsEnabled(context),
    )

    fun notificationsEnabled(context: Context): Boolean = runCatching {
        NotificationManagerCompat.from(context.applicationContext).areNotificationsEnabled()
    }.getOrDefault(false)

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= 26) {
            context.getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "迁移进度", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "下载目录与 Pixiv 库迁移的后台进度"
                    setShowBadge(false)
                },
            )
        }
    }

    private fun routeIntent(context: Context, route: String, code: Int): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra(EXTRA_ROUTE, route)
        }
        return PendingIntent.getActivity(
            context, code, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    fun notification(context: Context, foreground: Boolean): Notification {
        val state = latest["state"] as? String ?: "idle"
        val title = latest["title"] as? String ?: "正在迁移"
        val detail = latest["detail"] as? String ?: ""
        val percent = ((latest["percent"] as? Number)?.toInt() ?: 0).coerceIn(0, 100)
        val indeterminate = latest["indeterminate"] == true
        return NotificationCompat.Builder(context, CHANNEL_ID)
            // 复用现有图标资源，不新增 drawable。
            .setSmallIcon(R.drawable.ic_stat_download)
            .setContentTitle(title)
            .setContentText(detail)
            .setStyle(NotificationCompat.BigTextStyle().bigText(detail))
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setOngoing(foreground && state == "running")
            .setAutoCancel(!foreground)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setContentIntent(routeIntent(context, "settings", 9530))
            .apply {
                when {
                    state == "running" && !indeterminate -> setProgress(100, percent, false)
                    state == "running" -> setProgress(0, 0, true)
                    else -> setProgress(0, 0, false)
                }
            }
            .build()
    }

    fun displayKey(): String = listOf(
        latest["state"], latest["title"], latest["detail"],
        latest["percent"], latest["indeterminate"],
    ).joinToString("|")

    fun isTerminal(): Boolean {
        val state = latest["state"] as? String
        return state == "finished" || state == "failed"
    }

    fun publishTerminal(context: Context) {
        ensureChannel(context)
        val manager = context.getSystemService(NotificationManager::class.java)
        if (latest["state"] == "idle") {
            manager.cancel(NOTIFICATION_ID)
            return
        }
        // 通知权限被拒绝不能阻断迁移。
        runCatching { manager.notify(NOTIFICATION_ID, notification(context, false)) }
        if (isTerminal()) scheduleTerminalCancel(context)
    }

    fun cancelNotification(context: Context) {
        runCatching {
            context.getSystemService(NotificationManager::class.java).cancel(NOTIFICATION_ID)
        }
    }

    /** 终态 8 秒后自动消失（独立 Handler，不随服务销毁）。 */
    fun scheduleTerminalCancel(context: Context) {
        cancelTerminalCancel()
        val app = context.applicationContext
        val runnable = Runnable {
            terminalHandler.removeCallbacksAndMessages(null)
            cancelNotification(app)
        }
        terminalCancel = runnable
        terminalHandler.postDelayed(runnable, TERMINAL_AUTO_CANCEL_MS)
    }

    fun cancelTerminalCancel() {
        terminalCancel?.let { terminalHandler.removeCallbacks(it) }
        terminalCancel = null
    }
}

/**
 * 迁移期间的前台服务（079 P1-1）。
 *
 * 为什么是 FGS 而不是"只发普通通知"：迁移是分钟级 IO，普通通知不保护进程，
 * 用户按 Home 后进程被回收则迁移中断。下载链路已证明 FGS 可用且权限已声明。
 *
 * **不做**网络回调：迁移不需要网络状态。
 */
class PicaKeepMigrationService : Service() {
    private val handler = Handler(Looper.getMainLooper())
    private var wakeLock: PowerManager.WakeLock? = null
    private var renewWakeLockAt = 0L
    private var promoted = false
    private var lastDisplayKey: String? = null
    private var lastNotifyAt = 0L
    private var lastTransition: String? = null
    private val watchdog = object : Runnable {
        override fun run() {
            // 没有 Dart 心跳就绝不留下幽灵前台通知或无界 CPU 锁。
            if (SystemClock.elapsedRealtime() - MigrationRuntime.lastHeartbeat > 90_000) {
                stopWithReason("迁移已中断，请打开应用继续")
                return
            }
            if (MigrationRuntime.latest["state"] == "running") acquireCpu()
            handler.postDelayed(this, 30_000)
        }
    }

    override fun onCreate() {
        super.onCreate()
        MigrationRuntime.service = this
        MigrationRuntime.ensureChannel(this)
        handler.postDelayed(watchdog, 30_000)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        MigrationRuntime.service = this
        MigrationRuntime.starting = false
        try {
            // 必须先 startForeground 再 applyLatest：Android 14 的 dataSync
            // 要求在 onStartCommand 内 5 秒内进入前台。
            val notice = MigrationRuntime.notification(this, true)
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(
                    MigrationRuntime.NOTIFICATION_ID,
                    notice,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                startForeground(MigrationRuntime.NOTIFICATION_ID, notice)
            }
            promoted = true
            applyLatest()
        } catch (error: Exception) {
            Log.w("PicaKeepMigration", "Could not promote migration foreground service", error)
            stopWithReason("系统暂不允许后台迁移，请保持应用打开")
        }
        return START_NOT_STICKY
    }

    fun applyLatest() {
        if (!promoted) return
        val state = MigrationRuntime.latest["state"]
        if (state != "running") {
            releaseCpu()
            stopForeground(STOP_FOREGROUND_DETACH)
            promoted = false
            MigrationRuntime.publishTerminal(this)
            if (MigrationRuntime.service === this) MigrationRuntime.service = null
            stopSelf()
            return
        }
        acquireCpu()
        val key = MigrationRuntime.displayKey()
        val transition = "${state}|${MigrationRuntime.latest["title"]}|${MigrationRuntime.latest["percent"]}"
        val now = SystemClock.elapsedRealtime()
        if (key == lastDisplayKey || (transition == lastTransition && now - lastNotifyAt < 1000)) return
        lastDisplayKey = key
        lastTransition = transition
        lastNotifyAt = now
        runCatching {
            getSystemService(NotificationManager::class.java).notify(
                MigrationRuntime.NOTIFICATION_ID,
                MigrationRuntime.notification(this, true),
            )
        }
    }

    private fun acquireCpu() {
        val now = SystemClock.elapsedRealtime()
        if (wakeLock?.isHeld == true && now < renewWakeLockAt) return
        try {
            if (wakeLock == null) {
                wakeLock = getSystemService(PowerManager::class.java)
                    .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "PicaKeep:migration").apply {
                        setReferenceCounted(false)
                    }
            }
            // 非引用计数的 acquire 会在到期前续期；Dart 停止心跳时由 watchdog 兜底。
            wakeLock?.acquire(120_000)
            renewWakeLockAt = now + 60_000
        } catch (error: Exception) {
            MigrationRuntime.fail("设备暂不允许迁移保持唤醒，锁屏迁移可能中断")
        }
    }

    private fun releaseCpu() {
        wakeLock?.let { if (it.isHeld) runCatching { it.release() } }
        wakeLock = null
        renewWakeLockAt = 0L
    }

    private fun stopWithReason(message: String) {
        if (MigrationRuntime.service !== this) return
        val state = MigrationRuntime.latest["state"]
        // 停止过程中的迟到回调不得覆盖 Dart 已经确认的完成态。
        if (state == "running") {
            MigrationRuntime.fail(message)
            MigrationRuntime.latest = MigrationRuntime.latest + ("state" to "failed")
            MigrationRuntime.latest = MigrationRuntime.latest + ("detail" to message)
        }
        releaseCpu()
        if (promoted) stopForeground(STOP_FOREGROUND_DETACH)
        promoted = false
        MigrationRuntime.publishTerminal(this)
        if (MigrationRuntime.service === this) MigrationRuntime.service = null
        stopSelf()
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        stopWithReason("系统后台迁移时限已到，请回到应用后继续迁移")
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        stopWithReason("应用已从最近任务移除，迁移可能中断，请打开应用继续")
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        // **只**清 watchdog：终态 8 秒自动 cancel 挂在 MigrationRuntime 的
        // 独立 Handler 上，这里清掉它就等于"通知永远不消失"。
        handler.removeCallbacksAndMessages(null)
        releaseCpu()
        if (MigrationRuntime.service === this) MigrationRuntime.service = null
        // 不要在这里移除已 detach、可手动划掉的终态通知。
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
