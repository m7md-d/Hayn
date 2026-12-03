package app.naqaa.hayn

import android.graphics.Bitmap
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.os.Build

// ─────────────────────────────────────────────────────────────────────────────
// VideoProbe — test only (docs/27-VIDEO-RESEARCH.md). Reads the frame-numbered
// research videos the way Android's readers see them:
//   • MediaMetadataRetriever (what gallery thumbnails and many apps use):
//     duration, size, and the frame number and halves' boundary at times;
//   • MediaExtractor + MediaCodec (raw decode): the first decoded frame, its
//     time, and the crop rectangle the decoder reports;
// and lists the device's video encoders (hardware or software, profiles).
// Frame number: left half (n % 16) * 12 + 22, right half (n / 16) * 12 + 22.
// ─────────────────────────────────────────────────────────────────────────────

object VideoProbe {
    private fun step(v: Int): Int = Math.round((v - 22) / 12f)

    fun probe(path: String, timesUs: List<Long>): Map<String, Any?> {
        val out = mutableMapOf<String, Any?>()
        val mmr = MediaMetadataRetriever()
        try {
            mmr.setDataSource(path)
            out["mmrDurationMs"] = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
            out["mmrWidth"] = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
            out["mmrHeight"] = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
            out["mmrFrames"] = timesUs.map { t ->
                val bmp = mmr.getFrameAtTime(t, MediaMetadataRetriever.OPTION_CLOSEST)
                if (bmp == null) "null" else describe(bmp).also { bmp.recycle() }
            }
        } catch (e: Throwable) {
            out["mmrError"] = "${e.javaClass.simpleName}: ${e.message}"
        } finally {
            mmr.release()
        }
        out.putAll(decodeFirst(path))
        return out
    }

    private fun describe(bmp: Bitmap): String {
        val y = bmp.height / 2
        fun luma(x: Int): Int {
            val c = bmp.getPixel(x, y)
            // Grey: any channel, mapped back from full to video range.
            val full = (c shr 16) and 0xff
            return Math.round(full * 219f / 255f + 16f)
        }
        val n = step(luma(bmp.width / 4)) + 16 * step(luma(3 * bmp.width / 4))
        var split = -1
        for (x in 1 until bmp.width) {
            if (Math.abs(((bmp.getPixel(x, y) shr 16) and 0xff) - ((bmp.getPixel(x - 1, y) shr 16) and 0xff)) > 20) {
                split = x; break
            }
        }
        return "n=$n ${bmp.width}x${bmp.height} split=$split"
    }

    /** First frame the raw decoder outputs (MediaExtractor applies no edit list). */
    private fun decodeFirst(path: String): Map<String, Any?> {
        val out = mutableMapOf<String, Any?>()
        val ex = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            ex.setDataSource(path)
            val track = (0 until ex.trackCount).first {
                ex.getTrackFormat(it).getString(MediaFormat.KEY_MIME)!!.startsWith("video/")
            }
            ex.selectTrack(track)
            val fmt = ex.getTrackFormat(track)
            out["extractorFormat"] = fmt.toString()
            codec = MediaCodec.createDecoderByType(fmt.getString(MediaFormat.KEY_MIME)!!)
            fmt.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
            codec.configure(fmt, null, null, 0)
            codec.start()
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            val deadline = System.currentTimeMillis() + 10_000
            while (System.currentTimeMillis() < deadline) {
                if (!inputDone) {
                    val i = codec.dequeueInputBuffer(10_000)
                    if (i >= 0) {
                        val n = ex.readSampleData(codec.getInputBuffer(i)!!, 0)
                        if (n < 0) {
                            codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            codec.queueInputBuffer(i, 0, n, ex.sampleTime, 0)
                            ex.advance()
                        }
                    }
                }
                val o = codec.dequeueOutputBuffer(info, 10_000)
                if (o >= 0) {
                    val of = codec.outputFormat
                    out["codecName"] = codec.name
                    out["firstPtsUs"] = info.presentationTimeUs
                    out["outputFormat"] = of.toString()
                    val image = codec.getOutputImage(o)
                    if (image != null) {
                        val crop = image.cropRect
                        out["imageCrop"] = "${crop.left},${crop.top},${crop.right},${crop.bottom} of ${image.width}x${image.height}"
                        val plane = image.planes[0]
                        val buf = plane.buffer
                        val row = (crop.top + crop.bottom) / 2
                        fun lumaAt(x: Int): Int = buf.get(row * plane.rowStride + x * plane.pixelStride).toInt() and 0xff
                        val cw = crop.width()
                        out["firstFrame"] = step(lumaAt(crop.left + cw / 4)) + 16 * step(lumaAt(crop.left + 3 * cw / 4))
                        var split = -1
                        for (x in crop.left + 1 until crop.right) {
                            if (Math.abs(lumaAt(x) - lumaAt(x - 1)) > 20) { split = x - crop.left; break }
                        }
                        out["firstFrameSplit"] = split
                        image.close()
                    }
                    codec.releaseOutputBuffer(o, false)
                    break
                }
            }
        } catch (e: Throwable) {
            out["codecError"] = "${e.javaClass.simpleName}: ${e.message}"
        } finally {
            runCatching { codec?.stop() }
            runCatching { codec?.release() }
            ex.release()
        }
        return out
    }

    /** What a hardware encoder lets the caller control: bit-rate modes,
     *  quality range, bit rates, sizes and the frame rates it reaches. */
    private fun controls(caps: MediaCodecInfo.CodecCapabilities): String {
        val enc = caps.encoderCapabilities
        val v = caps.videoCapabilities
        val modes = listOf(
            "cq" to MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CQ,
            "vbr" to MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR,
            "cbr" to MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR,
        ).filter { enc.isBitrateModeSupported(it.second) }.map { it.first }
        val rates = listOf(1920 to 1080, 3840 to 2160).joinToString(" ") { (w, h) ->
            if (v.isSizeSupported(w, h)) {
                val fps = runCatching { v.getAchievableFrameRatesFor(w, h) }.getOrNull()
                "${w}x$h=${fps?.lower?.toInt()}-${fps?.upper?.toInt()}fps"
            } else {
                "${w}x$h=no"
            }
        }
        val points = if (Build.VERSION.SDK_INT >= 29) {
            v.supportedPerformancePoints?.joinToString(",") { it.toString() } ?: "-"
        } else "-"
        return "modes=$modes quality=${enc.qualityRange} bitrate=${v.bitrateRange} " +
            "sizes=${v.supportedWidths}x${v.supportedHeights} $rates points=[$points]"
    }

    /** The device's video encoders: name, hardware, and supported types. */
    fun encoders(): List<String> =
        MediaCodecList(MediaCodecList.ALL_CODECS).codecInfos.filter { it.isEncoder }
            .flatMap { info ->
                info.supportedTypes.filter { it.startsWith("video/") }.map { type ->
                    val hw = if (Build.VERSION.SDK_INT >= 29) {
                        "hw=${info.isHardwareAccelerated} sw=${info.isSoftwareOnly} vendor=${info.isVendor}"
                    } else {
                        "hw=?"
                    }
                    val caps = info.getCapabilitiesForType(type)
                    val profiles = caps.profileLevels.map { it.profile }.distinct().sorted()
                    "${info.name} $type $hw profiles=$profiles" +
                        if (Build.VERSION.SDK_INT >= 29 && info.isHardwareAccelerated) " " + controls(caps) else ""
                }
            }
}
