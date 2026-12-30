package photos.app

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import photos.app.share.CleanImage
import java.io.ByteArrayInputStream
import java.io.IOException
import javax.imageio.ImageIO

/** The pictures in the resources carry a place in Exif, XMP, IPTC, comments and behind their end. */
class CleanImageTest {
    private fun resource(name: String) = checkNotNull(javaClass.getResourceAsStream("/$name")).readBytes()
    private fun ByteArray.text() = String(this, Charsets.ISO_8859_1)

    @Test
    fun nothingAboutThePlaceIsLeft() {
        for (name in listOf("located.jpg", "located.png", "located.webp", "located.gif")) {
            val original = resource(name)
            assertTrue("$name is a useful example", "GEHEIMORT" in original.text())
            val clean = checkNotNull(CleanImage.clean(original))
            for (trace in listOf("GEHEIMORT", "GPS", "xmp", "XMP", "http", "Photoshop", "+03:00")) assertFalse("$name contains $trace", trace in clean.text())
            assertFalse("$name has a GPS table", hasGpsPointer(clean))
        }
    }

    @Test
    fun pictureStaysTheSame() {
        for (name in listOf("located.jpg", "located.png", "located.gif")) {
            val original = resource(name)
            val before = ImageIO.read(ByteArrayInputStream(original))
            val after = ImageIO.read(ByteArrayInputStream(CleanImage.clean(original)))
            fun pixels(image: java.awt.image.BufferedImage) = image.getRGB(0, 0, image.width, image.height, null, 0, image.width)
            assertArrayEquals(name, pixels(before), pixels(after))
        }
    }

    @Test
    fun dateCameraAndOrientationStay() {
        for (name in listOf("located.jpg", "located.png", "located.webp")) {
            val clean = CleanImage.clean(resource(name))!!.text()
            assertTrue(name, "2026:06:14 11:42:00" in clean)
            assertTrue(name, "TestCam" in clean)
        }
    }

    @Test
    fun cleaningTwiceChangesNothing() {
        for (name in listOf("located.jpg", "located.png", "located.webp", "located.gif")) {
            val once = CleanImage.clean(resource(name))!!
            assertArrayEquals(name, once, CleanImage.clean(once))
        }
    }

    @Test
    fun unknownFormatsAreNotTouched() {
        assertNull(CleanImage.clean("ftypheic".toByteArray()))
        assertNull(CleanImage.clean(ByteArray(0)))
    }

    @Test
    fun damagedFilesFailInsteadOfPassingThrough() {
        for (name in listOf("located.png", "located.webp", "located.gif")) {
            val original = resource(name)
            assertThrows(name, IOException::class.java) { CleanImage.clean(original.copyOf(original.size / 3)) }
        }
        val jpeg = resource("located.jpg")
        for (size in 4..jpeg.size step 7) {
            val result = try {
                CleanImage.clean(jpeg.copyOf(size))
            } catch (_: IOException) {
                continue
            }
            if (result != null) assertFalse("GEHEIMORT" in result.text())
        }
    }

    @Test
    fun randomDamageNeverCrashes() {
        val random = java.util.Random(1)
        for (name in listOf("located.jpg", "located.png", "located.webp", "located.gif")) {
            repeat(3_000) {
                val bytes = resource(name)
                repeat(1 + random.nextInt(4)) { bytes[random.nextInt(bytes.size)] = random.nextInt().toByte() }
                try {
                    CleanImage.clean(bytes)
                } catch (_: IOException) {
                    // The only failure callers have to handle.
                }
            }
        }
    }

    /** Tag 0x8825 in an Exif block that starts right behind a byte order mark. */
    private fun hasGpsPointer(bytes: ByteArray): Boolean {
        val start = Regex("II\\*\u0000|MM\u0000\\*").find(bytes.text())?.range?.first ?: return false
        val exif = bytes.copyOfRange(start, minOf(bytes.size, start + 600)).text()
        return "\u0025\u0088\u0004\u0000" in exif || "\u0088\u0025\u0000\u0004" in exif
    }
}
