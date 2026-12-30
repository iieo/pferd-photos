package photos.app.ui

import android.graphics.Bitmap
import android.util.LruCache
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import photos.app.data.Photo
import photos.app.data.PhotoSource

val LocalThumbnails = staticCompositionLocalOf<Thumbnails> { error("No thumbnails") }

/** Previews in memory. Few sizes, so that screens share them. */
class Thumbnails(private val source: PhotoSource) {
    private val cache = object : LruCache<String, Bitmap>(CACHE_BYTES) {
        override fun sizeOf(key: String, value: Bitmap) = value.allocationByteCount
    }

    fun cached(photo: Photo, pixels: Int): Bitmap? = cache[key(photo, step(pixels))]

    /** Any size will do until the right one is there. */
    fun anyCached(photo: Photo): Bitmap? = STEPS.reversed().firstNotNullOfOrNull { cache[key(photo, it)] }

    suspend fun load(photo: Photo, pixels: Int): Bitmap {
        val side = step(pixels)
        return cache[key(photo, side)] ?: source.thumbnail(photo, side).also { cache.put(key(photo, side), it) }
    }

    private fun step(pixels: Int) = STEPS.firstOrNull { it >= pixels } ?: STEPS.last()
    private fun key(photo: Photo, side: Int) = "$side ${photo.id}"

    private companion object {
        val STEPS = listOf(96, 192, 384, 768)
        const val CACHE_BYTES = 96 * 1024 * 1024
    }
}

@Composable
fun rememberThumbnail(photo: Photo?, side: Dp): ImageBitmap? {
    val thumbnails = LocalThumbnails.current
    val pixels = with(LocalDensity.current) { side.roundToPx() }
    var image by remember(photo?.id, pixels) {
        mutableStateOf(photo?.let { thumbnails.cached(it, pixels) ?: thumbnails.anyCached(it) }?.asImageBitmap())
    }
    LaunchedEffect(photo?.id, pixels) {
        if (photo == null || thumbnails.cached(photo, pixels) != null) return@LaunchedEffect
        // Skips what only flies past.
        delay(30)
        try {
            image = thumbnails.load(photo, pixels).asImageBitmap()
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            // A damaged file keeps its gray square, opening it says why.
        }
    }
    return image
}
