package app.naqaa.hayn

import android.content.ContentResolver
import android.content.ContentUris
import android.content.ContentValues
import android.os.Build
import android.provider.MediaStore
import androidx.annotation.RequiresApi
import java.io.IOException
import java.io.InputStream
import java.net.URLConnection

/**
 * Saves a new photo or video to the gallery whole or not at all (AUD-23).
 * photo_manager writes straight into a visible row, so a full disk or a
 * killed app left a broken file in the gallery. Here the row stays pending,
 * which no other app sees, until every byte is written; a failed write is
 * deleted, and the system deletes one whose app was killed.
 */
@RequiresApi(Build.VERSION_CODES.Q)
object GalleryWriter {
    /** The new asset's MediaStore id. Throws, leaving nothing behind. */
    fun save(
        resolver: ContentResolver,
        video: Boolean,
        title: String,
        takenMs: Long?,
        open: () -> InputStream,
    ): Long {
        val mime = URLConnection.guessContentTypeFromName(title)
            ?: open().buffered().use { URLConnection.guessContentTypeFromStream(it) }
            ?: if (video) "video/*" else "image/*"
        val collection =
            if (video) MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val row = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, title)
            put(MediaStore.MediaColumns.TITLE, title)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            put(MediaStore.MediaColumns.DATE_TAKEN, takenMs ?: System.currentTimeMillis())
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, row) ?: throw IOException("Cannot insert the asset")
        try {
            val out = resolver.openOutputStream(uri) ?: throw IOException("Cannot write the asset")
            out.use { to -> open().use { it.copyTo(to) } }
            // Publishing also reads the file's size, date and place into the row.
            val done = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
            if (resolver.update(uri, done, null, null) != 1) throw IOException("Cannot publish the asset")
        } catch (e: Throwable) {
            runCatching { resolver.delete(uri, null, null) }
            throw e
        }
        return ContentUris.parseId(uri)
    }
}
