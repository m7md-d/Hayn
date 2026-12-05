package app.naqaa.hayn

import android.content.Context
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.net.Uri
import android.os.Build
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.MediaItem
import androidx.media3.common.Format
import androidx.media3.common.Metadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.container.Mp4OrientationData
import androidx.media3.effect.Crop
import androidx.media3.effect.FrameDropEffect
import androidx.media3.effect.Presentation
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
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import com.google.common.collect.ImmutableList
import java.io.File
import java.io.FileNotFoundException
import java.io.FileOutputStream

// ─────────────────────────────────────────────────────────────────────────────
// VideoCompressor — re-encodes a video smaller with the phone's HARDWARE
// encoder only (user decision 2026-12-01), through Media3 Transformer
// (docs/27 §5: +138 KB over the ExoPlayer the app already ships). DarkVid
// plans the numbers (size, frame rate, bit rate); this runs them:
//   • H.265 or H.264 at the planned bit rate (VBR, the mode both phones take);
//   • scaled to the planned short side, rotation applied by Media3;
//   • frames dropped down to a lower frame rate when asked;
//   • HDR kept (HEVC Main10) or tone-mapped to SDR (H.264, or no 10-bit
//     encoder), as the image policy does (2026-09-28);
//   • audio copied as it is, or re-encoded to AAC at a chosen bit rate.
// Transformer runs on the main looper; Dart polls progress by job id.
// ─────────────────────────────────────────────────────────────────────────────

@OptIn(UnstableApi::class)
object VideoCompressor {
    private const val TAG = "HaynVideoCompress"
    private data class Job(
        val transformer: Transformer,
        val done: (Map<String, Any?>?, String?) -> Unit,
    )
    private val jobs = HashMap<String, Job>()

    /** Hardware video encoders on this device. */
    fun encoders(): Map<String, Boolean> {
        val hw = MediaCodecList(MediaCodecList.ALL_CODECS).codecInfos.filter {
            it.isEncoder && (Build.VERSION.SDK_INT < 29 || it.isHardwareAccelerated)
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
    private val localCropMuxer = object : Muxer.Factory by InAppMp4Muxer.Factory() {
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
                override fun addTrack(format: Format): Int {
                    val track = muxer.addTrack(format)
                    if (MimeTypes.isVideo(format.sampleMimeType)) {
                        muxer.addMetadataEntry(Mp4OrientationData(format.rotationDegrees))
                    }
                    return track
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
        done: (Map<String, Any?>?, String?) -> Unit,
    ) {
        val settings = VideoEncoderSettings.Builder()
            .setBitrate(bitrate)
            .setBitrateMode(MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR)
            .build()
        val factory = DefaultEncoderFactory.Builder(context.applicationContext)
            .setVideoEncoderSelector(hardwareOnly)
            .setRequestedVideoEncoderSettings(settings)
            .setEnableFallback(true)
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
                    width, height, Presentation.LAYOUT_SCALE_TO_FIT,
                ))
            } else if (shortSide > 0) {
                add(Presentation.createForShortSide(shortSide))
            }
            if (fps > 0) add(FrameDropEffect.createDefaultFrameDropEffect(fps.toFloat()))
        }
        val mediaItem = MediaItem.Builder().setUri(Uri.fromFile(File(input)))
        if (startUs != null && endUs != null) {
            mediaItem.setClippingConfiguration(
                MediaItem.ClippingConfiguration.Builder()
                    .setStartPositionUs(startUs).setEndPositionUs(endUs).build(),
            )
        }
        val item = EditedMediaItem.Builder(mediaItem.build())
            .setEffects(Effects(listOf(), videoEffects))
            .build()
        val composition = Composition.Builder(EditedMediaItemSequence.Builder(item).build())
            .setHdrMode(
                if (keepHdr) Composition.HDR_MODE_KEEP_HDR
                else Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL,
            )
            .build()
        val transformer = Transformer.Builder(context.applicationContext)
            .setVideoMimeType(if (hevc) MimeTypes.VIDEO_H265 else MimeTypes.VIDEO_H264)
            .apply {
                if (audioBitrate > 0) setAudioMimeType(MimeTypes.AUDIO_AAC)
                if (crop != null) setMuxerFactory(localCropMuxer)
            }
            .setEncoderFactory(encoders)
            .addListener(object : Transformer.Listener {
                override fun onCompleted(c: Composition, r: ExportResult) {
                    if (jobs.remove(id) == null) return
                    done(
                        mapOf(
                            "videoEncoder" to r.videoEncoderName,
                            "audioEncoder" to r.audioEncoderName,
                            "bytes" to r.fileSizeBytes,
                            "durationMs" to r.durationMs,
                            "width" to r.width,
                            "height" to r.height,
                            "averageVideoBitrate" to r.averageVideoBitrate,
                            "averageAudioBitrate" to r.averageAudioBitrate,
                        ),
                        null,
                    )
                }

                override fun onError(c: Composition, r: ExportResult, e: ExportException) {
                    if (jobs.remove(id) == null) return
                    // No paths in the log (rules): the code and its name only.
                    val cause = e.cause?.javaClass?.simpleName
                    Log.w(TAG, "export failed: ${e.errorCodeName}${cause?.let { ":$it" }.orEmpty()}")
                    done(null, "export:${e.errorCodeName}")
                }
            })
            .build()
        jobs[id] = Job(transformer, done)
        try {
            transformer.start(composition, output)
        } catch (error: Exception) {
            jobs.remove(id)
            throw error
        }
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
        job.transformer.cancel()
        job.done(null, "cancelled")
    }
}
