package photos.app.share

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.net.Uri
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import kotlin.math.abs

/**
 * Writes picture and sound of a video into a new file without encoding them again. Everything else in the file stays
 * behind: the location, camera notes and the tracks some cameras use to record GPS positions.
 */
object CleanVideo {
    private const val SMALLEST_BUFFER = 4 * 1024 * 1024
    private val webmTypes = setOf("video/x-vnd.on2.vp8", "video/x-vnd.on2.vp9", "audio/vorbis", "audio/opus")

    /** Returns the file extension that fits the written content. */
    suspend fun copy(context: Context, source: Uri, target: File): String {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(context, source, null)
            val formats = (0..<extractor.trackCount).map { it to extractor.getTrackFormat(it) }
            val videos = formats.filter { it.second.type.startsWith("video/") }
            // Dolby Vision files list the same picture a second time in a form every player understands.
            val video = videos.firstOrNull { it.second.type != MediaFormat.MIMETYPE_VIDEO_DOLBY_VISION } ?: videos.firstOrNull()
                ?: throw IOException("No video track")
            val tracks = listOf(video) + formats.filter { it.second.type.startsWith("audio/") }
            val isWebm = tracks.all { it.second.type in webmTypes }
            write(extractor, tracks, target, isWebm)
            verify(target, video.second)
            return if (isWebm) "webm" else "mp4"
        } catch (error: RuntimeException) {
            // MediaMuxer and MediaExtractor report unsupported content with unchecked exceptions.
            throw IOException("Video could not be copied", error)
        } finally {
            extractor.release()
        }
    }

    private suspend fun write(extractor: MediaExtractor, tracks: List<Pair<Int, MediaFormat>>, target: File, isWebm: Boolean) {
        val muxer = MediaMuxer(target.path, if (isWebm) MediaMuxer.OutputFormat.MUXER_OUTPUT_WEBM else MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        try {
            val outputs = tracks.associate { (index, format) ->
                extractor.selectTrack(index)
                index to muxer.addTrack(format)
            }
            muxer.setOrientationHint(tracks.first().second.number(MediaFormat.KEY_ROTATION))
            muxer.start()
            val buffer = ByteBuffer.allocate(maxOf(SMALLEST_BUFFER, tracks.maxOf { it.second.number(MediaFormat.KEY_MAX_INPUT_SIZE) }))
            val info = MediaCodec.BufferInfo()
            while (extractor.sampleTrackIndex >= 0) {
                currentCoroutineContext().ensureActive()
                val size = extractor.readSampleData(buffer, 0)
                if (size < 0) break
                val isKeyFrame = extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0
                info.set(0, size, extractor.sampleTime.coerceAtLeast(0), if (isKeyFrame) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
                muxer.writeSampleData(outputs.getValue(extractor.sampleTrackIndex), buffer, info)
                extractor.advance()
            }
            muxer.stop()
        } finally {
            muxer.release()
        }
    }

    private fun verify(file: File, video: MediaFormat) {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(file.path)
            if (retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_LOCATION) != null) throw IOException("Location still present")
            val written = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0
            val expected = if (video.containsKey(MediaFormat.KEY_DURATION)) video.getLong(MediaFormat.KEY_DURATION) / 1000 else written
            if (abs(written - expected) > 1500) throw IOException("Copy is incomplete")
        } finally {
            retriever.release()
        }
    }

    private val MediaFormat.type get() = getString(MediaFormat.KEY_MIME).orEmpty()
    private fun MediaFormat.number(key: String) = if (containsKey(key)) getInteger(key) else 0
}
