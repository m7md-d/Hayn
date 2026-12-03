package app.naqaa.hayn

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.net.Uri
import android.os.Build
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.FrameDropEffect
import androidx.media3.effect.Presentation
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
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import com.google.common.collect.ImmutableList
import java.io.File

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
    private val jobs = HashMap<String, Transformer>()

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

    fun start(
        context: Context,
        id: String,
        input: String,
        output: String,
        hevc: Boolean,
        bitrate: Int,
        shortSide: Int,
        fps: Int,
        keepHdr: Boolean,
        audioBitrate: Int,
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
            if (shortSide > 0) add(Presentation.createForShortSide(shortSide))
            if (fps > 0) add(FrameDropEffect.createDefaultFrameDropEffect(fps.toFloat()))
        }
        val item = EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(File(input))))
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
            .apply { if (audioBitrate > 0) setAudioMimeType(MimeTypes.AUDIO_AAC) }
            .setEncoderFactory(encoders)
            .addListener(object : Transformer.Listener {
                override fun onCompleted(c: Composition, r: ExportResult) {
                    jobs.remove(id)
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
                    jobs.remove(id)
                    // No paths in the log (rules): the code and its name only.
                    Log.w(TAG, "export failed: ${e.errorCodeName}")
                    done(null, "export:${e.errorCodeName}")
                }
            })
            .build()
        jobs[id] = transformer
        transformer.start(composition, output)
    }

    /**
     * A JPEG of the crop rectangle (shown pixels, rotation applied) at
     * `timeUs`, read from the uncropped source, the long side about `edge`.
     * Embedded as the cover of a cropped video larger than 4K (VID-02):
     * Samsung Gallery then takes it as the thumbnail instead of decoding a
     * frame, which crashes Samsung's resizer (libimageconverter) for any
     * cropped stream that size. Null when the frame cannot be read.
     */
    fun coverFrame(path: String, timeUs: Long, x: Int, y: Int, w: Int, h: Int, shownW: Int, shownH: Int, edge: Int): ByteArray? {
        if (w <= 0 || h <= 0 || shownW <= 0 || shownH <= 0) return null
        val mmr = MediaMetadataRetriever()
        return try {
            mmr.setDataSource(path)
            val k = edge.toDouble() / maxOf(w, h)
            val fw = maxOf(1, Math.round(shownW * k).toInt())
            val fh = maxOf(1, Math.round(shownH * k).toInt())
            val frame = (if (Build.VERSION.SDK_INT >= 27) {
                mmr.getScaledFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, fw, fh)
            } else {
                mmr.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
            }) ?: return null
            // The retriever may round the size; map the rectangle onto what came back.
            val sx = frame.width.toDouble() / shownW
            val sy = frame.height.toDouble() / shownH
            val cx = Math.round(x * sx).toInt().coerceIn(0, frame.width - 1)
            val cy = Math.round(y * sy).toInt().coerceIn(0, frame.height - 1)
            val cw = Math.round(w * sx).toInt().coerceIn(1, frame.width - cx)
            val ch = Math.round(h * sy).toInt().coerceIn(1, frame.height - cy)
            val crop = Bitmap.createBitmap(frame, cx, cy, cw, ch)
            val out = java.io.ByteArrayOutputStream()
            crop.compress(Bitmap.CompressFormat.JPEG, 85, out)
            if (crop !== frame) crop.recycle()
            frame.recycle()
            out.toByteArray()
        } catch (e: Throwable) {
            Log.w(TAG, "cover frame failed: ${e.javaClass.simpleName}")
            null
        } finally {
            runCatching { mmr.release() }
        }
    }

    /** 0..1, or -1 when the job is unknown or progress is not available. */
    fun progress(id: String): Double {
        val t = jobs[id] ?: return -1.0
        val holder = ProgressHolder()
        return if (t.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) {
            holder.progress / 100.0
        } else {
            -1.0
        }
    }

    fun cancel(id: String) {
        jobs.remove(id)?.cancel()
    }
}
