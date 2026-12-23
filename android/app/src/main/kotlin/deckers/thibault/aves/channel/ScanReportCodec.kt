package deckers.thibault.aves.channel

import io.flutter.plugin.common.StandardMessageCodec
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.io.File
import java.io.OutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer

internal class ScanReportGroup(
    val header: Map<String, Any?>,
    val members: List<DuplicateCandidate>,
    val evidence: Map<Long, List<FrameEvidence>> = emptyMap(),
)

internal const val REPORT_TOO_LARGE = "扫描报告过大，请缩小扫描范围后重新扫描"

internal object ScanReportCodec : StandardMessageCodec() {
    private const val MAGIC = 0x4D435231 // MCR1, followed by length-prefixed StandardMessageCodec pages.
    private const val PAGE_ROWS = 128
    private const val PAGE_BYTES = 1024 * 1024L

    fun writeTo(output: OutputStream, value: Map<*, *>, limit: Long, framed: Boolean = false) {
        // Bound the codec before buffer growth and avoid copying the whole report into a direct buffer.
        val buffer = object : ByteArrayOutputStream() {
            override fun write(b: Int) {
                check(count < limit) { REPORT_TOO_LARGE }
                super.write(b)
            }

            override fun write(bytes: ByteArray, offset: Int, length: Int) {
                check(count.toLong() + length <= limit) { REPORT_TOO_LARGE }
                super.write(bytes, offset, length)
            }
        }
        writeValue(buffer, value)
        if (framed) DataOutputStream(output).writeInt(buffer.size())
        buffer.writeTo(output)
    }

    fun writePages(
        output: OutputStream,
        groups: Sequence<ScanReportGroup>,
        issues: Sequence<Map<*, *>>,
        limit: Long,
        checkCancelled: () -> Unit,
    ) {
        DataOutputStream(output).writeInt(MAGIC)
        val groupRows = mutableListOf<Map<*, *>>()
        val issueRows = mutableListOf<Map<*, *>>()
        var count = 0
        fun flushPage(last: Boolean = false) {
            checkCancelled()
            val page = mapOf("groups" to groupRows, "issues" to issueRows, "cancelled" to false, "lastPage" to last)
            writeTo(output, page, minOf(limit, PAGE_BYTES), framed = true)
            groupRows.clear()
            issueRows.clear()
            count = 0
        }
        for (group in groups) {
            // A single album can fill many pages. Keep its ID and evidence tied to each slice.
            for (members in group.members.asSequence().chunked(PAGE_ROWS)) {
                if (count + members.size > PAGE_ROWS) flushPage()
                val row = group.header.toMutableMap()
                row["members"] = members.map { it.toMap() }
                if (group.evidence.isNotEmpty()) {
                    row["frames"] = buildMap {
                        for (member in members) {
                            val frames = group.evidence[member.entryId] ?: continue
                            put(member.entryId, frames.map { listOf(it.referenceMillis, it.memberMillis, it.matched) })
                        }
                    }
                }
                groupRows.add(row)
                count += members.size
            }
        }
        for (issue in issues) {
            if (count == PAGE_ROWS) flushPage()
            issueRows.add(issue)
            count++
        }
        flushPage(last = true)
    }

    fun readPage(file: File, offset: Long, limit: Long): Map<*, *> = RandomAccessFile(file, "r").use { input ->
        val size = input.length()
        check(size >= 4 && offset >= 0) { "扫描报告不完整" }
        val paged = input.readInt() == MAGIC
        if (!paged) {
            // Pre-pagination reports are a single value, so the entire file must fit the budget.
            check(offset == 0L && size <= limit && size <= Int.MAX_VALUE) { REPORT_TOO_LARGE }
            input.seek(0)
        } else if (offset != 0L) {
            check(offset >= 4 && offset <= size - 4) { "扫描报告分页位置无效" }
            input.seek(offset)
        }
        val length = if (paged) input.readInt() else size.toInt()
        check(length > 0 && length <= size - input.filePointer) { "扫描报告不完整" }
        check(length <= limit && (!paged || length <= PAGE_BYTES)) { REPORT_TOO_LARGE }
        val data = ByteArray(length).also(input::readFully)
        val page = decodeMessage(ByteBuffer.wrap(data)) as Map<*, *>
        if (!paged) return@use page.minus("fingerprints")
        // EOF alone cannot distinguish a complete report from a missing final page.
        check(page["lastPage"] == (input.filePointer == size)) { "扫描报告不完整" }
        if (input.filePointer < size) page + ("nextOffset" to input.filePointer) else page
    }
}
