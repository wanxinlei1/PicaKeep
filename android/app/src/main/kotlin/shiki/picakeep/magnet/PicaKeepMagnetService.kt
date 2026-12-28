package shiki.picakeep.magnet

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
import shiki.picakeep.DownloadRuntime
import shiki.picakeep.MainActivity
import shiki.picakeep.R
import java.util.Locale

/**
 * 磁力下载前台服务（通知 id 9530、通道 `picakeep_magnet`）。
 *
 * 与 `PicaKeepDownloadService` 同构：本服务只保护进程并展示通知，
 * 真正的 BT 会话在进程级 [MagnetRuntime] 里，Activity 重建不会中断下载。
 * 9527=服务端保活、9528=下载、9529=迁移，本服务固定用 9530。
 */
class PicaKeepMagnetService : Service() {
    companion object {
        const val NOTIFICATION_ID = 9530
        const val CHANNEL_ID = "picakeep_magnet"
        private const val TAG = "PicaKeepMagnet"

        /** 返回 false 表示系统拒绝启动（如 Android 12+ 后台启动限制）。 */
        fun start(context: Context): Boolean {
            val app = context.applicationContext
            val intent = Intent(app, PicaKeepMagnetService::class.java)
            return try {
                if (Build.VERSION.SDK_INT >= 26) {
                    app.startForegroundService(intent)
                } else {
                    app.startService(intent)
                }
                true
            } catch (error: Exception) {
                Log.w(TAG, "Could not start magnet foreground service", error)
                false
            }
        }

        fun stop(context: Context) {
            val app = context.applicationContext
            runCatching { app.stopService(Intent(app, PicaKeepMagnetService::class.java)) }
        }

        fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT >= 26) {
                context.getSystemService(NotificationManager::class.java).createNotificationChannel(
                    NotificationChannel(CHANNEL_ID, "磁力下载", NotificationManager.IMPORTANCE_LOW).apply {
                        description = "应用内 BT 磁力下载进度及后台下载状态"
                        setShowBadge(false)
                    },
                )
            }
        }

        fun buildNotification(context: Context, foreground: Boolean): Notification {
            val model = MagnetRuntime.notificationModel()
            val title: String
            val content: String
            when {
                model.running > 0 -> {
                    title = "磁力下载 · ${model.running} 个任务"
                    val name = model.activeName ?: "磁力任务"
                    content = if (model.totalBytes > 0) {
                        "$name · ${formatBytes(model.doneBytes)}/${formatBytes(model.totalBytes)} · " +
                            speedText(model.downloadSpeed)
                    } else {
                        "$name · 正在获取种子信息"
                    }
                }
                model.errored > 0 -> {
                    title = "磁力下载出错 · ${model.errored} 个任务"
                    content = model.errorMessage ?: "点按查看下载队列"
                }
                model.paused > 0 -> {
                    title = "磁力下载已暂停 · ${model.paused} 个任务"
                    content = model.notice ?: "点按打开应用继续下载"
                }
                model.completed > 0 -> {
                    title = "磁力下载完成 · ${model.completed} 个任务"
                    content = model.notice ?: "点按查看下载队列"
                }
                else -> {
                    title = "磁力下载"
                    content = model.notice ?: "点按查看下载队列"
                }
            }
            val displayContent = if (!model.notice.isNullOrBlank() && model.running > 0) model.notice else content
            val percent = if (model.totalBytes > 0) {
                ((model.doneBytes * 100L) / model.totalBytes).toInt().coerceIn(0, 100)
            } else {
                0
            }
            return NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_stat_download)
                .setContentTitle(title)
                .setContentText(displayContent)
                .setStyle(NotificationCompat.BigTextStyle().bigText(displayContent))
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setOngoing(foreground)
                .setAutoCancel(!foreground)
                .setCategory(NotificationCompat.CATEGORY_PROGRESS)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setContentIntent(routeIntent(context))
                .apply {
                    if (model.running > 0) {
                        setProgress(100, percent, model.totalBytes <= 0)
                    } else {
                        setProgress(0, 0, false)
                    }
                }
                .build()
        }

        private fun routeIntent(context: Context): PendingIntent {
            // 复用下载通知的路由约定：MainActivity 的 DownloadRuntime.captureIntent 会把
            // `queue` 交给 Dart，打开下载管理器。
            val intent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
                putExtra(DownloadRuntime.EXTRA_ROUTE, "queue")
            }
            return PendingIntent.getActivity(
                context,
                NOTIFICATION_ID,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }

        private fun formatBytes(value: Long): String {
            if (value <= 0L) return "0 B"
            return when {
                value >= 1024L * 1024 * 1024 -> String.format(
                    Locale.ROOT,
                    "%.1f GB",
                    value / (1024.0 * 1024 * 1024),
                )
                value >= 1024L * 1024 -> String.format(
                    Locale.ROOT,
                    "%.1f MB",
                    value / (1024.0 * 1024),
                )
                value >= 1024L -> String.format(Locale.ROOT, "%.1f KB", value / 1024.0)
                else -> "$value B"
            }
        }

        private fun speedText(value: Long): String = formatBytes(value) + "/s"
    }

    private val handler = Handler(Looper.getMainLooper())
    private var wakeLock: PowerManager.WakeLock? = null
    private var renewWakeLockAt = 0L
    private var promoted = false
    private var lastDisplayKey: String? = null
    private var lastNotifyAt = 0L
    private var lastActiveAt = 0L
    private val watchdog = object : Runnable {
        override fun run() {
            val model = MagnetRuntime.notificationModel()
            val now = SystemClock.elapsedRealtime()
            if (model.running > 0) {
                lastActiveAt = now
                acquireCpu()
            } else {
                releaseCpu()
                // 无活动任务 90s 后自动停服务，避免幽灵前台通知。
                if (now - lastActiveAt > 90_000) {
                    stopQuietly()
                    return
                }
            }
            handler.postDelayed(this, 30_000)
        }
    }

    override fun onCreate() {
        super.onCreate()
        MagnetRuntime.service = this
        ensureChannel(this)
        lastActiveAt = SystemClock.elapsedRealtime()
        handler.postDelayed(watchdog, 30_000)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        MagnetRuntime.service = this
        try {
            // 必须先 startForeground：Android 14 的 dataSync 要求在 onStartCommand
            // 内 5 秒进入前台；即使任务已瞬间完成也要履行期限。
            val notice = buildNotification(this, true)
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(
                    NOTIFICATION_ID,
                    notice,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                startForeground(NOTIFICATION_ID, notice)
            }
            promoted = true
            applyLatest()
        } catch (error: Exception) {
            Log.w(TAG, "Could not promote magnet foreground service", error)
            stopWithReason("系统暂不允许后台磁力下载，请保持应用打开，或返回前台后继续", pauseTasks = false)
        }
        return START_NOT_STICKY
    }

    fun applyLatest() {
        if (!promoted) return
        val model = MagnetRuntime.notificationModel()
        // 暂停不算「没有任务」：保留前台服务与「已暂停」通知，用户点继续后
        // applyLatest 能直接恢复成下载中；只有完成/出错/清空时才停服务。
        if (model.running == 0 && model.paused == 0) {
            Log.i(
                TAG,
                "service stop: running=${model.running} paused=${model.paused} " +
                    "completed=${model.completed} errored=${model.errored} total=${model.total}",
            )
            releaseCpu()
            stopForeground(STOP_FOREGROUND_DETACH)
            promoted = false
            publishTerminal()
            if (MagnetRuntime.service === this) MagnetRuntime.service = null
            stopSelf()
            return
        }
        acquireCpu()
        lastActiveAt = SystemClock.elapsedRealtime()
        val key = displayKey(model)
        val now = SystemClock.elapsedRealtime()
        if (key == lastDisplayKey) return
        // 进度变化最快每 1s 刷新一次，避免 500ms 轮询把通知刷成高频唤醒。
        if (now - lastNotifyAt < 1000L && lastNotifyAt != 0L) return
        lastDisplayKey = key
        lastNotifyAt = now
        runCatching {
            getSystemService(NotificationManager::class.java).notify(
                NOTIFICATION_ID,
                buildNotification(this, true),
            )
        }
    }

    private fun displayKey(model: MagnetRuntime.MagnetNotificationModel): String = listOf(
        model.running,
        model.paused,
        model.completed,
        model.errored,
        model.total,
        model.activeName,
        model.doneBytes,
        model.totalBytes,
        model.downloadSpeed,
        model.notice,
    ).joinToString("|")

    private fun acquireCpu() {
        val now = SystemClock.elapsedRealtime()
        if (wakeLock?.isHeld == true && now < renewWakeLockAt) return
        try {
            if (wakeLock == null) {
                wakeLock = getSystemService(PowerManager::class.java)
                    .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "PicaKeep:magnet").apply {
                        setReferenceCounted(false)
                    }
            }
            // 非引用计数的 acquire 会在到期前续期；watchdog 负责无任务时停止。
            wakeLock?.acquire(120_000)
            renewWakeLockAt = now + 60_000
        } catch (error: Exception) {
            Log.w(TAG, "Could not acquire magnet wake lock", error)
        }
    }

    private fun releaseCpu() {
        wakeLock?.let { if (it.isHeld) runCatching { it.release() } }
        wakeLock = null
        renewWakeLockAt = 0L
    }

    private fun stopQuietly() {
        releaseCpu()
        if (promoted) {
            stopForeground(STOP_FOREGROUND_DETACH)
            promoted = false
        }
        publishTerminal()
        if (MagnetRuntime.service === this) MagnetRuntime.service = null
        stopSelf()
    }

    private fun stopWithReason(message: String, pauseTasks: Boolean) {
        if (MagnetRuntime.service !== this) return
        MagnetRuntime.notice = message
        if (pauseTasks) MagnetRuntime.pauseAllForServiceTimeout(message)
        releaseCpu()
        if (promoted) {
            stopForeground(STOP_FOREGROUND_DETACH)
            promoted = false
        }
        publishTerminal()
        if (MagnetRuntime.service === this) MagnetRuntime.service = null
        stopSelf()
    }

    private fun publishTerminal() {
        val model = MagnetRuntime.notificationModel()
        runCatching {
            val manager = getSystemService(NotificationManager::class.java)
            if (model.total == 0) {
                manager.cancel(NOTIFICATION_ID)
            } else {
                // 通知权限被拒绝不能阻断下载。
                manager.notify(NOTIFICATION_ID, buildNotification(this, false))
            }
        }
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        Log.i(TAG, "magnet foreground service timeout")
        stopWithReason(
            "系统后台下载时限已到，磁力任务已暂停，请回到应用后继续下载",
            pauseTasks = true,
        )
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // 应用被划掉不杀会话：MagnetRuntime 在进程级，服务继续保护进程。
        Log.i(TAG, "task removed, magnet session keeps running")
        MagnetRuntime.showNotice("应用已从最近任务移除，磁力下载仍在后台继续")
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        releaseCpu()
        if (MagnetRuntime.service === this) MagnetRuntime.service = null
        // 不要在这里移除已 detach、可手动划掉的终态通知。
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
