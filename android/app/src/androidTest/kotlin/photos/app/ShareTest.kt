package photos.app

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.media.MediaMetadataRetriever
import android.net.Uri
import androidx.exifinterface.media.ExifInterface
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import photos.app.data.Album
import photos.app.data.Photo
import photos.app.data.PhotoDetails
import photos.app.data.PhotoSource
import photos.app.share.ShareExport
import java.io.File
import java.io.IOException
import java.io.InputStream

/** Checks with Android's own readers that nothing leaves the app with a place in it. */
class ShareTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val folder = File(context.cacheDir, "share-test").apply { deleteRecursively(); mkdirs() }
    private val export = ShareExport(context, Files())

    /** Files instead of the media library, which also shows that the export only needs [PhotoSource]. */
    private inner class Files : PhotoSource {
        override val changes: Flow<Unit> = emptyFlow()
        override suspend fun photos() = emptyList<Photo>()
        override suspend fun trashed() = emptyList<Photo>()
        override suspend fun albums(photos: List<Photo>) = emptyList<Album>()
        override suspend fun thumbnail(photo: Photo, side: Int): Bitmap = error("not needed")
        override suspend fun image(photo: Photo, maxSide: Int): Bitmap = error("not needed")
        override fun video(photo: Photo): Uri = Uri.fromFile(File(photo.id))
        override suspend fun details(photo: Photo) = PhotoDetails(File(photo.id).name, "", null, null, null, null)
        override suspend fun original(photo: Photo): InputStream = File(photo.id).inputStream()
    }

    private fun photo(file: File, isVideo: Boolean = false) = Photo(file.path, isVideo, 1_781_427_600_000, 0, 0, 0, false, false, null)

    private fun picture(name: String, format: Bitmap.CompressFormat): File {
        val file = File(folder, name)
        val bitmap = Bitmap.createBitmap(320, 200, Bitmap.Config.ARGB_8888).apply { eraseColor(Color.RED) }
        file.outputStream().use { bitmap.compress(format, 90, it) }
        ExifInterface(file).apply {
            setLatLong(36.4618, 25.3753)
            setAttribute(ExifInterface.TAG_DATETIME_ORIGINAL, "2026:06:14 11:42:00")
            setAttribute(ExifInterface.TAG_MODEL, "TestCam")
            setAttribute(ExifInterface.TAG_ORIENTATION, "6")
            saveAttributes()
        }
        assertNotNull("the example has a place", ExifInterface(file).latLong)
        return file
    }

    @Test
    fun picturesLoseTheirPlaceAndKeepTheRest() = runBlocking {
        val files = listOf(
            picture("a.jpg", Bitmap.CompressFormat.JPEG), picture("a.png", Bitmap.CompressFormat.PNG), picture("a.webp", Bitmap.CompressFormat.WEBP_LOSSY),
        )
        val shared = export.files(files.map { photo(it) })
        assertEquals(listOf("a.jpg", "a.png", "a.webp"), shared.map { it.name })
        for (file in shared) {
            val exif = ExifInterface(file)
            assertNull(file.name, exif.latLong)
            assertEquals(file.name, "2026:06:14 11:42:00", exif.getAttribute(ExifInterface.TAG_DATETIME_ORIGINAL))
            assertEquals(file.name, "TestCam", exif.getAttribute(ExifInterface.TAG_MODEL))
            assertEquals(file.name, 90, exif.rotationDegrees)
            assertEquals(file.name, 320, BitmapFactory.decodeFile(file.path).width)
            // The originals are never touched.
            assertNotNull(ExifInterface(File(folder, file.name)).latLong)
        }
    }

    @Test
    fun otherFormatsBecomeAFreshJpeg() = runBlocking {
        // A tiny bitmap file, a format whose hidden parts the app does not know.
        val pixels = byteArrayOf(0, 0, -1, 0)
        val header = byteArrayOf(0x42, 0x4D, 58, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0, 40, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 24, 0) + ByteArray(24)
        val file = File(folder, "b.bmp").apply { writeBytes(header + pixels) }
        val shared = export.files(listOf(photo(file))).single()
        assertEquals("b.jpg", shared.name)
        assertTrue(Color.red(BitmapFactory.decodeFile(shared.path).getPixel(0, 0)) > 200)
    }

    @Test
    fun videosLoseTheirPlace() = runBlocking {
        val file = File(folder, "c.mp4")
        InstrumentationRegistry.getInstrumentation().context.assets.open("located.mp4").use { input -> file.outputStream().use { input.copyTo(it) } }
        assertNotNull("the example has a place", location(file))
        val shared = export.files(listOf(photo(file, isVideo = true))).single()
        assertEquals("c.mp4", shared.name)
        assertNull(location(shared))
        val text = String(shared.readBytes(), Charsets.ISO_8859_1)
        for (trace in listOf("GEHEIMORT", "+36.46", "©xyz", "loci")) assertFalse(trace, trace in text)
        val retriever = MediaMetadataRetriever().apply { setDataSource(shared.path) }
        assertEquals("yes", retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO))
        assertNotNull(retriever.getFrameAtTime(1_000_000))
        retriever.release()
    }

    @Test
    fun nothingIsSharedWhenOneFileFails() {
        val good = picture("d.jpg", Bitmap.CompressFormat.JPEG)
        val broken = File(folder, "e.jpg").apply { writeBytes(good.readBytes().copyOf(300)) }
        val text = File(folder, "f.mp4").apply { writeText("not a video") }
        val before = File(context.cacheDir, "share").list().orEmpty().toSet()
        assertThrows(IOException::class.java) { runBlocking { export.files(listOf(photo(good), photo(broken))) } }
        assertThrows(IOException::class.java) { runBlocking { export.files(listOf(photo(good), photo(text, isVideo = true))) } }
        assertEquals(before, File(context.cacheDir, "share").list().orEmpty().toSet())
    }

    private fun location(file: File): String? {
        val retriever = MediaMetadataRetriever()
        retriever.setDataSource(file.path)
        return retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_LOCATION).also { retriever.release() }
    }
}
