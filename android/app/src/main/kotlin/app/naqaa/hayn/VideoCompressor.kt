package app.naqaa.hayn

import android.content.Context
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.Metadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.container.Mp4OrientationData
import androidx.media3.effect.Crop
import androidx.media3.effect.GlEffect
import androidx.media3.effect.Presentation
import androidx.media3.muxer.BufferInfo
import androidx.media3.muxer.Mp4Muxer
import androidx.media3.muxer.Muxer
import androidx.media3.muxer.MuxerException
import androidx.media3.muxer.MuxerUtil
import androidx.media3.muxer.SeekableMuxerOutput
import androidx.media3.transformer.AudioEncoderSettings
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.EncoderSelector
import androidx.media3.transformer.EncoderUtil
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.InAppMp4Muxer
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.TransformationRequest
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import com.google.common.collect.ImmutableList
import java.io.File
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import java.util.concurrent.Future

// ─────────────────────────────────────────────────────────────────────────────
// VideoCompressor — re-encodes a video smaller with the phone's HARDWARE
// encoder only (user decision 2026-12-01), through Media3 Transformer
// (docs/27 §5: +138 KB over the ExoPlayer the app already ships). DarkVid
// plans the numbers (size, frame rate, bit rate); this runs them:
//   • H.265 or H.264 at the planned bit rate (VBR, the mode both phones take);
//   • scaled to the planned short side, rotation applied by Media3;
//   • frames scheduled on the requested output grid when lowering the rate;
//   • HDR kept (HEVC Main10) or tone-mapped to SDR (H.264, or no 10-bit
//     encoder), as the image policy does (2026-09-28);
//   • audio copied as it is, or re-encoded to AAC at a chosen bit rate.
// Transformer runs on the main looper; Dart polls progress by job id.
// ─────────────────────────────────────────────────────────────────────────────

@OptIn(UnstableApi::class)
object VideoCompressor {
    private const val TAG = "HaynVideoCompress"
    private data class Job(
        val done: (Map<String, Any?>?, String?) -> Unit,
        var transformer: Transformer? = null,
        var preparation: Future<*>? = null,
    )
    private val jobs = HashMap<String, Job>()
    private val planner = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    // Isolated QA app on the Android emulator can exercise Media3's real
    // software codec. Store and device builds keep their hardware requirement.
    private fun emulatorQa(context: Context) =
        context.packageName.endsWith(".upscaleqa") && Build.HARDWARE == "ranchu"

    /** Hardware video encoders on this device. */
    fun encoders(context: Context): Map<String, Boolean> {
        val hw = MediaCodecList(MediaCodecList.ALL_CODECS).codecInfos.filter {
            it.isEncoder && (emulatorQa(context) || Build.VERSION.SDK_INT < 29 || it.isHardwareAccelerated)
        }
        fun has(mime: String) = hw.any { c -> c.supportedTypes.any { it.equals(mime, true) } }
        val main10 = hw.any { c ->
            c.supportedTypes.any { it.equals(MimeTypes.VIDEO_H265, true) } &&
                c.getCapabilitiesForType(MimeTypes.VIDEO_H265).profileLevels.any {
                    it.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10 ||
                        it.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10
                }
        }
        return mapOf(
            "hevc" to has(MimeTypes.VIDEO_H265),
            "avc" to has(MimeTypes.VIDEO_H264),
            "hevc10bit" to main10,
        )
    }

    /** Hardware encoders only; none means the export fails, not a slow CPU encode. */
    private val hardwareOnly = EncoderSelector { mime ->
        ImmutableList.copyOf(
            EncoderUtil.getSupportedEncoders(mime).filter { EncoderUtil.isHardwareAccelerated(it, mime) },
        )
    }

    // The file is complete before we save it. Reserving front-of-file space
    // for streaming adds about 400 KB to short spatial edits.
    private fun localMuxer(timing: VideoTiming?) = object : Muxer.Factory by InAppMp4Muxer.Factory() {
        override fun create(path: String): Muxer {
            val stream = try {
                FileOutputStream(path)
            } catch (error: FileNotFoundException) {
                throw MuxerException("Cannot open output file", error)
            }
            val muxer = Mp4Muxer.Builder(SeekableMuxerOutput.of(stream))
                .setAttemptStreamableOutputEnabled(false)
                .build()
            return object : Muxer by muxer {
                private val endByTrack = mutableMapOf<Int, Long>()
                private val startedTracks = mutableSetOf<Int>()
                private var videoTrack = C.INDEX_UNSET

                override fun addTrack(format: Format): Int {
                    val track = muxer.addTrack(format)
                    if (MimeTypes.isVideo(format.sampleMimeType)) {
                        muxer.addMetadataEntry(Mp4OrientationData(format.rotationDegrees))
                        videoTrack = track
                        if (timing != null) endByTrack[track] = timing.durationUs
                    } else if (MimeTypes.isAudio(format.sampleMimeType)) {
                        timing?.audio?.let { endByTrack[track] = it.outputEndUs }
                    }
                    return track
                }

                override fun writeSampleData(trackId: Int, data: ByteBuffer, info: BufferInfo) {
                    val end = endByTrack[trackId]
                    val pts = if (trackId == videoTrack && trackId !in startedTracks &&
                        info.presentationTimeUs == 0L && timing != null
                    ) timing.firstOutputUs else info.presentationTimeUs
                    if (end != null && pts >= end) {
                        if (trackId == videoTrack) {
                            throw MuxerException("Video frame exceeds the cut", IllegalArgumentException())
                        }
                        return
                    }
                    startedTracks.add(trackId)
                    muxer.writeSampleData(trackId, data, BufferInfo(pts, info.size, info.flags))
                }

                override fun close() {
                    try {
                        for ((track, end) in endByTrack) {
                            if (track in startedTracks) {
                                muxer.writeSampleData(
                                    track, ByteBuffer.allocate(0),
                                    BufferInfo(end, 0, C.BUFFER_FLAG_END_OF_STREAM),
                                )
                            }
                        }
                    } finally {
                        muxer.close()
                    }
                }

                override fun addMetadataEntry(entry: Metadata.Entry) {
                    if (MuxerUtil.isMetadataSupported(entry)) muxer.addMetadataEntry(entry)
                }
            }
        }
    }

    fun start(
        context: Context,
        id: String,
        input: String,
        output: String,
        hevc: Boolean,
        bitrate: Int,
        shortSide: Int,
        width: Int,
        height: Int,
        fps: Int,
        keepHdr: Boolean,
        audioBitrate: Int,
        startUs: Long?,
        endUs: Long?,
        crop: List<Double>?,
        upscaleInput: List<Int>?,
        photoModel: Boolean,
        done: (Map<String, Any?>?, String?) -> Unit,
    ) {
        require((startUs == null) == (endUs == null) && (startUs != null || fps == 0))
        check(id !in jobs)
        val job = Job(done)
        jobs[id] = job
        fun begin(timing: VideoTiming?) {
            if (jobs[id] !== job) return
            try {
                export(
                    context, id, input, output, hevc, bitrate, shortSide, width, height,
                    keepHdr, audioBitrate, crop, upscaleInput, photoModel, timing, job,
                )
            } catch (error: Exception) {
                jobs.remove(id)
                Log.w(TAG, "export setup failed: ${error.javaClass.simpleName}")
                job.done(null, "export:setup:${error.javaClass.simpleName}")
            }
        }
        if (startUs == null || endUs == null) {
            begin(null)
        } else {
            job.preparation = planner.submit {
                val timing = runCatching { VideoTiming.read(File(input), startUs, endUs, fps) }
                main.post {
                    if (jobs[id] !== job) return@post
                    job.preparation = null
                    timing.onSuccess(::begin).onFailure {
                        jobs.remove(id)
                        Log.w(TAG, "timing index failed: ${it.javaClass.simpleName}")
                        job.done(null, "export:timing:${it.javaClass.simpleName}")
                    }
                }
            }
        }
    }

    private fun export(
        context: Context,
        id: String,
        input: String,
        output: String,
        hevc: Boolean,
        bitrate: Int,
        shortSide: Int,
        width: Int,
        height: Int,
        keepHdr: Boolean,
        audioBitrate: Int,
        crop: List<Double>?,
        upscaleInput: List<Int>?,
        photoModel: Boolean,
        timing: VideoTiming?,
        job: Job,
    ) {
        require(upscaleInput == null || (upscaleInput.size == 2 && upscaleInput.all { it > 0 }))
        val inputWidth = upscaleInput?.get(0) ?: width
        val inputHeight = upscaleInput?.get(1) ?: height
        val settings = VideoEncoderSettings.Builder()
            .setBitrate(bitrate)
            .setBitrateMode(MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR)
            .build()
        val factory = DefaultEncoderFactory.Builder(context.applicationContext)
            .setVideoEncoderSelector(if (emulatorQa(context)) EncoderSelector.DEFAULT else hardwareOnly)
            .setRequestedVideoEncoderSettings(settings)
            .setEnableFallback(upscaleInput == null)
        // Requested audio settings make Transformer re-encode the audio (AAC)
        // instead of copying it (advanced setting, user decision 2026-12-02).
        if (audioBitrate > 0) {
            factory.setRequestedAudioEncoderSettings(
                AudioEncoderSettings.Builder().setBitrate(audioBitrate).build(),
            )
        }
        val encoders = factory.build()
        val videoEffects = buildList {
            if (crop != null) {
                require(crop.size == 4 && crop.all { it in 0.0..1.0 })
                require(crop[2] > crop[0] && crop[3] > crop[1])
                add(Crop(
                    (2 * crop[0] - 1).toFloat(), (2 * crop[2] - 1).toFloat(),
                    (1 - 2 * crop[3]).toFloat(), (1 - 2 * crop[1]).toFloat(),
                ))
                add(Presentation.createForWidthAndHeight(
                    inputWidth, inputHeight, Presentation.LAYOUT_SCALE_TO_FIT,
                ))
            } else if (shortSide > 0) {
                add(Presentation.createForShortSide(shortSide))
            }
            if (timing != null) add(GlEffect { _, _ -> timing.shader() })
            if (upscaleInput != null) {
                add(GlEffect { effectContext, _ -> QuickSRNetVideo(effectContext, inputWidth, inputHeight, photoModel) })
                if (width != inputWidth * 2 || height != inputHeight * 2) {
                    add(Presentation.createForWidthAndHeight(
                        width, height, Presentation.LAYOUT_SCALE_TO_FIT,
                    ))
                }
            }
        }
        val uri = Uri.fromFile(File(input))
        fun media(start: Long, end: Long) = MediaItem.Builder().setUri(uri)
            .setClippingConfiguration(
                MediaItem.ClippingConfiguration.Builder().setStartPositionUs(start).setEndPositionUs(end).build(),
            ).build()
        val compositionBuilder = if (timing == null) {
            val item = EditedMediaItem.Builder(MediaItem.fromUri(uri))
                .setEffects(Effects(listOf(), videoEffects))
                .build()
            Composition.Builder(EditedMediaItemSequence.Builder(item).build())
        } else {
            val video = EditedMediaItem.Builder(media(timing.videoReadStartUs, timing.videoReadEndUs))
                .setEffects(Effects(listOf(), videoEffects))
                .build()
            val sequences = buildList {
                add(EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_VIDEO)).addItem(video).build())
                timing.audio?.let { audio ->
                    val item = EditedMediaItem.Builder(media(audio.readStartUs, audio.readEndUs)).build()
                    add(EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_AUDIO)).addItem(item).build())
                }
            }
            Composition.Builder(sequences).setTransmuxAudio(audioBitrate == 0)
        }
        val composition = compositionBuilder
            .setHdrMode(
                if (keepHdr) Composition.HDR_MODE_KEEP_HDR
                else Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL,
            )
            .build()
        // The encoder's fallback took a larger size than planned (VID-51).
        var resized = false
        val transformer = Transformer.Builder(context.applicationContext)
            .setVideoMimeType(if (hevc) MimeTypes.VIDEO_H265 else MimeTypes.VIDEO_H264)
            .apply {
                if (audioBitrate > 0) setAudioMimeType(MimeTypes.AUDIO_AAC)
                if (timing != null || crop != null) setMuxerFactory(localMuxer(timing))
            }
            .setEncoderFactory(encoders)
            .addListener(object : Transformer.Listener {
                override fun onFallbackApplied(
                    c: Composition,
                    original: TransformationRequest,
                    fallback: TransformationRequest,
                ) {
                    if (fallback.outputHeight != original.outputHeight) resized = true
                }

                override fun onCompleted(c: Composition, r: ExportResult) {
                    if (jobs.remove(id) == null) return
                    job.done(
                        mapOf(
                            "videoEncoder" to r.videoEncoderName,
                            "audioEncoder" to r.audioEncoderName,
                            "bytes" to r.fileSizeBytes,
                            "durationMs" to r.durationMs,
                            "width" to r.width,
                            "height" to r.height,
                            "averageVideoBitrate" to r.averageVideoBitrate,
                            "averageAudioBitrate" to r.averageAudioBitrate,
                            "encoderResized" to resized,
                        ),
                        null,
                    )
                }

                override fun onError(c: Composition, r: ExportResult, e: ExportException) {
                    if (jobs.remove(id) == null) return
                    // No paths in the log (rules): the code and its name only.
                    val cause = e.cause?.javaClass?.simpleName
                    Log.w(TAG, "export failed: ${e.errorCodeName}${cause?.let { ":$it" }.orEmpty()}")
                    job.done(null, "export:${e.errorCodeName}")
                }
            })
            .build()
        job.transformer = transformer
        transformer.start(composition, output)
    }

    /** 0..1, or -1 when the job is unknown or progress is not available. */
    fun progress(id: String): Double {
        val t = jobs[id]?.transformer ?: return -1.0
        val holder = ProgressHolder()
        return if (t.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) {
            holder.progress / 100.0
        } else {
            -1.0
        }
    }

    fun cancel(id: String) {
        val job = jobs.remove(id) ?: return
        job.preparation?.cancel(true)
        job.transformer?.cancel()
        job.done(null, "cancelled")
    }
}
