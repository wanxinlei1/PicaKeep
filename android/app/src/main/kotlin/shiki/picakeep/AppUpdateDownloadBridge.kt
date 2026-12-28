package shiki.picakeep

import android.app.DownloadManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.io.IOException
import java.util.UUID

/** One independent system download; never touches the comic download runtime. */
object AppUpdateDownloadBridge {
    private const val CHANNEL = "shiki.picakeep/app_update_download"
    private const val PREFERENCES = "app_update_download_bridge"
    private const val APK_MIME = "application/vnd.android.package-archive"
    private val lock = Any()

    fun connect(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        // Serial background handling keeps the small query/header read off UI.
        MethodChannel(messenger, CHANNEL, StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue())
            .setMethodCallHandler { call, result ->
                synchronized(lock) {
                    try {
                        when (call.method) {
                            "status" -> result.success(status(app))
                            "start" -> result.success(start(app, call.arguments))
                            "cancel" -> result.success(cancel(app))
                            "install" -> result.success(install(app))
                            "showDownloads" -> {
                                app.startActivity(Intent(DownloadManager.ACTION_VIEW_DOWNLOADS)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                                result.success(null)
                            }
                            else -> result.notImplemented()
                        }
                    } catch (error: BridgeFailure) {
                        result.error(error.code, error.message, null)
                    } catch (_: ActivityNotFoundException) {
                        result.error("downloads_ui_unavailable", "无法打开系统下载列表，请在系统文件管理器中查看", null)
                    } catch (_: SecurityException) {
                        result.error("download_permission_denied", "系统拒绝访问更新下载，请检查下载管理器权限或改用浏览器下载", null)
                    } catch (_: IllegalStateException) {
                        result.error("download_manager_unavailable", "系统下载管理器不可用，请在系统设置中启用后重试", null)
                    } catch (_: IllegalArgumentException) {
                        result.error("invalid_download", "下载参数无效或系统不支持该链接，请重新获取下载链接", null)
                    } catch (_: Exception) {
                        result.error("download_failed", "更新下载操作失败，请重试或改用浏览器下载", null)
                    }
                }
            }
    }

    private class BridgeFailure(val code: String, message: String) : RuntimeException(message)

    private fun preferences(context: Context) =
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    private fun manager(context: Context): DownloadManager {
        // Some ROMs disable the provider while DOWNLOAD_SERVICE still exists.
        val provider = try {
            context.packageManager.getApplicationInfo("com.android.providers.downloads", 0)
        } catch (_: PackageManager.NameNotFoundException) {
            null // OEM provider names/visibility can differ; let the query decide.
        }
        if (provider != null && !provider.enabled) {
            throw BridgeFailure("download_manager_unavailable", "系统下载管理器已停用，请在系统设置中启用后重试")
        }
        return context.getSystemService(Context.DOWNLOAD_SERVICE) as? DownloadManager
            ?: throw BridgeFailure("download_manager_unavailable", "系统下载管理器不可用，请改用浏览器下载")
    }

    private fun snapshot(
        state: String,
        received: Long = 0L,
        total: Long = 0L,
        fileName: String = "",
        path: String? = null,
        message: String? = null,
    ): Map<String, Any?> = mapOf(
        "state" to state,
        "received" to received.coerceAtLeast(0L),
        "total" to total.coerceAtLeast(0L),
        "fileName" to fileName,
        "path" to path,
        "message" to message,
    )

    private fun forget(context: Context) {
        // This preference file belongs solely to this bridge, not comic tasks.
        preferences(context).edit().clear().commit()
    }

    private fun status(context: Context): Map<String, Any?> {
        val prefs = preferences(context)
        val id = prefs.getLong("id", -1L)
        if (id < 0L) return snapshot("idle")
        val downloads = manager(context)
        val name = prefs.getString("fileName", "") ?: ""
        val path = prefs.getString("path", null)
        val cursor = downloads.query(DownloadManager.Query().setFilterById(id))
            ?: throw BridgeFailure("download_query_failed", "无法读取系统下载状态，请稍后重试")
        return cursor.use {
            if (!it.moveToFirst()) {
                forget(context)
                return@use snapshot("idle")
            }
            val state = it.getInt(it.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS))
            val received = it.getLong(it.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR))
            val total = it.getLong(it.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES))
            val reason = it.getInt(it.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON))
            when (state) {
                DownloadManager.STATUS_PENDING -> snapshot("pending", received, total, name, path, "等待系统开始下载")
                DownloadManager.STATUS_RUNNING -> snapshot("running", received, total, name, path)
                DownloadManager.STATUS_PAUSED -> snapshot("paused", received, total, name, path, when (reason) {
                    DownloadManager.PAUSED_WAITING_FOR_NETWORK -> "等待网络连接"
                    DownloadManager.PAUSED_QUEUED_FOR_WIFI -> "等待可用网络，系统下载管理器已暂停"
                    DownloadManager.PAUSED_WAITING_TO_RETRY -> "网络暂时不可用，系统将自动重试"
                    else -> "系统已暂停下载，可在系统下载列表中查看"
                })
                DownloadManager.STATUS_SUCCESSFUL -> {
                    val uri = downloads.getUriForDownloadedFile(id)
                    val valid = if (uri == null) null else apkHeader(context, uri)
                    when (valid) {
                        true -> snapshot("finished", received, total, name, path)
                        false -> {
                            // A CDN challenge/HTML page is not an APK. Remove
                            // only our own invalid task/file and permit retry.
                            downloads.remove(id)
                            forget(context)
                            snapshot("failed", received, total, name, null,
                                "下载内容不是 APK 文件，请重新获取下载链接后重试")
                        }
                        null -> snapshot("failed", received, total, name, path,
                            "无法读取已下载文件，请在系统下载列表中检查或重新下载")
                    }
                }
                else -> snapshot("failed", received, total, name, path, when (reason) {
                    DownloadManager.ERROR_INSUFFICIENT_SPACE -> "存储空间不足，请清理后重试"
                    DownloadManager.ERROR_DEVICE_NOT_FOUND -> "下载存储位置不可用，请检查存储后重试"
                    DownloadManager.ERROR_FILE_ALREADY_EXISTS -> "下载目标已存在，请重新下载"
                    DownloadManager.ERROR_CANNOT_RESUME -> "下载中断且无法续传，请重新下载"
                    else -> "更新下载失败，请重新获取下载链接或打开系统下载列表查看"
                })
            }
        }
    }

    // Reads only four local bytes, not an archive or a network response.
    private fun apkHeader(context: Context, uri: Uri): Boolean? = try {
        context.contentResolver.openInputStream(uri)?.use { input ->
            val bytes = ByteArray(4)
            var count = 0
            while (count < bytes.size) {
                val read = input.read(bytes, count, bytes.size - count)
                if (read <= 0) break
                count += read
            }
            count == 4 && bytes[0] == 0x50.toByte() && bytes[1] == 0x4b.toByte() &&
                bytes[2] == 0x03.toByte() && bytes[3] == 0x04.toByte()
        }
    } catch (_: IOException) {
        null
    }

    private fun start(context: Context, arguments: Any?): Map<String, Any?> {
        val current = status(context)
        if (current["state"] in listOf("pending", "running", "paused")) return current
        val args = arguments as? Map<*, *>
            ?: throw BridgeFailure("invalid_arguments", "更新下载参数无效")
        val url = (args["url"] as? String)?.trim()
            ?: throw BridgeFailure("invalid_url", "缺少更新下载链接，请重新检查更新")
        val uri = Uri.parse(url)
        if (!uri.scheme.equals("https", ignoreCase = true) || uri.host.isNullOrEmpty() ||
            uri.encodedAuthority?.contains('@') == true || Regex("[\\p{Cc}]").containsMatchIn(url)) {
            throw BridgeFailure("invalid_url", "更新下载只支持有效的 HTTPS 直链")
        }
        val rawName = args["fileName"] as? String
            ?: throw BridgeFailure("invalid_file_name", "缺少安装包文件名，请重新检查更新")
        val name = safeFileName(rawName)
        val request = DownloadManager.Request(uri)
            .setTitle("PicaKeep 更新下载")
            .setDescription(name)
            .setMimeType(APK_MIME)
            .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
        val headers = args["headers"]
        if (headers != null) {
            if (headers !is Map<*, *>) throw BridgeFailure("invalid_headers", "更新下载请求头无效")
            val allowed = mapOf("user-agent" to "User-Agent", "referer" to "Referer", "cookie" to "Cookie")
            headers.forEach { (key, value) ->
                val header = (key as? String)?.lowercase()?.let { allowed[it] }
                if (header == null || value !is String || value.length > 16384 ||
                    Regex("[\\p{Cc}]").containsMatchIn(value)) {
                    throw BridgeFailure("invalid_headers", "更新下载仅允许有效的 User-Agent、Referer、Cookie 请求头")
                }
                request.addRequestHeader(header, value)
            }
        }
        val target = setDestination(context, request, name)
        val downloads = manager(context)
        val id = downloads.enqueue(request)
        // Persist only our id and local filename/path, never URL or headers.
        if (!preferences(context).edit().putLong("id", id).putString("fileName", name)
                .putString("path", target.absolutePath).commit()) {
            downloads.remove(id)
            throw BridgeFailure("download_save_failed", "无法保存更新下载任务，请稍后重试")
        }
        return status(context)
    }

    private fun safeFileName(raw: String): String {
        val leaf = raw.substringBefore('?').substringBefore('#')
            .substringAfterLast('/').substringAfterLast('\\')
            .replace(Regex("[\\p{Cc}\\p{Cf}<>:\"|*]"), "").trim()
        val stem = (if (leaf.endsWith(".apk", ignoreCase = true)) leaf.dropLast(4) else leaf)
            .take(64).trim(' ', '.')
        return "${stem.ifEmpty { "PicaKeep-update" }}.apk"
    }

    @Suppress("DEPRECATION")
    private fun setDestination(context: Context, request: DownloadManager.Request, name: String): File {
        val uniqueName = "${System.currentTimeMillis()}-${UUID.randomUUID().toString().take(8)}-$name"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // Let DownloadProvider create/manage this public destination under
            // scoped storage; do not mkdir it ourselves or silently use app files.
            request.setDestinationInExternalPublicDir(Environment.DIRECTORY_DOWNLOADS, "PicaKeep/$uniqueName")
            return File(File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "PicaKeep"), uniqueName)
        }
        val root = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
            ?: throw BridgeFailure("download_directory_unavailable", "更新下载存储位置不可用，请改用浏览器下载")
        val directory = File(root, "updates")
        if ((!directory.isDirectory && !directory.mkdirs()) || !directory.isDirectory) {
            throw BridgeFailure("download_directory_unavailable", "无法创建更新下载目录，请检查存储空间或改用浏览器下载")
        }
        return File(directory, uniqueName).also { request.setDestinationUri(Uri.fromFile(it)) }
    }

    /** Opens system confirmation only; never reports that installation succeeded. */
    private fun install(context: Context): Map<String, Boolean> {
        try {
            val current = status(context)
            if (current["state"] != "finished") {
                throw BridgeFailure("update_not_ready", "更新包尚未下载完成或已不可用，请重新下载后再安装")
            }
            // Resolve only the bridge-owned task. Never accept a Dart path/URL.
            val id = preferences(context).getLong("id", -1L)
            val uri = if (id >= 0L) manager(context).getUriForDownloadedFile(id) else null
            if (uri == null || uri.scheme != "content" || apkHeader(context, uri) != true) {
                throw BridgeFailure("update_file_unavailable", "无法读取有效更新包，请重新下载或在系统下载列表中查看")
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                !context.packageManager.canRequestPackageInstalls()) {
                context.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:${context.packageName}"))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                // Returning from settings does not install; the user must tap again.
                return mapOf("permissionRequired" to true)
            }
            val intent = Intent(Intent.ACTION_VIEW)
                .setDataAndType(uri, APK_MIME)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            intent.clipData = ClipData.newRawUri("PicaKeep 更新包", uri)
            context.startActivity(intent)
            return mapOf("permissionRequired" to false)
        } catch (_: ActivityNotFoundException) {
            throw BridgeFailure("install_ui_unavailable", "无法打开系统安装或授权页面，请在系统下载列表中手动打开安装包")
        } catch (_: SecurityException) {
            throw BridgeFailure("install_permission_denied", "系统拒绝安装请求，请检查安装未知应用权限后重试")
        }
    }

    private fun cancel(context: Context): Map<String, Any?> {
        val id = preferences(context).getLong("id", -1L)
        if (id >= 0L) {
            val downloads = manager(context)
            val cursor = downloads.query(DownloadManager.Query().setFilterById(id))
                ?: throw BridgeFailure("download_query_failed", "无法读取系统下载状态，请稍后重试")
            val finished = cursor.use {
                it.moveToFirst() && it.getInt(it.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS)) ==
                    DownloadManager.STATUS_SUCCESSFUL
            }
            // Clearing a finished reference must not delete the completed APK.
            if (!finished) downloads.remove(id)
        }
        forget(context)
        return snapshot("idle")
    }
}
