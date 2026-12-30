package photos.app.data

import android.content.ContentResolver
import android.util.AtomicFile
import androidx.core.net.toUri
import androidx.exifinterface.media.ExifInterface
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.IOException
import java.time.DateTimeException
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.concurrent.ConcurrentHashMap

/**
 * Remembers when pictures were taken that MediaStore has no date for. That happens to every copied picture whose Exif
 * block names no time zone, and without this they would all appear on the day they were copied.
 */
internal class ExifDates(private val resolver: ContentResolver, file: File) {
    private class Entry(val modified: Long, val taken: Long)

    private val file = AtomicFile(file)
    private val entries = ConcurrentHashMap<String, Entry>()

    init {
        try {
            DataInputStream(this.file.openRead().buffered()).use { input ->
                repeat(input.readInt()) { entries[input.readUTF()] = Entry(input.readLong(), input.readLong()) }
            }
        } catch (_: IOException) {
            // Not written yet or damaged. The dates are then read again.
        }
    }

    /** `null` when the file has not been read yet, 0 when it names no date. */
    fun known(id: String, modified: Long): Long? = entries[id]?.takeIf { it.modified == modified }?.taken

    fun read(id: String, modified: Long): Long {
        val taken = try {
            resolver.openInputStream(id.toUri())?.use { parse(ExifInterface(it)) } ?: 0
        } catch (_: Exception) {
            // Gone, unreadable or no longer allowed: the date of the file has to do.
            0
        }
        entries[id] = Entry(modified, taken)
        return taken
    }

    /** With [existing] everything about other pictures is forgotten. */
    @Synchronized
    fun save(existing: Set<String>?) {
        if (existing != null) entries.keys.retainAll(existing)
        val stream = file.startWrite()
        try {
            val output = DataOutputStream(stream.buffered())
            val all = entries.toMap()
            output.writeInt(all.size)
            for ((id, entry) in all) {
                output.writeUTF(id)
                output.writeLong(entry.modified)
                output.writeLong(entry.taken)
            }
            output.flush()
            file.finishWrite(stream)
        } catch (_: IOException) {
            file.failWrite(stream)
        }
    }

    companion object {
        private val format = DateTimeFormatter.ofPattern("yyyy:MM:dd HH:mm:ss")

        private fun parse(exif: ExifInterface): Long =
            parse(exif.getAttribute(ExifInterface.TAG_DATETIME_ORIGINAL), exif.getAttribute(ExifInterface.TAG_OFFSET_TIME_ORIGINAL), ZoneId.systemDefault())

        fun parse(date: String?, offset: String?, zone: ZoneId): Long {
            val local = try {
                LocalDateTime.parse(date?.trim() ?: return 0, format)
            } catch (_: DateTimeException) {
                return 0
            }
            val place = try {
                offset?.trim()?.let(ZoneOffset::of) ?: zone
            } catch (_: DateTimeException) {
                zone
            }
            return local.atZone(place).toInstant().toEpochMilli().coerceAtLeast(0)
        }
    }
}
