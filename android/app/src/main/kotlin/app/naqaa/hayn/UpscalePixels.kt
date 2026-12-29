package app.naqaa.hayn

import java.nio.ByteBuffer

/**
 * The upscale's pixel loops, in DarkLib (native/darklib/src/android.rs).
 * Each answers false when the sizes do not fit. `tile` is
 * [side, tileX, tileY, x, y, columns, rows]; frames are RGBA in direct buffers,
 * the bottom row first.
 */
internal object UpscalePixels {
    init {
        System.loadLibrary("darklib")
    }

    @JvmStatic
    external fun readTile(rgba: ByteBuffer, width: Int, height: Int, tile: IntArray, values: FloatArray): Boolean

    @JvmStatic
    external fun writeTile(values: FloatArray, width: Int, height: Int, tile: IntArray, rgba: ByteBuffer): Boolean

    /** The photos' model: planes, mirrored past the frame. */
    @JvmStatic
    external fun readPlanes(rgba: ByteBuffer, width: Int, height: Int, tile: IntArray, values: FloatArray): Boolean

    @JvmStatic
    external fun writePlanes(values: FloatArray, width: Int, height: Int, tile: IntArray, rgba: ByteBuffer): Boolean

    @JvmStatic
    external fun toPlanes(rgb: ByteArray, planes: FloatArray): Boolean

    @JvmStatic
    external fun fromPlanes(planes: FloatArray, rgb: ByteArray): Boolean
}
