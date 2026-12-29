package app.naqaa.hayn

import android.app.PendingIntent
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Log
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileInputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

// ─────────────────────────────────────────────────────────────────────────────
// InPlaceWriter — overwrites an existing Android MediaStore image in place
// (docs/25-IN-PLACE-EDITING.md), preserving `_ID`, `RELATIVE_PATH`, and
// `DATE_ADDED` with zero gallery duplicates.
//
// `openOutputStream(uri, "wt")` truncates the original the moment it opens, so
// every outcome says whether the original was touched (Hayn EDIT-01):
//   Success    — new bytes written and read back at full length.
//   Refused    — nothing was touched (bad id, missing row, unsupported change).
//   NeedsPermission — not touched; Android 11+ asks the user (createWriteRequest).
//   Restored   — touched, then the backup was written back (same name/MIME).
//   Damaged    — touched and the backup could not be written back; the caller
//                must keep the backup (it is the only good copy).
// A format change renames the row (name + MIME) just before the write, as
// docs/25 experiment B measured with one row; renaming after the write left
// the original row stale and the scan of the new path added a second row on
// Android 17 (Galaxy S25 Edge, 2026-11-29). Any failure after the rename
// puts the old name and MIME back with the bytes (EDIT-04). Never below
// Android 11, where a DISPLAY_NAME update does not rename the file. No IS_PENDING toggle on a published photo (EDIT-03): it hid
// the photo and pending rows expire; a synchronous scan refreshes the size,
// dimensions and DATE_TAKEN instead.
// ─────────────────────────────────────────────────────────────────────────────

object InPlaceWriter {
    private const val TAG = "InPlaceWriter"

    sealed class Outcome {
        data object Success : Outcome()
        data class NeedsPermission(val pendingIntent: PendingIntent) : Outcome()
        data class Refused(val reason: String) : Outcome()
        data class Restored(val reason: String) : Outcome()
        data class Damaged(val reason: String) : Outcome()

        /** The channel's answer: `{status, reason}`. */
        fun toMap(): Map<String, String> = when (this) {
            Success -> mapOf("status" to "ok")
            is NeedsPermission -> mapOf("status" to "denied")
            is Refused -> mapOf("status" to "refused", "reason" to reason)
            is Restored -> mapOf("status" to "restored", "reason" to reason)
            is Damaged -> mapOf("status" to "damaged", "reason" to reason)
        }
    }

    /**
     * Test hook (integration tests only, set over the channel): one-shot
     * failure "write" (the new bytes fail half-way, after truncation) or
     * "write+restore" (the write-back of the backup fails too).
     */
    @Volatile
    var injectFailure: String? = null

    private fun mimeAndExt(format: String): Pair<String, String>? = when (format.lowercase()) {
        "jpeg", "jpg" -> "image/jpeg" to "jpg"
        "heic", "heif" -> "image/heic" to "heic"
        "png" -> "image/png" to "png"
        "webp" -> "image/webp" to "webp"
        "avif" -> "image/avif" to "avif"
        // An original Hayn does not write (GIF, BMP, TIFF, RAW), back from the
        // trash under its own extension (Hayn AUD-74).
        else -> MimeTypeMap.getSingleton().getMimeTypeFromExtension(format.lowercase())
            ?.takeIf { it.startsWith("image/") }
            ?.let { it to format.lowercase() }
    }

    fun write(
        ctx: Context,
        assetId: String,
        bytes: ByteArray,
        format: String,
        backupPath: String?,
    ): Outcome {
        val idLong = assetId.toLongOrNull() ?: return Outcome.Refused("non-numeric id")
        val (targetMime, targetExt) = mimeAndExt(format)
            ?: return Outcome.Refused("unsupported format $format")
        if (bytes.isEmpty()) return Outcome.Refused("empty output")
        val uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, idLong)
        val resolver = ctx.contentResolver

        var currentName: String? = null
        var currentMime: String? = null
        var path: String? = null
        val found = try {
            resolver.query(
                uri,
                arrayOf(
                    MediaStore.MediaColumns.DISPLAY_NAME,
                    MediaStore.MediaColumns.MIME_TYPE,
                    @Suppress("DEPRECATION") MediaStore.MediaColumns.DATA,
                ),
                null,
                null,
                null,
            )?.use { c ->
                if (!c.moveToFirst()) return@use false
                currentName = c.getString(0)
                currentMime = c.getString(1)
                path = c.getString(2)
                true
            } ?: false
        } catch (e: Throwable) {
            return Outcome.Refused("query failed: ${e.message}")
        }
        if (!found) return Outcome.Refused("asset not found")
        val formatChange = currentMime?.equals(targetMime, ignoreCase = true) != true
        if (formatChange && Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return Outcome.Refused("format change needs Android 11")
        }

        val oldName = currentName
        val oldMime = currentMime
        var renamed = false
        if (formatChange) {
            val baseName = currentName?.substringBeforeLast('.') ?: "image"
            val rename = ContentValues().apply {
                put(MediaStore.MediaColumns.MIME_TYPE, targetMime)
                put(MediaStore.MediaColumns.DISPLAY_NAME, "$baseName.$targetExt")
            }
            val rows = try {
                resolver.update(uri, rename, null, null)
            } catch (se: SecurityException) {
                return needsPermission(resolver, uri, se)
            } catch (e: Throwable) {
                return Outcome.Refused("rename failed: ${e.message}")
            }
            if (rows != 1) return Outcome.Refused("rename to .$targetExt updated $rows rows")
            renamed = true
            path = pathOf(resolver, uri) ?: path
        }
        // Puts the old name and MIME back after a failure once renamed.
        fun undo(outcome: Outcome): Outcome {
            if (!renamed || oldName == null || outcome is Outcome.Damaged) return outcome
            val back = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, oldName)
                if (oldMime != null) put(MediaStore.MediaColumns.MIME_TYPE, oldMime)
            }
            val rows = runCatching { resolver.update(uri, back, null, null) }.getOrElse { -1 }
            return when {
                rows == 1 -> outcome
                outcome is Outcome.Restored -> Outcome.Damaged("${outcome.reason}; name not restored")
                else -> Outcome.Damaged("name not restored after: $outcome")
            }
        }

        // Opening is the point after which the original may be truncated. A
        // SecurityException here comes from MediaProvider's permission check,
        // before the file is opened.
        val stream = try {
            resolver.openOutputStream(uri, "wt")
        } catch (se: SecurityException) {
            return undo(needsPermission(resolver, uri, se))
        } catch (e: Throwable) {
            return undo(Outcome.Refused("open failed: ${e.message}"))
        } ?: return undo(Outcome.Refused("openOutputStream returned null"))

        val failure = try {
            stream.use {
                val inject = injectFailure
                if (inject != null) {
                    injectFailure = if (inject == "write+restore") "restore" else null
                    it.write(bytes, 0, bytes.size / 2)
                    throw java.io.IOException("injected write failure")
                }
                it.write(bytes)
                it.flush()
            }
            val written = sizeOf(ctx, uri)
            if (written != bytes.size.toLong()) "read back $written of ${bytes.size} bytes" else null
        } catch (e: Throwable) {
            "write failed: ${e.javaClass.simpleName}: ${e.message}"
        }
        if (failure != null) {
            Log.w(TAG, failure)
            val restored = restore(ctx, uri, backupPath, failure)
            if (!renamed) return restored
            // MediaProvider scans the closed file on its own, later. Left
            // racing the rename back, it kept the row on the old path while
            // a second row came for the file (Android 15 emulator,
            // 2026-12-01, EDIT-04): its scan is let finish first, and the
            // renamed-back file is scanned before answering.
            scan(ctx, path, targetMime)
            val answer = undo(restored)
            scan(ctx, pathOf(resolver, uri), oldMime ?: targetMime)
            return answer
        }
        scan(ctx, path, targetMime)
        return Outcome.Success
    }

    /**
     * The width and height MediaStore recorded for image [id], after a
     * synchronous scan of its file (Hayn EDIT-16: whether this device reads a
     * HEIF's prefixed little-endian EXIF without breaking its dimensions).
     * Null when the row is missing or has none.
     */
    fun recordedSize(ctx: Context, id: String): Pair<Int, Int>? {
        val idLong = id.toLongOrNull() ?: return null
        val uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, idLong)
        val resolver = ctx.contentResolver
        val mime = runCatching {
            resolver.query(uri, arrayOf(MediaStore.MediaColumns.MIME_TYPE), null, null, null)
                ?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
        }.getOrNull() ?: return null
        scan(ctx, pathOf(resolver, uri), mime)
        return runCatching {
            resolver.query(
                uri,
                arrayOf(MediaStore.MediaColumns.WIDTH, MediaStore.MediaColumns.HEIGHT),
                null,
                null,
                null,
            )?.use { c ->
                if (!c.moveToFirst() || c.isNull(0) || c.isNull(1)) null else c.getInt(0) to c.getInt(1)
            }
        }.getOrNull()
    }

    /**
     * One modify prompt for every image in [ids] the app does not own, asked
     * before a batch replaces them (Hayn EDIT-15): the grant lasts for the
     * process, so the writes that follow need no prompt each. Null when no
     * prompt is needed (all owned, or below Android 11 where none exists).
     */
    fun batchWriteRequest(ctx: Context, ids: List<String>): PendingIntent? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
        val resolver = ctx.contentResolver
        val foreign = ids.mapNotNull { it.toLongOrNull() }.map {
            ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, it)
        }.filter { uri ->
            val owner = runCatching {
                resolver.query(uri, arrayOf(MediaStore.MediaColumns.OWNER_PACKAGE_NAME), null, null, null)
                    ?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
            }.getOrNull()
            owner != ctx.packageName
        }
        if (foreign.isEmpty()) return null
        return MediaStore.createWriteRequest(resolver, foreign)
    }

    private fun needsPermission(
        resolver: android.content.ContentResolver,
        uri: Uri,
        se: SecurityException,
    ): Outcome {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            return try {
                Outcome.NeedsPermission(MediaStore.createWriteRequest(resolver, listOf(uri)))
            } catch (e: Throwable) {
                Outcome.Refused("createWriteRequest failed: ${e.message}")
            }
        }
        return Outcome.Refused("security exception: ${se.message}")
    }

    @Suppress("DEPRECATION")
    fun pathOf(resolver: android.content.ContentResolver, uri: Uri): String? =
        runCatching {
            resolver.query(uri, arrayOf(MediaStore.MediaColumns.DATA), null, null, null)
                ?.use { c -> if (c.moveToFirst()) c.getString(0) else null }
        }.getOrNull()

    /**
     * Writes the backup back over a touched original, a buffer at a time
     * (W1): reading it whole into the heap could run out of memory at the
     * moment of recovery. The backup is opened and its size read before the
     * original is touched; the copy is checked once the original is closed.
     */
    private fun restore(ctx: Context, uri: Uri, backupPath: String?, why: String): Outcome {
        val backup = backupPath?.let(::File)
        if (backup == null || !backup.isFile) return Outcome.Damaged("$why; no backup to restore")
        return try {
            if (injectFailure == "restore") {
                injectFailure = null
                throw java.io.IOException("injected restore failure")
            }
            FileInputStream(backup).use { input ->
                val expected = input.channel.size()
                if (expected <= 0L) return Outcome.Damaged("$why; empty backup")
                val out = ctx.contentResolver.openOutputStream(uri, "wt")
                    ?: throw IllegalStateException("openOutputStream returned null")
                // A failed close throws here, before anything is reported.
                val copied = out.use {
                    input.copyTo(it, RESTORE_BUFFER_BYTES).also { _ -> it.flush() }
                }
                val size = sizeOf(ctx, uri)
                when {
                    copied != expected -> Outcome.Damaged("$why; restore copied $copied of $expected bytes")
                    size != expected -> Outcome.Damaged("$why; restore read back $size of $expected bytes")
                    else -> Outcome.Restored(why)
                }
            }
        } catch (e: Throwable) {
            Log.w(TAG, "restore failed: ${e.message}")
            Outcome.Damaged("$why; restore failed: ${e.message}")
        }
    }

    private const val RESTORE_BUFFER_BYTES = 64 * 1024

    private fun sizeOf(ctx: Context, uri: Uri): Long =
        ctx.contentResolver.openFileDescriptor(uri, "r")?.use { it.statSize } ?: -1L

    /**
     * MediaProvider rescans after the stream closes, but asynchronously (docs/25
     * §3: the dimensions lagged one write). Waits for an explicit scan (≤10 s);
     * a failed scan only delays the refresh, so it is logged, not fatal.
     */
    fun scan(ctx: Context, path: String?, mime: String) {
        if (path == null) return
        val done = CountDownLatch(1)
        MediaScannerConnection.scanFile(ctx, arrayOf(path), arrayOf(mime)) { _, scanned ->
            if (scanned == null) Log.w(TAG, "scan returned no uri")
            done.countDown()
        }
        if (!done.await(10, TimeUnit.SECONDS)) Log.w(TAG, "scan timed out")
    }
}
