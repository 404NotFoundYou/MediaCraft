package deckers.thibault.aves.utils

import deckers.thibault.aves.model.PartialTransferException
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.io.IOException

class FileUtilsTest {
    @TempDir
    lateinit var folder: File

    @Test
    fun shortTransfersContinueAtTheFirstUnwrittenByte() {
        val offsets = mutableListOf<Long>()
        FileUtils.transferFully(10) { offset, remaining ->
            offsets.add(offset)
            assertEquals(10 - offset, remaining)
            minOf(4, remaining)
        }
        assertEquals(listOf(0L, 4L, 8L), offsets)
        assertThrows(PartialTransferException::class.java) { FileUtils.transferFully(10) { _, _ -> 0 } }
    }

    @Test
    fun fallbackMoveCannotDeleteTheOriginalOnEarlyEofOrOverwriteAnotherFile() {
        val bytes = ByteArray(512) { it.toByte() }
        val source = object : File(folder, "original.jpg") {
            override fun renameTo(dest: File) = false
            override fun length() = 2048L
        }
        source.writeBytes(bytes)
        val target = File(folder, "copy.jpg")
        assertThrows(PartialTransferException::class.java) { FileUtils.move(source, target) }
        assertArrayEquals(bytes, source.readBytes())
        assertFalse(target.exists())
        target.writeText("unrelated")
        assertThrows(IOException::class.java) { FileUtils.copy(source, target) }
        assertEquals("unrelated", target.readText())
        assertArrayEquals(bytes, source.readBytes())
    }

    @Test
    fun anUnderreportedLengthCannotTurnANonEmptyOriginalIntoAnEmptyMove() {
        val source = object : File(folder, "misreported.jpg") {
            override fun renameTo(dest: File) = false
            override fun length() = 0L
        }
        source.writeText("original")
        val target = File(folder, "copy.jpg")
        assertThrows(PartialTransferException::class.java) { FileUtils.move(source, target) }
        assertEquals("original", source.readText())
        assertFalse(target.exists())
    }

    @Test
    fun copyExceptionPreservesTheSourceAndCleansOnlyItsNewTarget() {
        val source = object : File(folder, "source.jpg") {
            override fun renameTo(dest: File) = false
            private var reads = 0
            override fun length(): Long {
                if (++reads == 2) throw IOException("source no longer accessible")
                return super.length()
            }
        }
        val bytes = ByteArray(512) { it.toByte() }
        source.writeBytes(bytes)
        val target = File(folder, "copy.jpg")
        assertThrows(IOException::class.java) { FileUtils.move(source, target) }
        assertArrayEquals(bytes, source.readBytes())
        assertFalse(target.exists())
    }

    @Test
    fun fallbackMoveRemovesSourceOnlyAfterTheWholeFileIsReadable() {
        val source = object : File(folder, "source.jpg") {
            override fun renameTo(dest: File) = false
        }
        val bytes = ByteArray(131073) { it.toByte() }
        source.writeBytes(bytes)
        val target = File(folder, "copy.jpg")
        FileUtils.move(source, target)
        assertArrayEquals(bytes, target.readBytes())
        assertFalse(source.exists())
    }
}
