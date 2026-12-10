package app.naqaa.hayn

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.Canvas
import android.graphics.ColorSpace
import android.graphics.ImageDecoder
import android.graphics.Rect
import android.os.Build
import android.util.Log
import androidx.annotation.RequiresApi
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer

// ─────────────────────────────────────────────────────────────────────────────
// PlatformDecoder — Android's counterpart of the iOS `bakeUpright` (IMG-13).
//
// Flutter hands AVIF/HEIC to Android's ImageDecoder and reads a 10-bit result
// (RGBA_1010102 / RGBA_F16) as if it were 8-bit, so 10-bit images come back
// with scrambled colours. Here the platform decodes them itself into an 8-bit
// ARGB_8888 bitmap, orientation applied, written as a PNG file Flutter reads
// correctly. Three colour modes:
//   keep — sRGB and Display P3 stay as they are (named by cICP), since the
//          source's own profile is carried onto the result afterwards and
//          must describe these pixels (IMG-18). Other spaces go to sRGB.
//   srgb — converted to sRGB, for what Flutter shows. Android's HEIF decoder
//          returns a HEIC's stored values labelled sRGB whatever its profile
//          (IMG-21), even when it reports the profile; the profile's space
//          from DarkLib ([space]) then names them, and they are converted as
//          any other image is. Android 10+; before, the decoder converts.
//   raw  — the values as the decoder reads them, written without a colour
//          tag: the crop works on them and carries the source's profile on.
//
// HDR policy (IMG-14): HLG HEIC gets an explicit sRGB decode in the stored
// orientation. Direct PQ and other HDR formats remain unsupported. A gain map
// is not applied, so its SDR base is what comes out. Metadata is not carried here; the Dart
// side carries it through DarkLib. [maxEdge] > 0 (previews) samples the
// decode down by a power of two while the long edge stays at least maxEdge.
// Every failure returns null so callers fall back.
//
// Orientation (IMG-28): ImageDecoder turns every format upright itself, but its
// HEIF decoder applies irot and ignores imir, so a mirrored HEIC came out
// mirrored the wrong way (measured on Android 15, docs/26). A HEIF is therefore
// decoded in its stored orientation (BitmapRegionDecoder, as the crop and the
// viewer read it) and turned by [orientation], the EXIF-style code DarkLib reads
// from its irot/imir. Without that code a HEIF is refused (null), never handed
// back to the decoder that mirrors it wrongly.
//
// The same decode also writes JPEG (IMG-24), in place of flutter_image_compress,
// which decoded into RGB_565: 5/6/5 bits, banding in every JPEG. Here the
// bitmap is ARGB_8888 and Bitmap.compress encodes it (libjpeg-turbo).
// ─────────────────────────────────────────────────────────────────────────────

object PlatformDecoder {
    /// Decodes [src] upright into a PNG file in [dir]; its path, or null.
    /// The file goes through [PngFile] (PERF-02): banded, fast deflate, never
    /// whole on the Java heap. The caller reads and deletes it. [colours] is
    /// "keep", "srgb" or "raw" (above); [space] the source profile's D50
    /// matrix (9, column-major) and transfer (7), or null. [jpegQuality] in
    /// 1..100 writes a JPEG instead. Skia tags it with the bitmap's space; with
    /// "raw" colours the caller carries the source's profile, which names the
    /// values and replaces that tag (DarkLib's inject, IMG-24). [orientation]
    /// is the EXIF-style code (1..8) that turns a HEIF's stored pixels upright,
    /// from DarkLib; 0 when unknown (IMG-28, above).
    fun bakeUprightToFile(
        src: ByteArray,
        toSdr: Boolean,
        maxEdge: Int,
        colours: String,
        space: FloatArray?,
        dir: File,
        jpegQuality: Int = 0,
        orientation: Int = 0,
        toneMapHlg: Boolean = false,
    ): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return null
        val heif = isHeif(src)
        if (toneMapHlg && (!toSdr || !heif || Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE)) {
            return null
        }
        var file: File? = null
        return try {
            val decoded = if (heif) {
                decodeStoredHeif(src, maxEdge, colours, orientation, toneMapHlg) ?: return null
            } else {
                decodeUpright(src, toSdr, maxEdge, colours)
            }
            if (toSdr && isHdrTransfer(decoded.colorSpace)) {
                decoded.recycle()
                return null
            }
            var bitmap = eightBit(decoded) ?: return null
            try {
                if (!toneMapHlg && colours == "srgb" && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    bitmap = toSrgb(bitmap, space)
                }
                if (jpegQuality in 1..100) {
                    file = File.createTempFile("hayn-bake-", ".jpg", dir)
                    val written = FileOutputStream(file).buffered(1 shl 16).use {
                        bitmap.compress(Bitmap.CompressFormat.JPEG, jpegQuality, it)
                    }
                    if (!written) throw IllegalStateException("JPEG encode failed")
                } else {
                    file = File.createTempFile("hayn-bake-", ".png", dir)
                    PngFile.write(bitmap, file, tagged = toneMapHlg || colours != "raw")
                }
                file.absolutePath
            } finally {
                if (!bitmap.isRecycled) bitmap.recycle()
            }
        } catch (e: Throwable) {
            // Classified for the log (RUN-17); Dart records the null result.
            Log.w("PlatformDecoder", "bakeUpright failed: ${e.javaClass.simpleName}")
            file?.delete()
            null
        }
    }

    private fun eightBit(bitmap: Bitmap): Bitmap? {
        if (bitmap.config == Bitmap.Config.ARGB_8888) return bitmap
        try {
            return bitmap.copy(Bitmap.Config.ARGB_8888, false)
        } finally {
            bitmap.recycle()
        }
    }

    /// Every format but HEIF: ImageDecoder, upright.
    private fun decodeUpright(src: ByteArray, toSdr: Boolean, maxEdge: Int, colours: String): Bitmap {
        val source = ImageDecoder.createSource(ByteBuffer.wrap(src))
        val decoded = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            // Stop at the header: the pixels would be thrown away.
            if (toSdr && isHdrTransfer(info.colorSpace)) throw HdrWithoutToneMap()
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            when (colours) {
                "raw" -> {}
                // Converted after the decode (below), where the result's own
                // label can be checked; before Android 10 by the decoder.
                "srgb" -> if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                    decoder.setTargetColorSpace(ColorSpace.get(ColorSpace.Named.SRGB))
                }
                // sRGB and Display P3 are kept as they are (PngFile names
                // them); anything else goes to sRGB.
                else -> if (PngFile.cicpOf(info.colorSpace) == null) {
                    decoder.setTargetColorSpace(ColorSpace.get(ColorSpace.Named.SRGB))
                }
            }
            if (maxEdge > 0) {
                val longEdge = maxOf(info.size.width, info.size.height)
                var sample = 1
                while (longEdge / (sample * 2) >= maxEdge) sample *= 2
                decoder.setTargetSampleSize(sample)
            }
        }
        return decoded
    }

    /// A HEIF in its stored orientation, sampled for [maxEdge] as decodeUpright
    /// does, then turned by [orientation]. Null when it cannot be read or the
    /// orientation is unknown.
    private fun decodeStoredHeif(
        src: ByteArray,
        maxEdge: Int,
        colours: String,
        orientation: Int,
        toneMapHlg: Boolean,
    ): Bitmap? {
        if (orientation !in 1..8) return null
        val decoder = (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            BitmapRegionDecoder.newInstance(src, 0, src.size)
        } else {
            @Suppress("DEPRECATION")
            BitmapRegionDecoder.newInstance(src, 0, src.size, false)
        }) ?: return null
        try {
            val srgb = ColorSpace.get(ColorSpace.Named.SRGB)
            val opts = BitmapFactory.Options().apply {
                inPreferredConfig = if (toneMapHlg) Bitmap.Config.RGBA_1010102 else Bitmap.Config.ARGB_8888
                if (toneMapHlg || (colours == "srgb" && Build.VERSION.SDK_INT < Build.VERSION_CODES.Q)) {
                    inPreferredColorSpace = srgb
                }
                if (maxEdge > 0) {
                    val longEdge = maxOf(decoder.width, decoder.height)
                    var sample = 1
                    while (longEdge / (sample * 2) >= maxEdge) sample *= 2
                    inSampleSize = sample
                }
            }
            var bitmap = decoder.decodeRegion(Rect(0, 0, decoder.width, decoder.height), opts)
                ?: return null
            if (toneMapHlg) {
                // The decoder maps while still at 10 bits. Quantize only once
                // it has returned the requested sRGB rendition.
                if (bitmap.colorSpace != srgb || bitmap.config != Bitmap.Config.RGBA_1010102) {
                    bitmap.recycle()
                    Log.w("PlatformDecoder", "HLG HEIC decode did not return 10-bit sRGB")
                    return null
                }
                bitmap = eightBit(bitmap) ?: return null
            }
            // As decodeUpright: sRGB and Display P3 are kept, anything else
            // goes to sRGB.
            if (colours == "keep" && PngFile.cicpOf(bitmap.colorSpace) == null &&
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
            ) {
                bitmap = toSrgb(bitmap, null)
            }
            return RegionCrop.applyOrientation(bitmap, orientation)
        } finally {
            decoder.recycle()
        }
    }

    /// ISOBMFF brands of HEIF still images (HEVC); AVIF stays with ImageDecoder.
    private fun isHeif(src: ByteArray): Boolean {
        if (src.size < 12 || String(src, 4, 4, Charsets.US_ASCII) != "ftyp") return false
        val brand = String(src, 8, 4, Charsets.US_ASCII)
        return brand in setOf("heic", "heix", "hevc", "hevx", "heim", "heis", "mif1", "msf1") &&
            !isAvifBrand(src)
    }

    /// mif1/msf1 are shared with AVIF: an `avif`/`avis` compatible brand wins.
    private fun isAvifBrand(src: ByteArray): Boolean {
        val size = ((src[0].toInt() and 0xff) shl 24) or ((src[1].toInt() and 0xff) shl 16) or
            ((src[2].toInt() and 0xff) shl 8) or (src[3].toInt() and 0xff)
        var i = 16
        while (i + 4 <= minOf(size, src.size)) {
            val b = String(src, i, 4, Charsets.US_ASCII)
            if (b == "avif" || b == "avis") return true
            i += 4
        }
        return String(src, 8, 4, Charsets.US_ASCII).let { it == "avif" || it == "avis" }
    }

    /// [bitmap] in sRGB. A HEIC comes from Android's decoder with its stored
    /// values labelled sRGB, although the decoder reads the profile (it even
    /// reports it, IMG-21); then [space], the profile's own from DarkLib,
    /// names them first. Any other space is converted by drawing.
    @RequiresApi(Build.VERSION_CODES.Q)
    internal fun toSrgb(bitmap: Bitmap, space: FloatArray?): Bitmap {
        val srgb = ColorSpace.get(ColorSpace.Named.SRGB)
        if (bitmap.colorSpace == srgb) {
            val named = profileOf(space) ?: return bitmap
            bitmap.setColorSpace(named)
        }
        val out = Bitmap.createBitmap(
            bitmap.width,
            bitmap.height,
            Bitmap.Config.ARGB_8888,
            bitmap.hasAlpha(),
            srgb,
        )
        Canvas(out).drawBitmap(bitmap, 0f, 0f, null)
        bitmap.recycle()
        return out
    }

    /// [space] (D50 matrix, 9 column-major, then the 7 transfer parameters)
    /// as a colour space; null when absent, sRGB itself, or not accepted.
    private fun profileOf(space: FloatArray?): ColorSpace? {
        if (space == null || space.size != 16) return null
        return try {
            val toXyz = space.copyOfRange(0, 9)
            val t = space.copyOfRange(9, 16).map { it.toDouble() }
            val transfer = ColorSpace.Rgb.TransferParameters(t[0], t[1], t[2], t[3], t[4], t[5], t[6])
            val known = ColorSpace.match(toXyz, transfer)
            when {
                known == ColorSpace.get(ColorSpace.Named.SRGB) -> null
                known != null -> known
                else -> ColorSpace.Rgb("Source profile", toXyz, transfer)
            }
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    private class HdrWithoutToneMap : Exception()

    /// PQ and HLG have no parametric transfer; sRGB, Display P3, BT.709 and
    /// SDR BT.2020 do. API 34 also names the two HDR spaces directly.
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

    /**
     * Whether [src] decodes to its end (Hayn EDIT-02, before an in-place
     * write): bounds, then a small region at the top-left and the bottom-right
     * corner, which lies in the last entropy-coded data of a JPEG and the last
     * tile of a HEIF grid, so a truncated or corrupt file fails. Formats the
     * region decoder cannot open (AVIF before it does) are decoded whole at a
     * small target size, up to 50 MP; beyond that they are not verified (false).
     */
    fun decodesFully(src: ByteArray): Boolean {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(src, 0, src.size, bounds)
        val region = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                BitmapRegionDecoder.newInstance(src, 0, src.size)
            } else {
                @Suppress("DEPRECATION")
                BitmapRegionDecoder.newInstance(src, 0, src.size, false)
            }
        } catch (_: Throwable) {
            null
        }
        if (region != null) {
            try {
                val w = region.width
                val h = region.height
                if (w <= 0 || h <= 0) return false
                val edge = 16
                for (r in listOf(
                    Rect(0, 0, minOf(edge, w), minOf(edge, h)),
                    Rect(maxOf(0, w - edge), maxOf(0, h - edge), w, h),
                )) {
                    val piece = region.decodeRegion(r, BitmapFactory.Options()) ?: return false
                    piece.recycle()
                }
                return true
            } catch (e: Throwable) {
                Log.w("PlatformDecoder", "decodesFully: ${e.javaClass.simpleName}")
                return false
            } finally {
                region.recycle()
            }
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return false
        return try {
            val source = ImageDecoder.createSource(java.nio.ByteBuffer.wrap(src))
            val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                val px = info.size.width.toLong() * info.size.height
                // Abort before the pixels: a whole decode this large is not
                // worth the memory just to verify.
                if (px > 50_000_000L) throw IllegalStateException("too large to verify")
                decoder.setTargetSize(minOf(64, info.size.width), minOf(64, info.size.height))
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            }
            bitmap.recycle()
            true
        } catch (e: Throwable) {
            Log.w("PlatformDecoder", "decodesFully whole: ${e.javaClass.simpleName}")
            false
        }
    }
}
