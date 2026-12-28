package shiki.picakeep

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.PersistableBundle
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.FlutterInjector
import io.flutter.plugin.common.MethodChannel

/** Periodic work is scoped to one source. JobScheduler applies its own delay and
 * power policy; no exact daily execution is promised. Dart rechecks permission,
 * credentials and account-day idempotence before any account request. */
class ComicSourceCheckInJobService : JobService() {
    private val engines = mutableMapOf<Int, FlutterEngine>()

    override fun onStartJob(params: JobParameters): Boolean {
        val key = params.extras.getString("sourceKey") ?: return false
        val loader = FlutterInjector.instance().flutterLoader()
        loader.startInitialization(applicationContext)
        loader.ensureInitializationComplete(applicationContext, null)
        val engine = FlutterEngine(applicationContext)
        engines[params.jobId] = engine
        MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "ready" -> result.success(key)
                "done" -> {
                    result.success(null)
                    jobFinished(params, false)
                    engines.remove(params.jobId)?.destroy()
                }
                else -> result.notImplemented()
            }
        }
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(
            loader.findAppBundlePath(),
            "package:picakeep/foundation/comic_source_preferences.dart",
            "comicSourceCheckInBackground",
        ))
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        engines.remove(params.jobId)?.destroy()
        return true
    }

    override fun onDestroy() {
        engines.values.forEach { it.destroy() }
        engines.clear()
        super.onDestroy()
    }

    companion object {
        const val CHANNEL = "picakeep/comic_source_check_in"
        private fun jobId(key: String): Int = when (key) {
            "picacg" -> 580580
            "jm" -> 580581
            else -> throw IllegalArgumentException("Unsupported check-in source")
        }
        fun schedule(context: Context, key: String) {
            val scheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
            val id = jobId(key)
            if (scheduler.allPendingJobs.any { it.id == id }) return
            val extras = PersistableBundle().apply { putString("sourceKey", key) }
            val info = JobInfo.Builder(id, ComponentName(context, ComicSourceCheckInJobService::class.java))
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setPeriodic(24L * 60 * 60 * 1000)
                .setPersisted(true)
                .setExtras(extras)
                .build()
            check(scheduler.schedule(info) == JobScheduler.RESULT_SUCCESS) { "Unable to register periodic task" }
        }
        fun cancel(context: Context, key: String) {
            (context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler).cancel(jobId(key))
        }
    }
}
