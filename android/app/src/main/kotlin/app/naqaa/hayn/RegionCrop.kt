package app.naqaa.hayn

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.ColorSpace
import android.graphics.Matrix
import android.graphics.Rect
import android.os.Build
import android.util.Log
import java.io.File
import java.io.FileOutputStream
import kotlin.math.roundToInt

// ─────────────────────────────────────────────────────────────────────────────
// RegionCrop — bounded-memory crop + rotate + flip on Android (RUN-01 / RV-02).
//
// Maps the post-transform crop rectangle back into stored-pixel coordinates:
//   • SDR HEIC output: streams only the bands intersecting the crop rect
//     straight into HeicTiles (512×512 HEVC grid + irot/mirror), keeping memory
//     ~33 MB even for a full-frame 200 MP 90° rotation. A transparent source
//     also gets the alpha grid, which the Dart caller joins (IMG-19).
//   • JPEG / PNG (and intermediate PNG for WebP/AVIF): decodes ONLY the cropped
//     stored region via BitmapRegionDecoder (never the uncropped whole image),
//     applies the composed orientation transform, and writes JPEG or untagged
//     lossless PNG (the Dart caller carries ICC + metadata via DarkLib).
// ─────────────────────────────────────────────────────────────────────────────

object RegionCrop {
    private const val TAG = "RegionCrop"

    private data class Mat2(val a: Int, val b: Int, val c: Int, val d: Int)

    private fun matrix(o: Int): Mat2 = when (o) {
        2 -> Mat2(-1, 0, 0, 1)
        3 -> Mat2(-1, 0, 0, -1)
        4 -> Mat2(1, 0, 0, -1)
        5 -> Mat2(0, 1, 1, 0)
        6 -> Mat2(0, -1, 1, 0)
        7 -> Mat2(0, -1, -1, 0)
        8 -> Mat2(0, 1, -1, 0)
        else -> Mat2(1, 0, 0, 1)
    }

    private fun mul(x: Mat2, y: Mat2) = Mat2(
        x.a * y.a + x.b * y.c,
        x.a * y.b + x.b * y.d,
        x.c * y.a + x.d * y.c,
        x.c * y.b + x.d * y.d,
    )

    internal fun composeOrientation(
        srcOrientation: Int,
        rotationQuarters: Int,
        flipH: Boolean,
        flipV: Boolean,
    ): Int {
        var m = matrix(srcOrientation)
        val rot = when (((rotationQuarters % 4) + 4) % 4) {
            1 -> Mat2(0, -1, 1, 0)
            2 -> Mat2(-1, 0, 0, -1)
            3 -> Mat2(0, 1, -1, 0)
            else -> Mat2(1, 0, 0, 1)
        }
        m = mul(rot, m)
        if (flipH) m = mul(Mat2(-1, 0, 0, 1), m)
        if (flipV) m = mul(Mat2(1, 0, 0, -1), m)
        for (o in 1..8) {
            if (matrix(o) == m) return o
        }
        return 1
    }

    /// The cropped file, and for a transparent HEIC the alpha grid to join.
    class Cropped(val path: String, val alphaPath: String?)

    @Suppress("DEPRECATION")
    fun cropToFile(
        src: ByteArray,
        srcOrientation: Int,
        rotationQuarters: Int,
        flipH: Boolean,
        flipV: Boolean,
        fl: Double,
        ft: Double,
        fw: Double,
        fh: Double,
        format: String,
        quality: Int,
        depth: Int,
        toSdr: Boolean,
        hasAlpha: Boolean,
        dir: File,
    ): Cropped? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return decline("below Android 9")
        if (toSdr) return decline("PQ/HLG") // Direct HDR has no verified Android tone mapper.

        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(src, 0, src.size, bounds)
        val storedW = bounds.outWidth
        val storedH = bounds.outHeight
        if (storedW <= 0 || storedH <= 0) return decline("no bounds")

        val mime = bounds.outMimeType ?: ""
        // Android's decoder drops the alpha of a HEIF (IMG-15) and an AVIF
        // (AUD-58); Dart's bridge restores both.
        if (hasAlpha && mime in setOf("image/heif", "image/heic", "image/avif")) return decline("HEIF alpha")

        val combinedOri = composeOrientation(srcOrientation, rotationQuarters, flipH, flipV)
        val swapped = combinedOri in 5..8
        val dispW = if (swapped) storedH else storedW
        val dispH = if (swapped) storedW else storedH

        val cl = (fl * dispW).roundToInt().coerceIn(0, dispW - 1)
        val ct = (ft * dispH).roundToInt().coerceIn(0, dispH - 1)
        val cw = (fw * dispW).roundToInt().coerceIn(1, dispW - cl)
        val ch = (fh * dispH).roundToInt().coerceIn(1, dispH - ct)
        val sr = RegionDecoders.storedRect(combinedOri, storedW, storedH, cl, ct, cl + cw, ct + ch)
        val cropRect = Rect(sr[0], sr[1], sr[2], sr[3])
        if (cropRect.width() < 1 || cropRect.height() < 1) return decline("empty crop")

        val fmt = format.lowercase()
        // HEIC output: banded tiled HEVC straight from stored cropRect; with
        // alpha, the alpha grid too, at 8 bits (HeicTiles has no 10-bit alpha).
        if (fmt == "heic") {
            return HeicTiles.encodeToFile(
                src = src,
                quality = quality.coerceIn(1, 100),
                orientation = combinedOri,
                depth = if (!hasAlpha && depth >= 10 && HeicTiles.tenBitAvailable()) 10 else 8,
                dir = dir,
                cropRect = cropRect,
                alpha = hasAlpha,
            )?.let { Cropped(it.path, it.alphaPath) }
        }

        // JPEG / PNG output via BitmapRegionDecoder so only the cropped pixels
        // are decoded into RAM.
        if (fmt != "jpeg" && fmt != "jpg" && fmt != "png") return decline("format $fmt")
        if (mime != "image/jpeg" && mime != "image/heif" && mime != "image/heic" &&
            mime != "image/png" && mime != "image/webp"
        ) {
            return decline("source $mime")
        }

        var decoder: BitmapRegionDecoder? = null
        var file: File? = null
        return try {
            decoder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                BitmapRegionDecoder.newInstance(src, 0, src.size)
            } else {
                BitmapRegionDecoder.newInstance(src, 0, src.size, false)
            } ?: return null
            val opts = BitmapFactory.Options().apply {
                inPreferredConfig = Bitmap.Config.ARGB_8888
            }
            val decoded = decoder.decodeRegion(cropRect, opts) ?: return null
            var bitmap = if (decoded.config == Bitmap.Config.ARGB_8888) {
                decoded
            } else {
                val copy = decoded.copy(Bitmap.Config.ARGB_8888, false)
                decoded.recycle()
                copy ?: return null
            }
            try {
                if (isHdrTransfer(bitmap.colorSpace)) return null
                // A gain-map JPEG decodes to its SDR base, the SDR result; the
                // region decoder may attach the map, which Bitmap.compress
                // would write after a geometry change no one has verified
                // (media rule). Dropped so the output is the base (RUN-06).
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE && bitmap.hasGainmap()) {
                    bitmap.gainmap = null
                }
                bitmap = applyOrientation(bitmap, combinedOri)
                if (fmt == "jpeg" || fmt == "jpg") {
                    file = File.createTempFile("hayn-crop-", ".jpg", dir)
                    val written = FileOutputStream(file).buffered(1 shl 16).use {
                        bitmap.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(1, 100), it)
                    }
                    if (!written) throw IllegalStateException("JPEG crop write failed")
                } else {
                    file = File.createTempFile("hayn-crop-", ".png", dir)
                    // Untagged raw PNG: Dart carries the source's ICC + metadata.
                    PngFile.write(bitmap, file, tagged = false)
                }
                Cropped(file.absolutePath, null)
            } finally {
                if (!bitmap.isRecycled) bitmap.recycle()
            }
        } catch (e: Throwable) {
            file?.delete()
            Log.w(TAG, "crop failed: ${e.javaClass.simpleName}: ${e.message}")
            null
        } finally {
            decoder?.recycle()
        }
    }

    /// [bitmap] turned upright by the EXIF code [orientation]; shared with
    /// PlatformDecoder (IMG-28).
    /** A classified decline (Hayn RUN-17): Dart falls back and records it. */
    private fun decline(reason: String): Cropped? {
        Log.i("RegionCrop", "declined: $reason")
        return null
    }

    internal fun applyOrientation(bitmap: Bitmap, orientation: Int): Bitmap {
        val m = Matrix()
        when (orientation) {
            2 -> m.setScale(-1f, 1f)
            3 -> m.setRotate(180f)
            4 -> m.setScale(1f, -1f)
            5 -> { m.setRotate(90f); m.postScale(-1f, 1f) }
            6 -> m.setRotate(90f)
            7 -> { m.setRotate(90f); m.postScale(1f, -1f) }
            8 -> m.setRotate(270f)
            else -> return bitmap
        }
        val out = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, m, false)
        if (out !== bitmap) bitmap.recycle()
        return out
    }

    private fun isHdrTransfer(space: ColorSpace?): Boolean {
        if (space == null) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            if (space == ColorSpace.get(ColorSpace.Named.BT2020_PQ) ||
                space == ColorSpace.get(ColorSpace.Named.BT2020_HLG)
            ) {
                return true
            }
        }
        return space is ColorSpace.Rgb && space.transferParameters == null
    }
}
