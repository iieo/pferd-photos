package photos.app.data

import android.graphics.Bitmap
import android.net.Uri
import kotlinx.coroutines.flow.Flow
import java.io.InputStream

data class Photo(
    /** Unique across all sources. Only the source that delivered the photo knows what it means. */
    val id: String,
    val isVideo: Boolean,
    /** Milliseconds since 1970. */
    val takenAt: Long,
    val width: Int,
    val height: Int,
    val durationMs: Long,
    val isFavorite: Boolean,
    val isScreenshot: Boolean,
    val albumId: String?,
)

data class Album(
    val id: String,
    val title: String,
    val count: Int,
    val cover: Photo,
    val canAdd: Boolean,
    val canRename: Boolean,
)

data class PhotoDetails(
    val name: String,
    val mimeType: String,
    val bytes: Long?,
    val folder: String?,
    val camera: String?,
    val location: Location?,
) {
    data class Location(val latitude: Double, val longitude: Double)
}

/** Where photos come from. Today the device, later also the server. */
interface PhotoSource {
    /** Emits whenever the content may have changed. */
    val changes: Flow<Unit>

    /** Newest first. */
    suspend fun photos(): List<Photo>

    /** What was deleted and can still be brought back. */
    suspend fun trashed(): List<Photo>

    suspend fun albums(photos: List<Photo>): List<Album>

    /** A square-ish preview. */
    suspend fun thumbnail(photo: Photo, side: Int): Bitmap

    /** The whole picture, at most [maxSide] pixels on its longer side. */
    suspend fun image(photo: Photo, maxSide: Int): Bitmap

    fun video(photo: Photo): Uri

    suspend fun details(photo: Photo): PhotoDetails

    /** The unchanged original file. The caller closes the stream. */
    suspend fun original(photo: Photo): InputStream
}
