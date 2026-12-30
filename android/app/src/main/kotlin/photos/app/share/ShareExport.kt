package photos.app.share

import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import androidx.exifinterface.media.ExifInterface
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import photos.app.data.Photo
import photos.app.data.PhotoSource
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.TimeUnit

/** Writes copies without their location for the share sheet. Nothing is shared when one of them fails. */
class ShareExport(private val context: Context, private val source: PhotoSource) {
    private val root = File(context.cacheDir, "share")

    /** The receiving app may still be reading a file long after the share sheet is gone. */
    fun removeOldFiles() {
        val limit = System.currentTimeMillis() - TimeUnit.HOURS.toMillis(1)
        root.listFiles()?.filter { it.lastModified() < limit }?.forEach { it.deleteRecursively() }
    }

    suspend fun files(photos: List<Photo>): List<File> = withContext(Dispatchers.IO) {
        val folder = File(root, UUID.randomUUID().toString())
        var isDone = false
        try {
            photos.mapIndexed { index, photo ->
                currentCoroutineContext().ensureActive()
                // A folder per item keeps equal file names apart.
                val target = File(folder, index.toString())
                if (!target.mkdirs()) throw IOException("No space for copies")
                copy(photo, target).also { it.setLastModified(photo.takenAt) }
            }.also { isDone = true }
        } finally {
            if (!isDone) folder.deleteRecursively()
        }
    }

    fun intent(files: List<File>): Intent {
        val uris = files.map { FileProvider.getUriForFile(context, "${context.packageName}.share", it) }
        val types = files.map { MimeTypeMap.getSingleton().getMimeTypeFromExtension(it.extension.lowercase()) ?: "*/*" }.distinct()
        val send = if (uris.size == 1) {
            Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, uris.first())
        } else {
            Intent(Intent.ACTION_SEND_MULTIPLE).putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(uris))
        }
        send.type = types.singleOrNull() ?: types.map { it.substringBefore('/') }.distinct().singleOrNull()?.let { "$it/*" } ?: "*/*"
        send.clipData = ClipData.newRawUri(null, uris.first()).apply { uris.drop(1).forEach { addItem(ClipData.Item(it)) } }
        send.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        return Intent.createChooser(send, null)
    }

    private suspend fun copy(photo: Photo, folder: File): File {
        val name = File(source.details(photo).name).name.ifEmpty { "photo" }
        if (photo.isVideo) {
            val draft = File(folder, "video")
            val extension = CleanVideo.copy(context, source.video(photo), draft)
            return draft.renamedTo("${name.substringBeforeLast('.')}.$extension")
        }
        val bytes = source.original(photo).use { it.readBytes() }
        val clean = CleanImage.clean(bytes)
        val file = if (clean != null) {
            File(folder, name).apply { writeBytes(clean) }
        } else {
            File(folder, "${name.substringBeforeLast('.')}.jpg").apply { encodeAgain(bytes, this) }
        }
        val exif = ExifInterface(file)
        if (exif.latLong != null || exif.hasAttribute(ExifInterface.TAG_XMP)) throw IOException("Location still present")
        return file
    }

    /** For HEIC, AVIF, raw and everything else: a fresh JPEG cannot carry anything along. */
    private fun encodeAgain(bytes: ByteArray, target: File) {
        val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(bytes))) { decoder, _, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        }
        try {
            if (!target.outputStream().use { bitmap.compress(Bitmap.CompressFormat.JPEG, 95, it) }) throw IOException("Encoding failed")
        } finally {
            bitmap.recycle()
        }
        val old = ExifInterface(bytes.inputStream())
        val new = ExifInterface(target)
        for (tag in listOf(ExifInterface.TAG_DATETIME_ORIGINAL, ExifInterface.TAG_DATETIME, ExifInterface.TAG_MAKE, ExifInterface.TAG_MODEL)) {
            old.getAttribute(tag)?.let { new.setAttribute(tag, it) }
        }
        new.saveAttributes()
    }

    private fun File.renamedTo(name: String): File {
        val target = resolveSibling(name)
        if (target != this && !renameTo(target)) throw IOException("Renaming failed")
        return target
    }
}
