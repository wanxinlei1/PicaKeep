package shiki.picakeep

import android.app.Activity
import android.app.Dialog
import android.content.Context
import android.content.res.Configuration
import android.graphics.Typeface
import android.net.Uri
import android.net.http.SslError
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.ContextThemeWrapper
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.Window
import android.view.WindowManager
import android.webkit.ConsoleMessage
import android.webkit.CookieManager
import android.webkit.HttpAuthHandler
import android.webkit.PermissionRequest
import android.webkit.RenderProcessGoneDetail
import android.webkit.SslErrorHandler
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayInputStream
import java.net.URI
import java.util.Locale

/** Visible, bounded website verification only; never downloads or installs a file. */
class AppUpdateBrowserBridge private constructor(
    private var activity: Activity?,
    messenger: BinaryMessenger,
) : AutoCloseable {
    companion object {
        private const val CHANNEL = "shiki.picakeep/app_update_browser"
        private const val FAILURE = "app_update_browser_failed"
        private const val CANCELLED = "verification_cancelled"
        private const val TIMEOUT = "verification_timeout"
        private const val LIMIT = 16384
        private const val TAG = "PicaKeepUpdate"
        private val control = Regex("[\\p{Cc}]")

        fun connect(activity: Activity, messenger: BinaryMessenger) =
            AppUpdateBrowserBridge(activity, messenger)

        private fun trusted(raw: String, referer: Boolean = false): Uri? =
            if (raw.isEmpty() || raw.length > LIMIT || control.containsMatchIn(raw)) null else try {
            val parsed = URI(raw)
            val host = parsed.host?.lowercase(Locale.ROOT) ?: ""
            val allowed = listOf("dmpdmp.com", "lanosso.com").any {
                host == it || host.endsWith(".$it")
            } || (referer && host == "lingyusheng.lanzoul.com")
            // Lanoss CDNs hand off downloads on non-443 ports (observed :446);
            // https + trusted host is the security boundary, not the port.
            if (parsed.scheme != "https" || parsed.rawUserInfo != null ||
                parsed.port == 0 || !allowed ||
                parsed.rawAuthority?.endsWith(":") == true) null
            else Uri.parse(parsed.toASCIIString()).takeIf { it.toString().length <= LIMIT }
        } catch (_: Exception) { null }

        private fun header(value: Any?, limit: Int = LIMIT): String? =
            (value as? String)?.takeIf {
                it.isNotEmpty() && it.length <= limit && !control.containsMatchIn(it)
            }
    }

    private class Session(
        val id: String,
        val initial: Uri,
        val userAgent: String,
        val cookies: List<String>,
        var lastDocument: Uri,
        var result: MethodChannel.Result?,
    ) {
        private val startedAt = System.currentTimeMillis()
        var committed: String? = null
        var webView: WebView? = null
        var dialog: Dialog? = null
        var timeout: Runnable? = null

        fun elapsedMs() = System.currentTimeMillis() - startedAt
    }

    private val handler = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(messenger, CHANNEL) // Default platform/UI queue.
    @Volatile private var active: Session? = null
    private var closed = false

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "verify" -> verify(call.arguments, result)
                "cancel" -> {
                    val id = (call.arguments as? Map<*, *>)?.get("id") as? String
                    if (!validId(id)) {
                        result.error(FAILURE, "网页验证请求无效，请重试", null)
                    } else {
                        active?.takeIf { it.id == id }?.let {
                            fail(it, CANCELLED, "已取消蓝奏云网页验证")
                        }
                        result.success(null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun validId(id: String?) = id != null && id.isNotBlank() &&
        id.length <= 128 && !control.containsMatchIn(id)

    private fun verify(arguments: Any?, result: MethodChannel.Result) {
        val owner = activity
        if (closed || owner == null || owner.isFinishing || owner.isDestroyed) {
            result.error(CANCELLED, "页面已关闭，网页验证已取消", null)
            return
        }
        if (active != null) {
            result.error(FAILURE, "已有网页验证正在进行，请先完成或取消", null)
            return
        }
        val args = arguments as? Map<*, *>
        val id = args?.get("id") as? String
        val initial = (args?.get("url") as? String)?.let { trusted(it) }
        val input = args?.get("headers") as? Map<*, *>
        val headers = mutableMapOf<String, String>()
        if (input != null) {
            for ((key, value) in input) {
                val name = (key as? String)?.lowercase(Locale.ROOT)
                val text = header(value)
                if (name == null || name !in listOf("user-agent", "referer", "cookie") || text == null ||
                    headers.containsKey(name)) {
                    result.error(FAILURE, "网页验证请求头无效，请重新获取下载链接", null)
                    return
                }
                headers[name] = text
            }
        }
        val ua = headers["user-agent"]
        val referer = headers["referer"]?.let { trusted(it, referer = true) }
        if (!validId(id) || initial == null || referer == null || ua == null ||
            ua.length > 1024 || !ua.contains("Windows", ignoreCase = true) ||
            ua.contains("Mobile", ignoreCase = true) || ua.contains("Android", ignoreCase = true)) {
            result.error(FAILURE, "网页验证参数无效，请重新获取下载链接", null)
            return
        }
        val cookies = headers["cookie"]?.split(';')?.map { it.trim() } ?: emptyList()
        if (cookies.size > 64 || cookies.any {
                val equals = it.indexOf('=')
                equals <= 0 || !Regex("[!#$%&'*+.^_`|~0-9A-Za-z-]+").matches(it.substring(0, equals))
            }) {
            result.error(FAILURE, "网页验证Cookie无效，请重新获取下载链接", null)
            return
        }
        val session = Session(id!!, initial, ua, cookies, referer, result)
        active = session
        try {
            show(owner, session)
            session.timeout = Runnable {
                fail(session, TIMEOUT, "蓝奏云网页验证超时，请重试或使用浏览器下载", "watchdog_40s")
            }
                .also { handler.postDelayed(it, 40000L) }
            val cookieManager = CookieManager.getInstance()
            cookieManager.setAcceptCookie(true)
            cookieManager.setAcceptThirdPartyCookies(session.webView!!, false)
            if (cookies.isEmpty()) {
                load(session)
            } else {
                var remaining = cookies.size
                for (cookie in cookies) {
                    // Cookie header pairs are separate Set-Cookie calls, scoped to initial URL.
                    cookieManager.setCookie(initial.toString(), "$cookie; Path=/; Secure") { accepted ->
                        if (active === session) {
                            if (!accepted) fail(session, FAILURE, "无法准备网页验证，请重试或使用浏览器下载", "cookie_rejected")
                            else if (--remaining == 0) load(session)
                        }
                    }
                }
            }
        } catch (_: Exception) {
            fail(session, FAILURE, "无法打开系统网页验证，请启用系统WebView或使用浏览器下载", "webview_create")
        }
    }

    private fun load(session: Session) {
        if (active === session) {
            try {
                session.webView?.loadUrl(session.initial.toString(),
                    mapOf("Referer" to session.lastDocument.toString()))
            } catch (_: Exception) {
                fail(session, FAILURE, "无法加载蓝奏云验证页面，请重试或使用浏览器下载", "load_url")
            }
        }
    }

    @Suppress("SetJavaScriptEnabled", "DEPRECATION")
    private fun show(owner: Activity, session: Session) {
        val dark = owner.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK ==
            Configuration.UI_MODE_NIGHT_YES
        val theme = if (dark) android.R.style.Theme_Material_Dialog_Alert
            else android.R.style.Theme_Material_Light_Dialog_Alert
        val context = ContextThemeWrapper(owner, theme)
        fun dp(value: Int) = (value * context.resources.displayMetrics.density + .5f).toInt()
        val dialog = Dialog(context).also { session.dialog = it }
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)
        dialog.setTitle("蓝奏云网页验证")
        val root = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(16), dp(16), dp(8))
            fitsSystemWindows = true
        }
        val surface = context.obtainStyledAttributes(intArrayOf(android.R.attr.colorBackground))
        val background = try { surface.getColor(0, 0) } finally { surface.recycle() }
        root.setBackgroundColor(background)
        val instructions = object : ScrollView(context) {
            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                val capped = if (View.MeasureSpec.getMode(heightMeasureSpec) == View.MeasureSpec.UNSPECIFIED)
                    heightMeasureSpec else View.MeasureSpec.makeMeasureSpec(
                        (View.MeasureSpec.getSize(heightMeasureSpec) / 3).coerceAtLeast(dp(48)),
                        View.MeasureSpec.AT_MOST)
                super.onMeasure(widthMeasureSpec, capped)
            }
        }
        val words = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        words.addView(TextView(context).apply {
            text = "蓝奏云网页验证"
            textSize = 20f
            setTypeface(typeface, Typeface.BOLD)
            if (Build.VERSION.SDK_INT >= 28) isAccessibilityHeading = true
        })
        words.addView(TextView(context).apply {
            text = "正在完成蓝奏云验证，成功后自动继续下载；需要点选时可在此完成"
            textSize = 16f
            setPadding(0, dp(8), 0, dp(12))
        })
        instructions.addView(words)
        root.addView(instructions, LinearLayout.LayoutParams(-1, -2))
        val progress = ProgressBar(context, null, android.R.attr.progressBarStyleHorizontal).apply {
            isIndeterminate = true
        }
        root.addView(progress, LinearLayout.LayoutParams(-1, dp(4)))
        val web = WebView(context).also { session.webView = it }
        web.setBackgroundColor(background)
        web.settings.apply {
            userAgentString = session.userAgent
            javaScriptEnabled = true // Normal website JS only, no native interface or injection.
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            allowFileAccessFromFileURLs = false
            allowUniversalAccessFromFileURLs = false
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            javaScriptCanOpenWindowsAutomatically = false
            setSupportMultipleWindows(true) // onCreateWindow rejects all popup requests.
            setSupportZoom(true)
            builtInZoomControls = true
            displayZoomControls = false
            useWideViewPort = true
            loadWithOverviewMode = true
            setGeolocationEnabled(false)
            mediaPlaybackRequiresUserGesture = true
            if (Build.VERSION.SDK_INT >= 26) safeBrowsingEnabled = true
            if (Build.VERSION.SDK_INT >= 33) isAlgorithmicDarkeningAllowed = true
        }
        for (name in listOf("searchBoxJavaBridge_", "accessibility", "accessibilityTraversal")) {
            web.removeJavascriptInterface(name)
        }
        web.webChromeClient = object : WebChromeClient() {
            override fun onCreateWindow(view: WebView?, isDialog: Boolean, isUserGesture: Boolean,
                resultMsg: android.os.Message?) = false
            override fun onPermissionRequest(request: PermissionRequest?) { request?.deny() }
            override fun onConsoleMessage(consoleMessage: ConsoleMessage?) = true
        }
        web.webViewClient = client(session, progress)
        web.setDownloadListener { url, _, _, _, _ -> download(session, url) }
        root.addView(web, LinearLayout.LayoutParams(-1, 0, 1f))
        root.addView(Button(context).apply {
            text = "取消验证"
            isAllCaps = false
            minHeight = dp(48)
            minWidth = dp(96)
            setOnClickListener { fail(session, CANCELLED, "已取消蓝奏云网页验证") }
        }, LinearLayout.LayoutParams(-2, -2).apply {
            gravity = Gravity.END
            topMargin = dp(8)
        })
        dialog.setContentView(root)
        dialog.setCancelable(true)
        dialog.setCanceledOnTouchOutside(false)
        dialog.setOnCancelListener { fail(session, CANCELLED, "已取消蓝奏云网页验证") }
        dialog.show()
        dialog.window?.apply {
            setLayout(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
            setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        }
    }

    private fun client(session: Session, progress: ProgressBar) = object : WebViewClient() {
        private fun navigation(raw: String?): Boolean {
            if (active !== session) return true
            if (raw != null && trusted(raw) != null) return false
            fail(session, FAILURE, "网页验证遇到不受支持的跳转，请使用浏览器下载",
                "navigation_untrusted_${registrable(raw)}")
            return true
        }

        /** Shape only: scheme, port, ASCII-ness and last two host labels. */
        private fun registrable(raw: String?): String {
            if (raw == null) return "null"
            val ascii = raw.all { it.code in 0x21..0x7e }
            val parsed = runCatching { URI(raw) }.getOrNull()
                ?: return "parsefail_ascii=$ascii"
            val labels = (parsed.host ?: "").lowercase(Locale.ROOT)
                .split('.').filter { it.isNotEmpty() }
            val host = if (labels.size >= 2) labels.takeLast(2).joinToString(".") else "single"
            return "${parsed.scheme}_${parsed.port}_${host}_ascii=$ascii"
        }
        override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest): Boolean =
            if (request.isForMainFrame) navigation(request.url.toString())
            else request.url.scheme in listOf("file", "content", "http", "intent")
        @Deprecated("Legacy platform callback")
        override fun shouldOverrideUrlLoading(view: WebView?, url: String?) = navigation(url)
        override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest): WebResourceResponse? {
            val blocked = request.url.scheme in listOf("file", "content", "http", "intent") ||
                (request.isForMainFrame && trusted(request.url.toString()) == null)
            if (!blocked) return null
            if (request.isForMainFrame) handler.post {
                fail(session, FAILURE, "网页验证遇到不受支持的跳转，请使用浏览器下载", "intercept_main_frame")
            }
            return WebResourceResponse("text/plain", "UTF-8", 403, "Forbidden", emptyMap(),
                ByteArrayInputStream(ByteArray(0)))
        }
        override fun onPageStarted(view: WebView?, url: String?, favicon: android.graphics.Bitmap?) {
            if (!navigation(url)) {
                android.util.Log.i(TAG, "page_started elapsed_ms=${session.elapsedMs()}")
                session.committed = null
                progress.visibility = View.VISIBLE
            }
        }
        override fun onPageCommitVisible(view: WebView?, url: String?) {
            if (active === session && url != null && trusted(url) != null) session.committed = url
        }
        override fun onPageFinished(view: WebView?, url: String?) {
            if (active !== session || url == null) return
            if (session.committed == url && view?.url == url) {
                trusted(url)?.let { session.lastDocument = it }
            }
            android.util.Log.i(TAG,
                "page_finished elapsed_ms=${session.elapsedMs()} committed=${session.committed != null}")
            progress.visibility = View.INVISIBLE
        }
        override fun onReceivedSslError(view: WebView?, ssl: SslErrorHandler, error: SslError?) {
            ssl.cancel()
            fail(session, FAILURE, "网页验证证书无效，请稍后重试或使用浏览器下载", "ssl_error")
        }
        override fun onReceivedError(view: WebView?, request: WebResourceRequest, error: WebResourceError?) {
            if (request.isForMainFrame) {
                fail(session, FAILURE, "网页验证网络失败，请重试或使用浏览器下载",
                    "network_error_${error?.errorCode}")
            }
        }
        override fun onReceivedHttpError(view: WebView?, request: WebResourceRequest, response: WebResourceResponse?) {
            if (request.isForMainFrame) {
                fail(session, FAILURE, "网页验证暂时不可用，请稍后重试或使用浏览器下载",
                    "http_error_${response?.statusCode}")
            }
        }
        override fun onReceivedHttpAuthRequest(view: WebView?, auth: HttpAuthHandler, host: String?, realm: String?) {
            auth.cancel()
        }
        override fun onRenderProcessGone(view: WebView?, detail: RenderProcessGoneDetail?): Boolean {
            fail(session, FAILURE, "系统网页组件已结束，请重试或使用浏览器下载", "render_process_gone")
            return true
        }
    }

    private fun download(session: Session, raw: String?) {
        if (active !== session) return
        try {
            val url = raw?.let { trusted(it) }
            val referer = trusted(session.lastDocument.toString(), referer = true)
            if (url == null || referer == null) {
                fail(session, FAILURE, "网页未提供受信下载链接，请使用浏览器下载", "download_untrusted")
                return
            }
            val headers = mutableMapOf("User-Agent" to session.userAgent, "Referer" to referer.toString())
            val cookie = CookieManager.getInstance().getCookie(url.toString())
            if (!cookie.isNullOrEmpty()) {
                if (header(cookie) == null) {
                    fail(session, FAILURE, "网页验证凭据无效，请重新获取下载链接", "download_cookie")
                    return
                }
                headers["Cookie"] = cookie
            }
            finish(session, mapOf("url" to url.toString(), "headers" to headers), null, null)
        } catch (_: Exception) {
            fail(session, FAILURE, "无法完成网页验证，请重试或使用浏览器下载", "download_exception")
        }
    }

    /** Stage names are fixed literals; URLs, cookies and bodies never reach logs. */
    private fun fail(session: Session, code: String, message: String, stage: String = "unknown") {
        android.util.Log.i(TAG, "browser_verify_fail code=$code stage=$stage")
        finish(session, null, code, message)
    }

    private fun finish(session: Session, payload: Map<String, Any>?, code: String?, message: String?) {
        if (active !== session) return
        active = null
        val result = session.result
        session.result = null
        session.timeout?.let { handler.removeCallbacks(it) }
        session.timeout = null
        session.dialog?.let { dialog ->
            runCatching { dialog.setOnCancelListener(null); dialog.dismiss() }
        }
        session.dialog = null
        session.webView?.let { web ->
            // Renderer failure must not prevent releasing other resources or replying once.
            runCatching { web.setDownloadListener(null) }
            runCatching { web.webChromeClient = null }
            runCatching { web.webViewClient = WebViewClient() }
            runCatching { web.stopLoading() }
            runCatching { (web.parent as? ViewGroup)?.removeView(web) }
            runCatching { web.onPause() }
            runCatching { web.removeAllViews() }
            runCatching { web.destroy() }
        }
        session.webView = null
        // System WebView may persist normal site cookies. Never clear its global store/cache.
        if (code == null) android.util.Log.i(TAG, "browser_verify_ok elapsed_ms=${session.elapsedMs()}")
        runCatching {
            if (code != null) result?.error(code, message, null) else result?.success(payload)
        }
    }

    override fun close() {
        if (closed) return
        closed = true
        active?.let { fail(it, CANCELLED, "页面已关闭，网页验证已取消", "activity_closed") }
        channel.setMethodCallHandler(null)
        handler.removeCallbacksAndMessages(null)
        activity = null
    }
}
