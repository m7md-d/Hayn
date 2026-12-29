package app.naqaa.hayn

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.GlObjectsProvider
import androidx.media3.common.GlTextureInfo
import androidx.media3.common.VideoFrameProcessingException
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.GlShaderProgram
import androidx.media3.extractor.DefaultExtractorInput
import androidx.media3.extractor.DiscardingTrackOutput
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorOutput
import androidx.media3.extractor.PositionHolder
import androidx.media3.extractor.SeekMap
import androidx.media3.extractor.TrackOutput
import androidx.media3.extractor.mp4.Mp4Extractor
import java.io.File
import java.io.RandomAccessFile
import java.util.concurrent.Executor

/** Presentation times in the same MP4 sample index used by Transformer. */
@OptIn(UnstableApi::class)
internal class VideoTiming private constructor(
    val startUs: Long,
    val endUs: Long,
    val videoReadStartUs: Long,
    val videoReadEndUs: Long,
    val audio: AudioWindow?,
    val firstOutputUs: Long,
    private val pictures: List<Long>,
    private val fps: Int,
) {
    val durationUs: Long get() = endUs - startUs

    data class AudioWindow(val readStartUs: Long, val readEndUs: Long, val outputEndUs: Long)

    companion object {
        private fun slotTime(slot: Long, fps: Int) = (slot * 1_000_000L + fps / 2) / fps

        fun read(file: File, startUs: Long, endUs: Long, fps: Int): VideoTiming {
            require(startUs >= 0 && endUs > startUs && fps >= 0)
            val mp4 = Mp4Extractor()
            var videoTrack = C.INDEX_UNSET
            var audioTrackFormat: Format? = null
            var audioTrackDurationUs = C.TIME_UNSET
            var foundAudio = false
            var indexed = false
            mp4.init(object : ExtractorOutput {
                override fun track(id: Int, type: Int): TrackOutput {
                    val discard = DiscardingTrackOutput()
                    if (type == C.TRACK_TYPE_VIDEO && videoTrack == C.INDEX_UNSET) videoTrack = id
                    if (type != C.TRACK_TYPE_AUDIO || foundAudio) return discard
                    foundAudio = true
                    return object : TrackOutput by discard {
                        override fun format(format: Format) { audioTrackFormat = format }
                        override fun durationUs(durationUs: Long) { audioTrackDurationUs = durationUs }
                    }
                }

                override fun endTracks() { indexed = true }
                override fun seekMap(seekMap: SeekMap) {}
            })
            try {
                // Skip large media atoms by seeking their offsets. Only the
                // sample index is needed, even when the cut is deep in a file.
                RandomAccessFile(file, "r").use { input ->
                    fun at(position: Long): DefaultExtractorInput {
                        input.seek(position)
                        return DefaultExtractorInput(input::read, position, input.length())
                    }
                    var source = at(0)
                    val seek = PositionHolder()
                    while (!indexed && !Thread.currentThread().isInterrupted) {
                        when (mp4.read(source, seek)) {
                            Extractor.RESULT_SEEK -> if (!indexed) source = at(seek.position)
                            Extractor.RESULT_END_OF_INPUT -> break
                        }
                    }
                }
                check(indexed && videoTrack != C.INDEX_UNSET) { "video sample index" }
                val timestamps = mp4.getSampleTimestampsUs(videoTrack)
                var prefixMax = Long.MIN_VALUE
                var readEnd = endUs
                var active = Long.MIN_VALUE
                var activeReadEnd = Long.MIN_VALUE
                val visible = ArrayList<Long>()
                for (pts in timestamps) {
                    prefixMax = maxOf(prefixMax, pts)
                    if (pts <= startUs && pts >= active) {
                        active = pts
                        activeReadEnd = prefixMax
                    } else if (pts > startUs && pts < endUs - 1) {
                        // Media3 rounds a frame's time down and [endUs] may be
                        // the same time rounded up: that frame is past the cut.
                        visible.add(pts)
                        readEnd = maxOf(readEnd, prefixMax + 1)
                    }
                }
                if (active != Long.MIN_VALUE) {
                    visible.add(active)
                    readEnd = maxOf(readEnd, activeReadEnd + 1)
                }
                visible.sort()
                val pictures = visible.distinct()
                val first = pictures.firstOrNull() ?: error("no picture in cut")
                val audio = if (!foundAudio || audioTrackDurationUs in 0..startUs) {
                    null
                } else {
                    val audibleEnd = if (audioTrackDurationUs > 0) minOf(endUs, audioTrackDurationUs) else endUs
                    val delayUs = audioTrackFormat?.let {
                        if (it.sampleRate > 0 && it.encoderDelay > 0) {
                            it.encoderDelay * 1_000_000L / it.sampleRate
                        } else 0
                    } ?: 0
                    // Mp4Extractor keeps the packet PTS before subtracting
                    // priming. Clipping a nonzero start drops that priming
                    // metadata, so move the read window into packet time.
                    AudioWindow(
                        if (startUs == 0L) 0 else startUs + delayUs,
                        audibleEnd + delayUs,
                        audibleEnd - startUs,
                    )
                }
                val firstPictureUs = (first - startUs).coerceAtLeast(0)
                val firstOutputUs = if (fps == 0) firstPictureUs else {
                    slotTime((firstPictureUs * fps + 999_999) / 1_000_000, fps)
                }
                check(firstOutputUs < endUs - startUs) { "no output picture in cut" }
                return VideoTiming(startUs, endUs, first.coerceAtLeast(0), readEnd, audio, firstOutputUs, pictures, fps)
            } finally {
                mp4.release()
            }
        }
    }

    fun shader(): GlShaderProgram = Shader()

    private inner class Shader : GlShaderProgram {
        private lateinit var input: GlShaderProgram.InputListener
        private lateinit var output: GlShaderProgram.OutputListener
        private lateinit var errorExecutor: Executor
        private lateinit var errors: GlShaderProgram.ErrorListener
        private var pending: GlTextureInfo? = null
        private var pictureIndex = 0
        private var slot = 0L
        private var nextUs = 0L
        private var untilUs = 0L
        private var outputPending = false
        private var ended = false

        override fun setInputListener(listener: GlShaderProgram.InputListener) {
            input = listener
            input.onReadyToAcceptInputFrame()
        }

        override fun setOutputListener(listener: GlShaderProgram.OutputListener) { output = listener }

        override fun setErrorListener(executor: Executor, listener: GlShaderProgram.ErrorListener) {
            errorExecutor = executor
            errors = listener
        }

        override fun queueInputFrame(
            provider: GlObjectsProvider,
            frame: GlTextureInfo,
            presentationTimeUs: Long,
        ) {
            val sourceUs = presentationTimeUs + videoReadStartUs
            val expected = pictures.getOrNull(pictureIndex)
            if (expected == null || sourceUs < expected - 1) {
                input.onInputFrameProcessed(frame)
                input.onReadyToAcceptInputFrame()
                return
            }
            if (sourceUs > expected + 1) {
                fail()
                return
            }
            pending = frame
            pictureIndex++
            val following = pictures.getOrNull(pictureIndex) ?: endUs
            untilUs = following - startUs
            if (fps == 0) {
                nextUs = (expected - startUs).coerceAtLeast(0)
                outputPending = true
            } else {
                while (slotTime() < firstOutputUs) slot++
                nextUs = slotTime()
                outputPending = nextUs < untilUs
            }
            sendOrReturn()
        }

        private fun slotTime() = slotTime(slot, fps)

        private fun sendOrReturn() {
            val frame = checkNotNull(pending)
            if (outputPending) {
                val time = nextUs
                if (fps > 0) {
                    slot++
                    nextUs = slotTime()
                    outputPending = nextUs < untilUs
                } else {
                    outputPending = false
                }
                output.onOutputFrameAvailable(frame, time)
            } else {
                pending = null
                input.onInputFrameProcessed(frame)
                if (ended) finish() else input.onReadyToAcceptInputFrame()
            }
        }

        override fun releaseOutputFrame(frame: GlTextureInfo) { sendOrReturn() }

        override fun signalEndOfCurrentInputStream() {
            ended = true
            if (pending == null) finish()
        }

        private fun finish() {
            if (pictureIndex == pictures.size) output.onCurrentOutputStreamEnded() else fail()
        }

        private fun fail() {
            errorExecutor.execute {
                errors.onError(VideoFrameProcessingException("Missing source presentation sample"))
            }
        }

        override fun flush() {
            release()
            input.onFlush()
            input.onReadyToAcceptInputFrame()
        }

        override fun release() {
            pending = null
            ended = false
            pictureIndex = 0
            slot = 0
            outputPending = false
        }
    }
}
