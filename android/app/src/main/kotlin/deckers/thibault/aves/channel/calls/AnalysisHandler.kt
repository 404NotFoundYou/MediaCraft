package deckers.thibault.aves.channel.calls

import android.app.ActivityManager
import android.content.Context
import android.content.ContextWrapper
import android.util.Log
import androidx.core.app.ComponentActivity
import androidx.core.content.edit
import androidx.lifecycle.LifecycleOwner
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.workDataOf
import deckers.thibault.aves.AnalysisWorker
import deckers.thibault.aves.utils.LogUtils
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.util.UUID

class AnalysisHandler<T>(private val activity: T, private val onAnalysisCompleted: () -> Unit) : MethodChannel.MethodCallHandler
        where T : ContextWrapper,
              T : LifecycleOwner {
    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "registerCallback" -> Coresult.safe(call, result, ::registerCallback)
            "startAnalysis" -> ioScope.launch { Coresult.safe(call, result, ::startAnalysis) }
            else -> result.notImplemented()
        }
    }

    private fun registerCallback(call: MethodCall, result: MethodChannel.Result) {
        val callbackHandle = call.argument<Number>("callbackHandle")?.toLong()
        if (callbackHandle == null) {
            result.error("registerCallback-args", "missing arguments", null)
            return
        }

        val preferences = activity.getSharedPreferences(AnalysisWorker.SHARED_PREFERENCES_KEY, Context.MODE_PRIVATE)
        preferences.edit {
            putLong(AnalysisWorker.PREF_CALLBACK_HANDLE_KEY, callbackHandle)
        }
        result.success(true)
    }

    private fun startAnalysis(call: MethodCall, result: MethodChannel.Result) {
        val force = call.argument<Boolean>("force")
        if (force == null) {
            result.error("startAnalysis-args", "missing arguments", null)
            return
        }

        val activityManager = activity.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        val runningAppProcesses = activityManager?.runningAppProcesses
        if (runningAppProcesses != null) {
            val importance = runningAppProcesses[0].importance
            if (importance < ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND) {
                // the app is in the background
                result.error("startAnalysis-background", "app is in the background (process importance=$importance)", null)
                return
            }
        }

        val manager = WorkManager.getInstance(activity)
        val entryIds = call.argument<List<Int>>("entryIds")
        // WorkManager limits Data to 10 KiB. Store large selections under the request's
        // own key; KEEP can decline a new job while the previous one is starting.
        val scope = if (entryIds == null) "" else "${AnalysisWorker.PREF_ENTRY_IDS_KEY}:${UUID.randomUUID()}"
        val preferences = activity.getSharedPreferences(AnalysisWorker.SHARED_PREFERENCES_KEY, Context.MODE_PRIVATE)
        val work = OneTimeWorkRequestBuilder<AnalysisWorker>().setInputData(
            workDataOf(AnalysisWorker.KEY_FORCE to force, AnalysisWorker.KEY_SCOPE to scope),
        ).build()
        val accepted = AnalysisQueue.enqueueIfIdle(
            isBusy = { manager.getWorkInfosForUniqueWork(ANALYSIS_WORK_NAME).get().any { !it.state.isFinished } },
        ) {
            // No active or retryable job owns these leftovers from a cancellation or process death.
            val editor = preferences.edit()
            preferences.all.keys.filter { it.startsWith("${AnalysisWorker.PREF_ENTRY_IDS_KEY}:") }.forEach { editor.remove(it) }
            if (entryIds != null) editor.putStringSet(scope, entryIds.map { it.toString() }.toSet())
            check(editor.commit())
            manager.enqueueUniqueWork(ANALYSIS_WORK_NAME, ExistingWorkPolicy.KEEP, work).result.get()
            manager.getWorkInfoById(work.id).get() != null
        }
        if (accepted) result.success(null) else result.error("startAnalysis-busy", "An analysis is already in progress", null)
    }

    private var attached = false
    private val completion = AnalysisCompletion()

    fun attachToActivity() {
        if (!attached) {
            attached = true
            WorkManager.getInstance(activity).getWorkInfosForUniqueWorkLiveData(ANALYSIS_WORK_NAME).observe(activity) { list ->
                val work = list.singleOrNull() ?: return@observe
                if (completion.shouldNotify(work.id, work.state)) {
                    Log.i(LOG_TAG, "Analysis work succeeded for ID=${work.id}")
                    onAnalysisCompleted()
                }
            }
        }
    }

    companion object {
        private val LOG_TAG = LogUtils.createTag<AnalysisHandler<ComponentActivity>>()
        const val CHANNEL = "deckers.thibault/aves/analysis"
        private const val ANALYSIS_WORK_NAME = "analysis_work"
    }
}

// Serialize admission across activity instances, including the gap before KEEP has committed.
internal object AnalysisQueue {
    @Synchronized
    fun enqueueIfIdle(isBusy: () -> Boolean, enqueue: () -> Boolean): Boolean = !isBusy() && enqueue()
}

internal class AnalysisCompletion {
    private var notified: UUID? = null

    fun shouldNotify(id: UUID, state: WorkInfo.State): Boolean {
        if (state != WorkInfo.State.SUCCEEDED || id == notified) return false
        notified = id
        return true
    }
}
