package deckers.thibault.aves.channel

import io.flutter.plugin.common.StandardMessageCodec
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import java.io.ByteArrayOutputStream
import java.io.File
import org.junit.jupiter.api.io.TempDir

class ScanReportCodecTest {
    @Test
    fun aLargeGroupAndItsEvidenceCanBeReadWithoutAllocatingTheWholeReport(@TempDir dir: File) {
        val file = File(dir, "result")
        val members = (1L..300L).map { DuplicateCandidate(it, "file:///image-$it.jpg", 3, 1) }
        val frames = members.associate { it.entryId to listOf(FrameEvidence(0, it.entryId, true)) }
        val group = ScanReportGroup(mapOf("id" to "same"), members, frames)
        val issues = (301L..600L).asSequence().map { mapOf("entryId" to it) }
        val budget = 50000L
        file.outputStream().use { ScanReportCodec.writePages(it, sequenceOf(group), issues, budget) {} }
        check(file.length() > budget)
        val ids = mutableListOf<Long>()
        val errors = mutableListOf<Long>()
        var offset: Long? = 0L
        while (offset != null) {
            val page = ScanReportCodec.readPage(file, offset, budget)
            val rows = page["issues"] as List<*>
            var count = rows.size
            for (part in page["groups"] as List<*>) {
                part as Map<*, *>
                assertEquals("same", part["id"])
                val batch = (part["members"] as List<*>).map { (it as Map<*, *>)["entryId"] as Long }
                assertEquals(batch.toSet(), (part["frames"] as Map<*, *>).keys)
                ids += batch
                count += batch.size
            }
            check(count in 1..128)
            errors += rows.map { (it as Map<*, *>)["entryId"] as Long }
            offset = page["nextOffset"] as Long?
        }
        assertEquals((1L..300L).toList(), ids)
        assertEquals((301L..600L).toList(), errors)
    }

    @Test
    fun oldReportsAreBudgetCheckedAndTruncatedPagesFailClosed(@TempDir dir: File) {
        val file = File(dir, "result")
        val legacy = mapOf("groups" to emptyList<Any>(), "issues" to listOf("past"), "fingerprints" to listOf(1))
        file.outputStream().use { ScanReportCodec.writeTo(it, legacy, 512) }
        assertEquals(legacy.minus("fingerprints"), ScanReportCodec.readPage(file, 0, 512))
        assertThrows<IllegalStateException> { ScanReportCodec.readPage(file, 0, file.length() - 1) }
        file.outputStream().use { ScanReportCodec.writePages(it, emptySequence(), emptySequence(), 512) {} }
        assertEquals(emptyList<Any>(), ScanReportCodec.readPage(file, 0, 512)["groups"])
        file.writeBytes(file.readBytes().dropLast(1).toByteArray())
        assertThrows<IllegalStateException> { ScanReportCodec.readPage(file, 0, 512) }
    }

    @Test
    fun lossOfAWholePageCannotPublishAnIncompleteSelection(@TempDir dir: File) {
        val file = File(dir, "result")
        val issues = (1..129).asSequence().map { mapOf("entryId" to it) }
        file.outputStream().use { ScanReportCodec.writePages(it, emptySequence(), issues, 50000) {} }
        val next = ScanReportCodec.readPage(file, 0, 50000)["nextOffset"] as Long
        file.writeBytes(file.readBytes().copyOf(next.toInt()))
        assertThrows<IllegalStateException> { ScanReportCodec.readPage(file, 0, 50000) }
    }

    @Test
    fun boundedWritesRemainCompatibleWithExistingReportsIncludingFrameAlignment() {
        val report = mapOf("groups" to listOf(mapOf("similarityScore" to 0.95, "frames" to mapOf(2L to listOf(listOf(0L, 6000L, true))))), "issues" to emptyList<Any>())
        val encoded = StandardMessageCodec.INSTANCE.encodeMessage(report)!!
        val expected = ByteArray(encoded.position()).also { encoded.flip(); encoded.get(it) }
        val output = ByteArrayOutputStream()
        ScanReportCodec.writeTo(output, report, expected.size.toLong())
        assertArrayEquals(expected, output.toByteArray())
    }

    @Test
    fun oversizedReportFailsBeforePublishingAnyPartialResult() {
        for (report in listOf(mapOf("issues" to listOf("读取失败".repeat(100))), mapOf("flags" to List(100) { true }))) {
            val output = ByteArrayOutputStream()
            assertThrows<IllegalStateException> { ScanReportCodec.writeTo(output, report, 64) }
            assertEquals(0, output.size())
        }
    }
}
