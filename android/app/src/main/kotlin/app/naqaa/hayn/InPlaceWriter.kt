package app.naqaa.hayn

import android.app.PendingIntent
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Log

// ─────────────────────────────────────────────────────────────────────────────
// InPlaceWriter — overwrites an existing Android MediaStore image in place
// (docs/25-IN-PLACE-EDITING.md), preserving `_ID`, `RELATIVE_PATH`, and
// `DATE_ADDED` with zero gallery duplicates.
//
// On Android 11+ (API 30+), modifying images owned by other apps requires a
// one-time user confirmation via `MediaStore.createWriteRequest`. Wraps the
// write in `IS_PENDING = 1 → 0` so `SIZE`, `WIDTH`, `HEIGHT`, and `DATE_TAKEN`
// (re-parsed from embedded EXIF) refresh immediately.
// ─────────────────────────────────────────────────────────────────────────────

object InPlaceWriter {
    private const val TAG = "InPlaceWriter"

    sealed class Outcome {
        data object Success : Outcome()
        data class NeedsPermission(val pendingIntent: PendingIntent) : Outcome()
        data class Failed(val reason: String) : Outcome()
    }

    private fun mimeAndExt(format: String): Pair<String, String>? = when (format.lowercase()) {
        "jpeg", "jpg" -> "image/jpeg" to "jpg"
        "heic", "heif" -> "image/heic" to "heic"
        "png" -> "image/png" to "png"
        "webp" -> "image/webp" to "webp"
        "avif" -> "image/avif" to "avif"
        else -> null
    }

    fun write(ctx: Context, assetId: String, bytes: ByteArray, format: String): Outcome {
        val idLong = assetId.toLongOrNull() ?: return Outcome.Failed("non-numeric id")
        val (targetMime, targetExt) = mimeAndExt(format) ?: return Outcome.Failed("unsupported format $format")
        val uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, idLong)
        return try {
            writeDirect(ctx, uri, bytes, targetMime, targetExt)
            Outcome.Success
        } catch (se: SecurityException) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                return try {
                    val pi = MediaStore.createWriteRequest(ctx.contentResolver, listOf(uri))
                    Outcome.NeedsPermission(pi)
                } catch (e: Throwable) {
                    Log.w(TAG, "createWriteRequest failed: ${e.message}")
                    Outcome.Failed(e.message ?: "createWriteRequest failed")
                }
            }
            Log.w(TAG, "write SecurityException below Android 11: ${se.message}")
            Outcome.Failed(se.message ?: "security exception")
        } catch (e: Throwable) {
            Log.w(TAG, "write failed: ${e.javaClass.simpleName}: ${e.message}")
            Outcome.Failed(e.message ?: "write failed")
        }
    }

    private fun writeDirect(
        ctx: Context,
        uri: Uri,
        bytes: ByteArray,
        targetMime: String,
        targetExt: String,
    ) {
        val resolver = ctx.contentResolver
        var currentName: String? = null
        var currentMime: String? = null
        resolver.query(
            uri,
            arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.MIME_TYPE),
            null,
            null,
            null,
        )?.use { c ->
            if (c.moveToFirst()) {
                currentName = c.getString(0)
                currentMime = c.getString(1)
            }
        }

        val pendingValues = ContentValues().apply {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            if (currentMime == null || !currentMime.equals(targetMime, ignoreCase = true)) {
                put(MediaStore.MediaColumns.MIME_TYPE, targetMime)
                val baseName = currentName?.substringBeforeLast('.') ?: "image"
                put(MediaStore.MediaColumns.DISPLAY_NAME, "$baseName.$targetExt")
            }
        }
        resolver.update(uri, pendingValues, null, null)

        var wrote = false
        try {
            val stream = resolver.openOutputStream(uri, "wt")
                ?: throw IllegalStateException("openOutputStream returned null")
            stream.use {
                it.write(bytes)
                it.flush()
            }
            wrote = true
        } finally {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                runCatching {
                    val clear = ContentValues().apply {
                        put(MediaStore.MediaColumns.IS_PENDING, 0)
                    }
                    resolver.update(uri, clear, null, null)
                }
            }
        }
        if (!wrote) throw IllegalStateException("write incomplete")
    }
}
