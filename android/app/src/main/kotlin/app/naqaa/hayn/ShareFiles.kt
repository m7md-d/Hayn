package app.naqaa.hayn

import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import java.io.File

/** Its own class: the manifest merger joins providers of the same class, and plugins ship some. */
class ShareFileProvider : FileProvider()

/** The chooser for [paths]: each opened read-only to the app the user picks, and to it alone. */
fun Context.shareIntent(paths: List<String>): Intent {
    require(paths.isNotEmpty()) { "nothing to share" }
    val files = paths.map(::File)
    val uris = ArrayList<Uri>(files.map { FileProvider.getUriForFile(this, "$packageName.share", it) })
    val types = files.map {
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(it.extension.lowercase())
            ?: "application/octet-stream"
    }.distinct()
    val send = Intent(if (uris.size == 1) Intent.ACTION_SEND else Intent.ACTION_SEND_MULTIPLE).apply {
        type = types.singleOrNull()
            ?: types.map { it.substringBefore('/') }.distinct().singleOrNull()?.let { "$it/*" }
            ?: "*/*"
        if (uris.size == 1) putExtra(Intent.EXTRA_STREAM, uris[0])
        else putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
        clipData = ClipData.newRawUri(null, uris[0]).apply {
            uris.drop(1).forEach { addItem(ClipData.Item(it)) }
        }
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }
    return Intent.createChooser(send, null)
}
