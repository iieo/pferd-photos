package photos.app.data

import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.IntentSender
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import androidx.annotation.ChecksSdkIntAtLeast
import androidx.annotation.RequiresApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.IOException

/**
 * Every change to the photos on the device. Android asks the person before each of them, [ask] shows that question.
 * All functions return `false` when the answer is no.
 */
class DeviceEdits(private val context: Context, private val ask: suspend (IntentSender) -> Boolean) {
    private val resolver get() = context.contentResolver

    companion object {
        /** Favorites, trash and moving came with Android 11. */
        @get:ChecksSdkIntAtLeast(api = Build.VERSION_CODES.R)
        val isSupported get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R

        /** Android refuses questions about more files than this. */
        private const val MOST_PER_QUESTION = 2000

        fun albumPath(title: String) = "Pictures/$title/"

        /** File systems reserve some characters. A leading dot would hide the folder. */
        fun isValidTitle(title: String) =
            title.isNotBlank() && title.length <= 80 && !title.startsWith('.') && title.none { it in "/\\:*?\"<>|" || it.isISOControl() }
    }

    @RequiresApi(Build.VERSION_CODES.R)
    suspend fun setFavorite(photos: List<Photo>, isFavorite: Boolean) =
        request(photos) { MediaStore.createFavoriteRequest(resolver, it, isFavorite) }

    @RequiresApi(Build.VERSION_CODES.R)
    suspend fun setTrashed(photos: List<Photo>, isTrashed: Boolean) =
        request(photos) { MediaStore.createTrashRequest(resolver, it, isTrashed) }

    /** Final. Before Android 11 there is no question, the caller has to ask. */
    suspend fun delete(photos: List<Photo>): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) return request(photos) { MediaStore.createDeleteRequest(resolver, it) }
        withContext(Dispatchers.IO) {
            val failed = photos.count { resolver.delete(it.uri, null, null) == 0 }
            if (failed > 0) throw IOException("$failed files could not be deleted")
        }
        return true
    }

    /** A file is in exactly one folder, so adding it to an album moves it there. */
    @RequiresApi(Build.VERSION_CODES.R)
    suspend fun move(photos: List<Photo>, path: String): Boolean {
        if (!request(photos) { MediaStore.createWriteRequest(resolver, it) }) return false
        moveAllowed(photos.map { it to path })
        return true
    }

    /** Puts files back that [move] has just moved. The permission for them is still valid. */
    suspend fun moveBack(photos: List<Photo>) =
        moveAllowed(photos.mapNotNull { photo -> photo.albumId?.let { photo to DeviceFolder.of(it).path } })

    private suspend fun moveAllowed(targets: List<Pair<Photo, String>>) = withContext(Dispatchers.IO) {
        var failure: Exception? = null
        for ((photo, path) in targets) {
            try {
                val values = ContentValues().apply { put(MediaStore.MediaColumns.RELATIVE_PATH, path) }
                if (resolver.update(photo.uri, values, null, null) == 0) failure = IOException("A file is gone")
            } catch (error: RuntimeException) {
                failure = error
            }
        }
        failure?.let { throw IOException("Not every file could be moved", it) }
    }

    private suspend fun request(photos: List<Photo>, create: (List<Uri>) -> PendingIntent): Boolean {
        for (part in photos.chunked(MOST_PER_QUESTION)) {
            if (!ask(create(part.map { it.uri }).intentSender)) return false
        }
        return true
    }
}
