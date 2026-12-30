package photos.app.data

import android.Manifest
import android.annotation.SuppressLint
import android.content.ContentResolver
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.database.ContentObserver
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import android.provider.MediaStore
import android.provider.MediaStore.MediaColumns
import android.util.Size
import androidx.core.net.toUri
import androidx.exifinterface.media.ExifInterface
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import photos.app.R
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.text.Collator
import java.util.Locale

/** The photos on this device, read from Android's MediaStore. */
class DeviceSource(private val context: Context) : PhotoSource {
    private val resolver: ContentResolver get() = context.contentResolver

    // Decoding more pictures at once only makes each of them later.
    @OptIn(ExperimentalCoroutinesApi::class)
    private val decoding = Dispatchers.IO.limitedParallelism(4)

    private val background = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val exifDates by lazy { ExifDates(resolver, File(context.filesDir, "exif-dates")) }
    private val readingDates = Mutex()
    private val datesRead = MutableSharedFlow<Unit>(extraBufferCapacity = 1)

    override val changes: Flow<Unit> = merge(datesRead, mediaStoreChanges())

    private fun mediaStoreChanges(): Flow<Unit> = callbackFlow {
        val observer = object : ContentObserver(null) {
            override fun onChange(selfChange: Boolean) {
                trySend(Unit)
            }
        }
        resolver.registerContentObserver(files, true, observer)
        awaitClose { resolver.unregisterContentObserver(observer) }
    }

    override suspend fun photos(): List<Photo> = query(trashed = false)

    override suspend fun trashed(): List<Photo> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) query(trashed = true) else emptyList()

    private suspend fun query(trashed: Boolean): List<Photo> = withContext(Dispatchers.IO) {
        val canFavorite = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
        val columns = listOfNotNull(
            MediaColumns._ID, MediaStore.Files.FileColumns.MEDIA_TYPE, MediaColumns.VOLUME_NAME, MediaColumns.RELATIVE_PATH,
            MediaColumns.DATE_TAKEN, MediaColumns.DATE_MODIFIED, MediaColumns.WIDTH, MediaColumns.HEIGHT, MediaColumns.DURATION,
            if (canFavorite) MediaColumns.IS_FAVORITE else null,
        )
        val arguments = Bundle().apply {
            putString(
                ContentResolver.QUERY_ARG_SQL_SELECTION,
                "${MediaStore.Files.FileColumns.MEDIA_TYPE} IN (${MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE}, ${MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO})",
            )
            if (trashed && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) putInt(MediaStore.QUERY_ARG_MATCH_TRASHED, MediaStore.MATCH_ONLY)
        }
        val cursor = resolver.query(files, columns.toTypedArray(), arguments, null) ?: throw IOException("The media library does not answer")
        cursor.use {
            val albumIds = HashMap<String, String>()
            val result = ArrayList<Photo>(it.count)
            val undated = ArrayList<Undated>()
            while (it.moveToNext()) {
                val isVideo = it.getInt(1) == MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO
                val volume = it.getString(2)
                val collection = if (isVideo) MediaStore.Video.Media.getContentUri(volume) else MediaStore.Images.Media.getContentUri(volume)
                val path = it.getString(3)
                val id = ContentUris.withAppendedId(collection, it.getLong(0)).toString()
                val modified = it.getLong(5)
                val fromExif = if (it.isNull(4) && !isVideo) exifDates.known(id, modified) else 0
                if (fromExif == null) undated += Undated(result.size, id, modified)
                val taken = it.getLong(4).takeIf { date -> date > 0 } ?: fromExif ?: 0
                result += Photo(
                    id = id,
                    isVideo = isVideo,
                    // Received pictures often carry no date of their own.
                    takenAt = if (taken > 0) taken else modified * 1000,
                    width = it.getInt(6),
                    height = it.getInt(7),
                    durationMs = it.getLong(8),
                    isFavorite = canFavorite && it.getInt(9) == 1,
                    isScreenshot = path != null && "/Screenshots/" in path,
                    albumId = path?.let { albumIds.getOrPut("$volume/$path") { "$volume/$path" } },
                )
            }
            if (undated.isNotEmpty()) readDates(undated, result, forgetsOthers = !trashed)
            result.sortWith(compareByDescending(Photo::takenAt).thenByDescending(Photo::id))
            result
        }
    }

    private class Undated(val index: Int, val id: String, val modified: Long)

    /** Rather waits a little than showing pictures on the wrong day. With very many the rest follows in the background. */
    private suspend fun readDates(undated: List<Undated>, into: MutableList<Photo>, forgetsOthers: Boolean) {
        val ids = if (forgetsOthers) into.mapTo(HashSet()) { it.id } else null
        val reading = background.launch {
            // One at a time, so that a reload in between does not read the same files again.
            readingDates.withLock {
                // Saved in between, so that closing the app does not lose everything.
                for (batch in undated.filter { exifDates.known(it.id, it.modified) == null }.chunked(400)) {
                    coroutineScope {
                        for (part in batch.chunked(100)) launch(decoding) { for (item in part) exifDates.read(item.id, item.modified) }
                    }
                    exifDates.save(null)
                }
                if (ids != null) exifDates.save(ids)
            }
        }
        val isDone = withTimeoutOrNull(10_000) { reading.join() } != null
        for (item in undated) {
            val taken = exifDates.known(item.id, item.modified) ?: 0
            if (taken > 0) into[item.index] = into[item.index].copy(takenAt = taken)
        }
        if (!isDone) reading.invokeOnCompletion { datesRead.tryEmit(Unit) }
    }

    /** Folders are the only kind of album every gallery on the device agrees on. */
    override suspend fun albums(photos: List<Photo>): List<Album> = withContext(Dispatchers.Default) {
        val collator = Collator.getInstance()
        // The app's own context can still have the language of the device when another one is chosen for the app.
        val texts = context.createConfigurationContext(Configuration(context.resources.configuration).apply { setLocale(Locale.getDefault()) })
        photos.groupBy { it.albumId }.mapNotNull { (id, items) ->
            val folder = id?.let(DeviceFolder::of) ?: return@mapNotNull null
            Album(id, title(folder, texts), items.size, items.first(), canAdd = folder.canReceive, canRename = folder.canRename)
        }.sortedWith { a, b -> collator.compare(a.title, b.title) }
    }

    private fun title(folder: DeviceFolder, texts: Context) = when (folder.path) {
        "DCIM/Camera/" -> texts.getString(R.string.album_camera)
        "DCIM/Screenshots/", "Pictures/Screenshots/" -> texts.getString(R.string.screenshots)
        else -> folder.name
    }

    override suspend fun thumbnail(photo: Photo, side: Int): Bitmap = withContext(decoding) {
        suspendCancellableCoroutine { continuation ->
            val signal = CancellationSignal()
            continuation.invokeOnCancellation { signal.cancel() }
            continuation.resumeWith(runCatching { resolver.loadThumbnail(photo.uri, Size(side, side), signal) })
        }
    }

    override suspend fun image(photo: Photo, maxSide: Int): Bitmap = withContext(decoding) {
        ImageDecoder.decodeBitmap(ImageDecoder.createSource(resolver, photo.uri)) { decoder, info, _ ->
            val longest = maxOf(info.size.width, info.size.height)
            if (longest > maxSide) {
                decoder.setTargetSize(
                    (info.size.width.toLong() * maxSide / longest).toInt().coerceAtLeast(1),
                    (info.size.height.toLong() * maxSide / longest).toInt().coerceAtLeast(1),
                )
            }
        }
    }

    override fun video(photo: Photo): Uri = photo.uri

    // The caller closes it.
    @SuppressLint("Recycle")
    override suspend fun original(photo: Photo): InputStream = withContext(Dispatchers.IO) {
        resolver.openInputStream(photo.uri) ?: throw IOException("The file cannot be opened")
    }

    override suspend fun details(photo: Photo): PhotoDetails = withContext(Dispatchers.IO) {
        val columns = arrayOf(MediaColumns.DISPLAY_NAME, MediaColumns.MIME_TYPE, MediaColumns.SIZE)
        val base = resolver.query(photo.uri, columns, null, null, null)?.use {
            if (!it.moveToFirst()) return@use null
            PhotoDetails(
                name = it.getString(0).orEmpty(),
                mimeType = it.getString(1).orEmpty(),
                bytes = if (it.isNull(2)) null else it.getLong(2),
                folder = photo.albumId?.let(DeviceFolder::of)?.path?.trimEnd('/'),
                camera = null,
                location = null,
            )
        } ?: throw IOException("The file is gone")
        if (photo.isVideo) base.copy(location = videoLocation(photo)) else withExif(base, photo)
    }

    private fun withExif(base: PhotoDetails, photo: Photo): PhotoDetails = try {
        resolver.openInputStream(photo.uriWithLocation)?.use { stream ->
            val exif = ExifInterface(stream)
            val make = exif.getAttribute(ExifInterface.TAG_MAKE)?.trim().orEmpty()
            val model = exif.getAttribute(ExifInterface.TAG_MODEL)?.trim().orEmpty()
            base.copy(
                camera = (if (model.startsWith(make, ignoreCase = true)) model else "$make $model").trim().ifEmpty { null },
                location = exif.latLong?.let { (latitude, longitude) -> PhotoDetails.Location(latitude, longitude) },
            )
        } ?: base
    } catch (_: IOException) {
        // Not every format carries Exif. The other facts are still worth showing.
        base
    }

    private fun videoLocation(photo: Photo): PhotoDetails.Location? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(context, photo.uriWithLocation)
            val text = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_LOCATION).orEmpty()
            val (latitude, longitude) = Regex("^([+-][\\d.]+)([+-][\\d.]+)").find(text)?.destructured ?: return null
            PhotoDetails.Location(latitude.toDoubleOrNull() ?: return null, longitude.toDoubleOrNull() ?: return null)
        } catch (_: RuntimeException) {
            // Thrown for every video the system cannot read.
            null
        } finally {
            retriever.release()
        }
    }

    /** Android removes the location from files unless it is asked for explicitly. */
    private val Photo.uriWithLocation: Uri
        get() = if (context.checkSelfPermission(Manifest.permission.ACCESS_MEDIA_LOCATION) == PackageManager.PERMISSION_GRANTED) {
            MediaStore.setRequireOriginal(uri)
        } else {
            uri
        }

    private companion object {
        val files: Uri = MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL)
    }
}

/** Only valid for photos that [DeviceSource] delivered. */
internal val Photo.uri: Uri get() = id.toUri()

/** A folder on one of the device's storage volumes, the way MediaStore names it: `DCIM/Camera/`. */
data class DeviceFolder(val volume: String, val path: String) {
    val name get() = path.trimEnd('/').substringAfterLast('/')

    /** Android only lets pictures be moved to these places. Favorites, trash and moving need Android 11. */
    val canReceive get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && (path.startsWith("DCIM/") || path.startsWith("Pictures/"))

    /** Folders of the camera and of other apps keep their names, otherwise those apps would start them again. */
    val canRename get() = canReceive && path.startsWith("Pictures/") && path.count { it == '/' } == 2 && name != "Screenshots"

    companion object {
        fun of(albumId: String) = DeviceFolder(albumId.substringBefore('/'), albumId.substringAfter('/'))
    }
}
