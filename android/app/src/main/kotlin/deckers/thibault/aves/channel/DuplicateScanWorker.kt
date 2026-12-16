package deckers.thibault.aves.channel

import android.content.Context
import android.content.pm.ServiceInfo
import android.database.sqlite.SQLiteDatabase
import android.os.Build
import android.os.SystemClock
import android.util.AtomicFile
import android.util.Log
import androidx.core.database.sqlite.transaction
import androidx.core.app.NotificationChannelCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.ForegroundInfo
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import deckers.thibault.aves.R
import deckers.thibault.aves.utils.MemoryUtils
import io.flutter.plugin.common.StandardMessageCodec
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.util.UUID

private const val WORK = "duplicate-media-scan"
private fun encode(value: Any): ByteArray = StandardMessageCodec.INSTANCE.encodeMessage(value)!!.let { buffer ->
    ByteArray(buffer.position()).also { buffer.flip(); buffer.get(it) }
}
private fun decode(bytes: ByteArray) = StandardMessageCodec.INSTANCE.decodeMessage(ByteBuffer.wrap(bytes)) as Map<*, *>

// Leave room for decoded maps and the growing buffers used to encode the platform reply.
private fun reportBudget() = MemoryUtils.getAvailableHeapSize() / 8
private fun File.readMap() = decode(AtomicFile(this).readFully())
private inline fun File.writeAtomically(write: (OutputStream) -> Unit) {
    val file = AtomicFile(this)
    val stream = file.startWrite()
    try {
        write(stream)
        file.finishWrite(stream)
    } catch (e: Throwable) {
        file.failWrite(stream)
        throw e
    }
}

private fun File.writeMap(value: Map<*, *>) = writeAtomically { ScanReportCodec.writeTo(it, value, reportBudget()) }

internal class DuplicateScanFiles(private val context: Context) {
    val root = File(context.noBackupFilesDir, "duplicate-scans").apply { mkdirs() }
    private val manager = WorkManager.getInstance(context)
    fun folder(id: String) = File(root, UUID.fromString(id).toString())

    private val staged = File(context.noBackupFilesDir, "duplicate-scan-upload")
    private var uploadId: String? = null
    private var partCount = 0

    fun enqueue(mode: String, request: Map<*, *>): String = synchronized(lock) {
        val previous = request["uploadId"] as? String
        if (previous == null) {
            check(activeUpload == null && manager.getWorkInfosForUniqueWork(WORK).get().none { !it.state.isFinished }) { "扫描正在进行" }
            uploadId = UUID.randomUUID().toString()
            activeUpload = uploadId
            partCount = 0
        } else check(previous == uploadId && previous == activeUpload) { "扫描批次已失效" }
        val id = checkNotNull(uploadId)
        try {
            val more = request["more"] == true
            // A new upload truncates any incomplete file left by a killed process.
            FileOutputStream(staged, partCount > 0).use { file ->
                val bytes = encode(mapOf("members" to request["members"], "issues" to request["issues"]))
                DataOutputStream(file).apply { writeInt(bytes.size); write(bytes) }
                if (!more) file.fd.sync()
            }
            partCount++
            if (more) return@synchronized id
            val work = OneTimeWorkRequestBuilder<DuplicateScanWorker>().setId(UUID.fromString(id)).build()
            val dir = folder(id)
            check(dir.mkdir())
            try {
                check(staged.renameTo(File(dir, "request"))) { "无法保存扫描范围" }
                File(dir, "info").writeMap(mapOf("id" to id, "mode" to mode, "created" to System.currentTimeMillis(), "version" to ALGORITHM_VERSION,
                    "parts" to partCount, "onlyNew" to (request["onlyNew"] == true)))
                manager.enqueueUniqueWork(WORK, ExistingWorkPolicy.KEEP, work).result.get()
            } catch (e: Exception) { dir.deleteRecursively(); throw e }
        } catch (e: Exception) { discardUpload(id); throw e }
        activeUpload = null
        uploadId = null
        history().drop(5).forEach { folder(it["id"] as String).deleteRecursively() }
        id
    }

    fun discardUpload(id: String? = null) = synchronized(lock) {
        if (uploadId != null && (id == null || id == uploadId) && activeUpload == uploadId) {
            activeUpload = null
            uploadId = null
            if (staged.exists()) check(staged.delete()) { "无法清理未提交的扫描范围" }
        }
    }

    fun history() = root.listFiles().orEmpty().filter { it.isDirectory && File(it, "info").isFile }
        .map { File(it, "info").readMap() }.sortedByDescending { (it["created"] as Number).toLong() }

    fun cancel(id: String) { manager.cancelWorkById(UUID.fromString(id)).result.get() }

    fun status(id: String, offset: Long): Map<*, *> {
        val dir = folder(id)
        val work = manager.getWorkInfoById(UUID.fromString(id)).get()
        if (work?.state == WorkInfo.State.CANCELLED) return mapOf("groups" to emptyList<Any>(), "issues" to emptyList<Any>(), "cancelled" to true)
        val report = File(dir, "result")
        if (report.isFile) return ScanReportCodec.readPage(report, offset, reportBudget())
        check(work != null && !work.state.isFinished) { work?.outputData?.getString("error") ?: "扫描未能完成，请重新扫描" }
        return work.progress.keyValueMap.takeIf { it.isNotEmpty() } ?: mapOf("stage" to "queued", "processed" to 0, "total" to 0)
    }
    companion object {
        private val lock = Any()
        private var activeUpload: String? = null
    }
}

class DuplicateScanWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val files = DuplicateScanFiles(applicationContext)
        val dir = files.folder(id.toString())
        try {
            if (File(dir, "result").isFile) return@withContext Result.success()
            setForeground(getForegroundInfo())
            val info = File(dir, "info").readMap()
            check(info["version"] == ALGORITHM_VERSION) { "算法已更新，请重新扫描" }
            val request = File(dir, "request")
            val candidates = mutableListOf<DuplicateCandidate>()
            val argsIssues = mutableListOf<Map<*, *>>()
            fun readPart(part: Map<*, *>) {
                (part["members"] as List<*>).mapTo(candidates) { parseCandidate(it as Map<*, *>) }
                (part["issues"] as? List<*>).orEmpty().mapTo(argsIssues) { it as Map<*, *> }
            }
            val parts = info["parts"] as? Int
            val onlyNew = if (parts == null) {
                // A worker enqueued before upgrading can still resume its original request.
                val legacy = request.readMap()
                readPart(legacy)
                legacy["onlyNew"] == true
            } else {
                DataInputStream(request.inputStream().buffered()).use { stream ->
                    var remaining = request.length()
                    repeat(parts) {
                        currentCoroutineContext().ensureActive()
                        val length = stream.readInt()
                        remaining -= Int.SIZE_BYTES
                        check(length > 0 && length <= remaining) { "扫描范围不完整" }
                        readPart(decode(ByteArray(length).also(stream::readFully)))
                        remaining -= length
                    }
                    check(remaining == 0L) { "扫描批次数量不符" }
                }
                info["onlyNew"] == true
            }
            val mode = info["mode"] as String
            var fullFrames = 0
            var clipFrames = 0
            var checkpointBatches = 0
            var fingerprintBatches = 0
            val media = DuplicateMedia(applicationContext) { clip -> if (clip) clipFrames++ else fullFrames++ }
            val throttle = DuplicateScanProgressThrottle(450, SystemClock::elapsedRealtime)
            var stageStarted = SystemClock.elapsedRealtime()
            var lastStage = "queued"
            fun progress(n: Int, total: Int, stage: String) {
                if (lastStage != stage) {
                    val now = SystemClock.elapsedRealtime()
                    Log.d("DuplicateScan", "$lastStage ${now - stageStarted}ms; $stage candidates=$total")
                    stageStarted = now
                    lastStage = stage
                }
                if (throttle.shouldEmit(stage)) setProgressAsync(workDataOf("stage" to stage, "processed" to n, "total" to total))
            }
            SQLiteDatabase.openOrCreateDatabase(File(files.root, "cache.db"), null).use { db ->
                db.execSQL("CREATE TABLE IF NOT EXISTS digests (id INTEGER PRIMARY KEY, uri TEXT, size INTEGER, modified INTEGER, digest TEXT)")
                db.execSQL("CREATE TABLE IF NOT EXISTS seen (mode TEXT, id INTEGER, uri TEXT, PRIMARY KEY(mode,id))")
                val pending = File(dir, "pending-result")
                val report = File(dir, "result")
                // Publish only after the seen IDs commit. A killed worker can finish the rename on restart.
                db.execSQL("CREATE TABLE IF NOT EXISTS lastReport (slot INTEGER PRIMARY KEY, job TEXT)")
                if (pending.isFile && db.rawQuery("SELECT 1 FROM lastReport WHERE slot=1 AND job=?", arrayOf(id.toString())).use { it.moveToFirst() }) {
                    check(pending.renameTo(report)) { "无法恢复扫描报告" }
                    return@use
                }
                fun digest(c: DuplicateCandidate): String? {
                    val modified = c.dateModifiedMillis?.takeIf { it > 0 } ?: return null
                    return db.rawQuery("SELECT digest FROM digests WHERE id=? AND uri=? AND size=? AND modified=?", arrayOf("${c.entryId}", c.uri, "${c.sizeBytes}", "$modified")).use { if (it.moveToFirst()) it.getString(0) else null }
                }
                val digestWrites = ScanWriteBatch<Pair<DuplicateCandidate, String>> { items ->
                    db.transaction {
                        for ((c, hash) in items) execSQL("INSERT OR REPLACE INTO digests VALUES(?,?,?,?,?)", arrayOf<Any?>(c.entryId, c.uri, c.sizeBytes, c.dateModifiedMillis, hash))
                    }
                }
                fun saveDigest(c: DuplicateCandidate, hash: String) {
                    if ((c.dateModifiedMillis ?: 0) > 0) digestWrites.add(c to hash)
                }
                val issues = mutableListOf<DuplicateIssue>()
                val reportGroups = if (mode == "scan") {
                    val exact = media.engine.scan(candidates, ::digest, ::saveDigest, ::progress)
                    issues.addAll(exact.issues)
                    exact.groups.asSequence().mapIndexed { index, group -> group.reportGroup(index) }
                } else {
                    SQLiteDatabase.openOrCreateDatabase(File(dir, "checkpoint.db"), null).use { checkpoint ->
                        checkpoint.execSQL("CREATE TABLE IF NOT EXISTS items(id INTEGER PRIMARY KEY, failed INTEGER, data BLOB)")
                        val failed = mutableMapOf<Long, Map<*, *>>()
                        checkpoint.rawQuery("SELECT id,data FROM items WHERE failed=1", null).use { rows ->
                            while (rows.moveToNext()) failed[rows.getLong(0)] = decode(rows.getBlob(1))
                        }
                        val changed = mutableSetOf<Long>()
                        val writes = ScanWriteBatch<Array<Any>> { items ->
                            checkpoint.transaction { for (item in items) execSQL("INSERT OR REPLACE INTO items VALUES(?,?,?)", item) }
                        }
                        val catalogPath = applicationContext.getDatabasePath("metadata.db").path
                        val visual = SQLiteDatabase.openDatabase(catalogPath, null, SQLiteDatabase.OPEN_READWRITE).use { catalog ->
                            fun loadCached(batch: List<DuplicateCandidate>): Map<Long, SimilarFingerprint> {
                                val ids = batch.map { it.entryId.toString() }.toTypedArray()
                                val cached = catalog.readFingerprints(ids)
                                checkpoint.rawQuery("SELECT id,data FROM items WHERE failed=0 AND id IN (${placeholders(ids.size)})", ids).use { rows ->
                                    while (rows.moveToNext()) {
                                        val id = rows.getLong(0)
                                        changed.add(id)
                                        cached[id] = parseFingerprint(decode(rows.getBlob(1)))
                                    }
                                }
                                return cached
                            }
                            val scan = media.similarEngine.scan(candidates, ::loadCached, failed.keys,
                                onFingerprint = { changed.add(it.candidate.entryId); writes.add(arrayOf(it.candidate.entryId, 0, encode(it.toMap()))) },
                                onIssue = { writes.add(arrayOf(it.candidate.entryId, 1, encode(it.toMap()))) }, onProgress = ::progress)
                            writes.flush()
                            checkpointBatches = writes.commits
                            for (batch in scan.fingerprints.asSequence().filter { it.candidate.entryId in changed }.chunked(32)) {
                                currentCoroutineContext().ensureActive()
                                catalog.saveFingerprints(batch)
                                fingerprintBatches++
                            }
                            scan
                        }
                        var groups = visual.groups
                        val bySize = candidates.groupBy { it.sizeBytes }.filterValues { it.size > 1 }
                        val checked = mutableSetOf<Long>()
                        val excluded = mutableSetOf<Long>()
                        val visualIssues = visual.issues.toMutableList()
                        // Only sizes participating in a visual match can affect a displayed group.
                        while (groups.isNotEmpty()) {
                            val pool = groups.flatMap { it.members }.map { it.sizeBytes }.filter { it in bySize && checked.add(it) }.flatMap { bySize.getValue(it) }
                            if (pool.isEmpty()) break
                            val exact = media.engine.scan(pool, ::digest, ::saveDigest) { n, t, _ -> progress(n, t, "similar-exact") }
                            visualIssues += exact.issues
                            if (exact.groups.isEmpty()) break
                            exact.groups.flatMap { it.members }.mapTo(excluded) { it.entryId }
                            groups = media.similarEngine.group(visual.fingerprints.filterNot { it.candidate.entryId in excluded }, ::progress)
                        }
                        issues.addAll(visualIssues.distinct())
                        argsIssues.addAll(failed.values)
                        groups.asSequence().mapIndexed { index, group -> group.reportGroup(index) }
                    }
                }
                digestWrites.flush()
                val invalid = issues.mapTo(mutableSetOf()) { it.candidate.entryId }
                argsIssues.mapNotNullTo(invalid) { (it["entryId"] as? Number)?.toLong() }
                val successful = candidates.asSequence().filter { it.entryId !in invalid }
                db.beginTransaction()
                try {
                    val fresh = mutableSetOf<Long>()
                    if (onlyNew) {
                        for (batch in successful.chunked(900)) {
                            val args = arrayOf(mode, *batch.map { it.entryId.toString() }.toTypedArray())
                            val known = db.rawQuery("SELECT id,uri FROM seen WHERE mode=? AND id IN (${placeholders(batch.size)})", args).use { rows ->
                                buildMap { while (rows.moveToNext()) put(rows.getLong(0), rows.getString(1)) }
                            }
                            for (item in batch) if (known[item.entryId] != item.uri) fresh.add(item.entryId)
                        }
                    }
                    for (item in successful) {
                        if (!onlyNew || item.entryId in fresh) db.execSQL("INSERT OR REPLACE INTO seen VALUES(?,?,?)", arrayOf<Any>(mode, item.entryId, item.uri))
                    }
                    val context = currentCoroutineContext()
                    val groups = reportGroups.filter { group -> !onlyNew || group.members.any { it.entryId in fresh } }
                    val rows = argsIssues.asSequence() + issues.asSequence().map { it.toMap() }
                    pending.writeAtomically { output ->
                        ScanReportCodec.writePages(output, groups, rows, reportBudget()) { context.ensureActive() }
                    }
                    db.execSQL("INSERT OR REPLACE INTO lastReport VALUES(1,?)", arrayOf(id.toString()))
                    db.setTransactionSuccessful()
                } finally { db.endTransaction() }
                check(pending.renameTo(report)) { "无法保存扫描报告" }
                Log.d("DuplicateScan", "finished candidates=${candidates.size} fullFrames=$fullFrames clipFrames=$clipFrames checkpointBatches=$checkpointBatches " +
                    "fingerprintBatches=$fingerprintBatches digestBatches=${digestWrites.commits} resultBytes=${report.length()}")
            }
            File(dir, "request").delete()
            SQLiteDatabase.deleteDatabase(File(dir, "checkpoint.db"))
            Result.success()
        } catch (e: CancellationException) { throw e } catch (e: Exception) {
            Log.w("DuplicateScan", "Scan failed", e)
            Result.failure(workDataOf("error" to (e.message ?: e.javaClass.simpleName).take(500)))
        }
    }

    override suspend fun getForegroundInfo(): ForegroundInfo {
        val channel = NotificationChannelCompat.Builder(WORK, NotificationManagerCompat.IMPORTANCE_LOW).setName("重复媒体扫描").build()
        NotificationManagerCompat.from(applicationContext).createNotificationChannel(channel)
        val notification = NotificationCompat.Builder(applicationContext, WORK).setSmallIcon(R.drawable.ic_notification)
            .setContentTitle("正在扫描重复媒体").setOngoing(true)
            .addAction(0, "取消扫描", WorkManager.getInstance(applicationContext).createCancelPendingIntent(id)).build()
        return when {
            Build.VERSION.SDK_INT >= 35 -> ForegroundInfo(306, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING)
            Build.VERSION.SDK_INT == 34 -> ForegroundInfo(306, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            else -> ForegroundInfo(306, notification)
        }
    }
}
