package deckers.thibault.aves.utils

import android.os.Build
import deckers.thibault.aves.model.PartialTransferException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.channels.Channels
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.Paths
import java.nio.file.StandardOpenOption

object FileUtils {
    fun getFolderSize(f: File): Long {
        var size: Long = 0
        if (f.isDirectory) {
            for (file in f.listFiles()!!) {
                size += getFolderSize(file)
            }
        } else {
            size = f.length()
        }
        return size
    }

    fun getFileSize(path: String): Long {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Files.size(Paths.get(path))
        } else {
            File(path).length()
        }
    }

    // returns whether file was successfully deleted
    fun delete(file: File): Boolean {
        if (!file.exists()) return true

        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Files.deleteIfExists(Paths.get(file.absolutePath))
        } else {
            file.delete()
        }
    }

    fun move(sourceFile: File, targetFile: File) {
        if (targetFile.exists()) throw IOException("Target already exists at $targetFile")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Files.move(sourceFile.toPath(), targetFile.toPath())
        } else if (!sourceFile.renameTo(targetFile)) {
            copy(sourceFile, targetFile)
            if (!sourceFile.delete()) {
                if (!targetFile.delete()) throw IOException("failed to delete target file=$targetFile")
                throw IOException("failed to delete source file=$sourceFile")
            }
        }
    }

    fun copy(sourceFile: File, targetFile: File) {
        val expected = sourceFile.length()
        if (!targetFile.createNewFile()) throw IOException("Target already exists at $targetFile")
        try {
            FileInputStream(sourceFile).use { input ->
                if (input.channel.size() != expected) throw PartialTransferException("Unreliable source length for $sourceFile")
                FileOutputStream(targetFile).use { output ->
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        android.os.FileUtils.copy(input, output)
                    } else {
                        transferFully(expected) { position, remaining -> input.channel.transferTo(position, remaining, output.channel) }
                    }
                }
            }
            if (targetFile.length() != expected || sourceFile.length() != expected) {
                throw PartialTransferException("File size changed while copying $sourceFile to $targetFile")
            }
        } catch (ex: Exception) {
            if (!targetFile.delete()) ex.addSuppressed(IOException("Could not remove unfinished file $targetFile"))
            throw ex
        }
    }

    internal fun transferFully(expected: Long, transfer: (Long, Long) -> Long) {
        var offset = 0L
        while (offset < expected) {
            val written = transfer(offset, expected - offset)
            if (written <= 0) throw PartialTransferException("Transferred only $offset of $expected bytes")
            offset += written
        }
    }

    // use `FileChannel` when possible, as it is potentially more efficient according to documentation
    // auto closes the provided input stream
    fun File.copyFrom(inputStream: InputStream?, streamLength: Long?) {
        inputStream ?: return

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && streamLength != null) {
            FileChannel.open(
                toPath(),
                StandardOpenOption.WRITE,
                StandardOpenOption.TRUNCATE_EXISTING,
                StandardOpenOption.CREATE,
            ).use { fileOutput ->
                Channels.newChannel(inputStream).use { input ->
                    val actuallyTransferred = fileOutput.transferFrom(input, 0, streamLength)
                    if (actuallyTransferred != streamLength) {
                        throw PartialTransferException("failed to transfer $streamLength bytes, only transferred $actuallyTransferred bytes from input stream to file=$this")
                    }
                }
            }
        } else {
            outputStream().use { fileOutput ->
                inputStream.use { input ->
                    input.copyTo(fileOutput)
                }
            }
        }
    }

    // use `FileChannel` when possible, as it is potentially more efficient according to documentation
    fun File.copyTo(outputStream: OutputStream) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            FileChannel.open(toPath()).use { fileInput ->
                Channels.newChannel(outputStream).use { output ->
                    val fileSize = fileInput.size()
                    val actuallyTransferred = fileInput.transferTo(0, fileSize, output)
                    if (actuallyTransferred != fileSize) {
                        throw PartialTransferException("failed to transfer $fileSize bytes, only transferred $actuallyTransferred bytes from file=$this to output stream")
                    }
                }
            }
        } else {
            inputStream().use { fileInput ->
                outputStream.use { output ->
                    fileInput.copyTo(output)
                }
            }
        }
    }
}