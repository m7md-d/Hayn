package app.naqaa.hayn

import java.nio.ByteBuffer

/**
 * The rows of a PNG file, read by DarkLib (native/darklib/src/android.rs,
 * Hayn IMG-75): Android's own decoder only gives a PNG whole. One thread at a
 * time.
 */
internal class PngRows private constructor(private val rows: Long) : AutoCloseable {
    private val size = sizeOf(rows)
    val width get() = (size ushr 32).toInt()
    val height get() = size.toInt()

    /** Fills [rgba], a direct buffer of whole rows, with the next ones. */
    fun read(rgba: ByteBuffer): Boolean = readRows(rows, rgba)

    /** Once, after the last [read]. */
    override fun close() = closeRows(rows)

    companion object {
        init {
            System.loadLibrary("darklib")
        }

        fun open(path: String): PngRows? = openRows(path).takeIf { it != 0L }?.let(::PngRows)

        @JvmStatic
        private external fun openRows(path: String): Long

        @JvmStatic
        private external fun sizeOf(rows: Long): Long

        @JvmStatic
        private external fun readRows(rows: Long, rgba: ByteBuffer): Boolean

        @JvmStatic
        private external fun closeRows(rows: Long)
    }
}
