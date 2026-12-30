package photos.app.share

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.util.zip.CRC32

/**
 * Copies a picture without its hidden text. Instead of searching for a location, only parts known to be free of one
 * are kept: the picture itself, its colors and a rebuilt Exif block with date, camera and exposure.
 */
object CleanImage {
    /** `null` when the format is not one of JPEG, PNG, WebP or GIF. Throws when the file is damaged. */
    fun clean(bytes: ByteArray): ByteArray? = try {
        when {
            bytes.startsWith(0xFF, 0xD8, 0xFF) -> jpeg(bytes)
            bytes.startsWith(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A) -> png(bytes)
            bytes.text(0, 4) == "RIFF" && bytes.text(8, 4) == "WEBP" -> webp(bytes)
            bytes.text(0, 6) == "GIF89a" || bytes.text(0, 6) == "GIF87a" -> gif(bytes)
            else -> null
        }
    } catch (error: IndexOutOfBoundsException) {
        throw IOException("Damaged picture", error)
    }

    private fun jpeg(bytes: ByteArray): ByteArray {
        val body = ByteArrayOutputStream(bytes.size)
        var exif: ByteArray? = null
        var hasPicture = false
        var at = 2
        while (at < bytes.size) {
            if (bytes.u8(at) != 0xFF) throw IOException("No JPEG marker at $at")
            while (bytes.u8(at + 1) == 0xFF) at++
            val marker = bytes.u8(at + 1)
            if (marker == 0xD9) break
            val end = at + 2 + bytes.u16(at + 2)
            if (end > bytes.size || end < at + 4) throw IOException("Damaged JPEG segment")
            val content = at + 4
            val keep = when (marker) {
                0xE0 -> bytes.text(content, 5) == "JFIF\u0000"
                0xE1 -> {
                    if (exif == null && bytes.text(content, 6) == "Exif\u0000\u0000") exif = CleanExif.rebuild(bytes.copyOfRange(content + 6, end))
                    false
                }
                0xE2 -> bytes.text(content, 12) == "ICC_PROFILE\u0000"
                0xEE -> bytes.text(content, 5) == "Adobe"
                in 0xE0..0xEF, 0xFE -> false
                in 0xC0..0xCF, 0xDA, 0xDB, 0xDC, 0xDD -> true
                else -> throw IOException("Unknown JPEG marker $marker")
            }
            if (keep) body.write(bytes, at, end - at)
            at = end
            if (marker == 0xDA) {
                hasPicture = true
                while (at < bytes.size && !(bytes.u8(at) == 0xFF && at + 1 < bytes.size && bytes.u8(at + 1) != 0 && bytes.u8(at + 1) !in 0xD0..0xD7)) at++
                body.write(bytes, end, at - end)
            }
        }
        if (!hasPicture) throw IOException("JPEG without a picture")
        val out = ByteArrayOutputStream(body.size() + 1024)
        out.write(byteArrayOf(0xFF.toByte(), 0xD8.toByte()))
        exif?.takeIf { it.size < 65_000 }?.let {
            val size = it.size + 8
            out.write(byteArrayOf(0xFF.toByte(), 0xE1.toByte(), (size shr 8).toByte(), size.toByte()))
            out.write("Exif\u0000\u0000".toByteArray(Charsets.ISO_8859_1))
            out.write(it)
        }
        body.writeTo(out)
        out.write(byteArrayOf(0xFF.toByte(), 0xD9.toByte()))
        return out.toByteArray()
    }

    private val pngParts = setOf(
        "IHDR", "PLTE", "IDAT", "IEND", "tRNS", "cHRM", "gAMA", "iCCP", "sBIT", "sRGB", "cICP", "mDCV", "cLLI",
        "bKGD", "pHYs", "hIST", "acTL", "fcTL", "fdAT",
    )

    private fun png(bytes: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(bytes.size)
        out.write(bytes, 0, 8)
        var at = 8
        while (true) {
            val size = bytes.u32(at).toInt()
            val end = at + 12 + size
            if (size < 0 || end > bytes.size || end < at) throw IOException("Damaged PNG chunk")
            val type = bytes.text(at + 4, 4)
            if (at == 8 && type != "IHDR") throw IOException("PNG without header")
            if (type in pngParts) out.write(bytes, at, end - at)
            if (type == "eXIf") CleanExif.rebuild(bytes.copyOfRange(at + 8, at + 8 + size))?.let { exif ->
                val chunk = "eXIf".toByteArray() + exif
                out.write(exif.size.bigEndian())
                out.write(chunk)
                out.write(CRC32().apply { update(chunk) }.value.toInt().bigEndian())
            }
            if (type == "IEND") return out.toByteArray()
            at = end
        }
    }

    private val webpParts = setOf("VP8 ", "VP8L", "VP8X", "ALPH", "ANIM", "ICCP")

    private fun webp(bytes: ByteArray): ByteArray {
        val end = minOf(bytes.size.toLong(), 8 + bytes.u32(4, littleEndian = true)).toInt()
        var exif: ByteArray? = null
        val body = webpChunks(bytes, 12, end) { exif = it }
        // Exif is only allowed together with the extended header, which lists the chunks that follow.
        val isExtended = body.size() > 0 && body.toByteArray().text(0, 4) == "VP8X"
        exif?.takeIf { isExtended }?.let { body.writeChunk("EXIF", it) }
        val content = body.toByteArray()
        if (isExtended) content[8] = (content.u8(8) and 0x0C.inv() or if (exif != null) 0x08 else 0).toByte()
        val out = ByteArrayOutputStream(content.size + 12)
        out.write("RIFF".toByteArray())
        out.write((content.size + 4).littleEndian())
        out.write("WEBP".toByteArray())
        out.write(content)
        return out.toByteArray()
    }

    private fun webpChunks(bytes: ByteArray, start: Int, end: Int, onExif: (ByteArray) -> Unit): ByteArrayOutputStream {
        val out = ByteArrayOutputStream(end - start)
        var at = start
        while (at + 8 <= end) {
            val type = bytes.text(at, 4)
            val size = bytes.u32(at + 4, littleEndian = true).toInt()
            val content = at + 8
            if (size < 0 || content + size > end || content + size < content) throw IOException("Damaged WebP chunk")
            when (type) {
                in webpParts -> out.writeChunk(type, bytes.copyOfRange(content, content + size))
                // A frame has a header of 16 bytes and then chunks of its own.
                "ANMF" -> out.writeChunk(type, bytes.copyOfRange(content, content + 16) + webpChunks(bytes, content + 16, content + size) {}.toByteArray())
                "EXIF" -> {
                    val skip = if (size > 6 && bytes.text(content, 6) == "Exif\u0000\u0000") 6 else 0
                    CleanExif.rebuild(bytes.copyOfRange(content + skip, content + size))?.let(onExif)
                }
            }
            at = content + size + size % 2
        }
        return out
    }

    private fun ByteArrayOutputStream.writeChunk(type: String, content: ByteArray) {
        write(type.toByteArray())
        write(content.size.littleEndian())
        write(content)
        if (content.size % 2 == 1) write(0)
    }

    private fun gif(bytes: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(bytes.size)
        fun colorTable(flags: Int) = if (flags and 0x80 != 0) 3 shl ((flags and 7) + 1) else 0
        fun endOfBlocks(from: Int): Int {
            var at = from
            while (bytes.u8(at) != 0) at += bytes.u8(at) + 1
            return at + 1
        }
        var at = 13 + colorTable(bytes.u8(10))
        out.write(bytes.copyOfRange(0, at))
        while (at < bytes.size) {
            val end: Int
            val keep: Boolean
            when (bytes.u8(at)) {
                0x3B -> {
                    out.write(0x3B)
                    return out.toByteArray()
                }
                0x2C -> {
                    end = endOfBlocks(at + 10 + colorTable(bytes.u8(at + 9)) + 1)
                    keep = true
                }
                0x21 -> {
                    end = endOfBlocks(at + 2)
                    // Only timing and the number of repeats, no comments and no embedded XMP.
                    keep = bytes.u8(at + 1) == 0xF9 || bytes.u8(at + 1) == 0xFF && bytes.text(at + 3, 11) in setOf("NETSCAPE2.0", "ANIMEXTS1.0")
                }
                else -> throw IOException("Damaged GIF")
            }
            if (keep) out.write(bytes.copyOfRange(at, end))
            at = end
        }
        throw IOException("GIF without an end")
    }
}

/** Rebuilds an Exif block from a fixed list of harmless facts. */
internal object CleanExif {
    private const val EXIF_POINTER = 0x8769

    // Orientation, camera, resolution, date.
    private val mainTags = setOf(0x010F, 0x0110, 0x0112, 0x011A, 0x011B, 0x0128, 0x0132)

    // Exposure, dates, lens. The time zone is left out because it hints at the place.
    private val exifTags = setOf(
        0x829A, 0x829D, 0x8827, 0x9003, 0x9004, 0x9201, 0x9202, 0x9204, 0x9207, 0x9209, 0x920A, 0xA001, 0xA405, 0xA434,
    )
    private val typeSizes = mapOf(1 to 1, 2 to 1, 3 to 2, 4 to 4, 5 to 8, 7 to 1, 9 to 4, 10 to 8)

    private class Entry(val tag: Int, val type: Int, val count: Int, val value: ByteArray)

    /** `null` when nothing useful is left. */
    fun rebuild(tiff: ByteArray): ByteArray? {
        val little = when (if (tiff.size >= 8) tiff.text(0, 2) else "") {
            "II" -> true
            "MM" -> false
            else -> return null
        }
        val main = mutableListOf<Entry>()
        val exif = mutableListOf<Entry>()
        val pointer = readTable(tiff, tiff.u32(4, little), little, mainTags, main)
        if (pointer != null) readTable(tiff, pointer, little, exifTags, exif)
        if (main.isEmpty() && exif.isEmpty()) return null

        val exifAt = 8 + tableSize(main.size + if (exif.isEmpty()) 0 else 1, main)
        if (exif.isNotEmpty()) main += Entry(EXIF_POINTER, 4, 1, exifAt.bytes(4, little))
        val out = ByteArrayOutputStream()
        out.write(tiff, 0, 4)
        out.write(8.bytes(4, little))
        writeTable(out, main, little)
        if (exif.isNotEmpty()) writeTable(out, exif, little)
        return out.toByteArray()
    }

    /** Collects the wanted entries and returns where the Exif table starts. Broken entries are skipped. */
    private fun readTable(tiff: ByteArray, start: Long, little: Boolean, wanted: Set<Int>, into: MutableList<Entry>): Long? {
        if (start < 8 || start + 2 > tiff.size) return null
        var pointer: Long? = null
        val table = start.toInt()
        for (index in 0..<tiff.u16(table, little)) {
            val at = table + 2 + index * 12
            if (at + 12 > tiff.size) break
            val tag = tiff.u16(at, little)
            val type = tiff.u16(at + 2, little)
            val count = tiff.u32(at + 4, little)
            if (tag == EXIF_POINTER) pointer = tiff.u32(at + 8, little)
            if (tag !in wanted || into.any { it.tag == tag }) continue
            val size = (typeSizes[type] ?: continue) * count
            val from = if (size <= 4) at + 8L else tiff.u32(at + 8, little)
            if (size > 4096 || from + size > tiff.size) continue
            into += Entry(tag, type, count.toInt(), tiff.copyOfRange(from.toInt(), (from + size).toInt()))
        }
        return pointer
    }

    private fun tableSize(entries: Int, values: List<Entry>) =
        6 + entries * 12 + values.sumOf { if (it.value.size > 4) it.value.size + it.value.size % 2 else 0 }

    private fun writeTable(out: ByteArrayOutputStream, entries: List<Entry>, little: Boolean) {
        var valueAt = out.size() + 6 + entries.size * 12
        val values = ByteArrayOutputStream()
        out.write(entries.size.bytes(2, little))
        for (entry in entries.sortedBy { it.tag }) {
            out.write(entry.tag.bytes(2, little))
            out.write(entry.type.bytes(2, little))
            out.write(entry.count.bytes(4, little))
            if (entry.value.size <= 4) {
                out.write(entry.value.copyOf(4))
            } else {
                out.write(valueAt.bytes(4, little))
                val padded = entry.value.copyOf(entry.value.size + entry.value.size % 2)
                values.write(padded)
                valueAt += padded.size
            }
        }
        out.write(0.bytes(4, little))
        values.writeTo(out)
    }
}

private fun ByteArray.startsWith(vararg start: Int) = size >= start.size && start.indices.all { u8(it) == start[it] }
private fun ByteArray.text(at: Int, count: Int) = if (at + count <= size) String(this, at, count, Charsets.ISO_8859_1) else ""
private fun ByteArray.u8(at: Int) = this[at].toInt() and 0xFF
private fun ByteArray.u16(at: Int, littleEndian: Boolean = false) =
    if (littleEndian) u8(at) or (u8(at + 1) shl 8) else (u8(at) shl 8) or u8(at + 1)
private fun ByteArray.u32(at: Int, littleEndian: Boolean = false): Long =
    if (littleEndian) u16(at, true).toLong() or (u16(at + 2, true).toLong() shl 16) else (u16(at).toLong() shl 16) or u16(at + 2).toLong()
private fun Int.bytes(count: Int, littleEndian: Boolean) =
    ByteArray(count) { (this shr 8 * if (littleEndian) it else count - 1 - it).toByte() }
private fun Int.bigEndian() = bytes(4, false)
private fun Int.littleEndian() = bytes(4, true)
