package app.naqaa.hayn

import android.app.Activity
import android.app.ActivityManager
import android.content.Intent
import android.content.IntentSender
import android.graphics.Rect
import android.media.MediaCodecList
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.view.View
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {

    private data class PendingInPlace(
        val id: String,
        val bytes: ByteArray,
        val format: String,
        val backupPath: String?,
        val result: MethodChannel.Result,
    )

    private var pendingInPlace: PendingInPlace? = null
    // The batch modify prompt's answer (EDIT-15): true when granted.
    private var pendingWriteAccess: MethodChannel.Result? = null
    // The move-to-trash prompt's answer (AUD-69).
    private var pendingTrash: MethodChannel.Result? = null
    // Native audio file picker callback for music removal (docs/29).
    private var pendingAudioPick: MethodChannel.Result? = null

    private val sizeExecutor = Executors.newSingleThreadExecutor()
    private val avifExecutor = Executors.newSingleThreadExecutor()
    private val decodeExecutor = Executors.newSingleThreadExecutor()
    // A long video takes a while to copy: nothing else waits behind it.
    private val saveExecutor = Executors.newSingleThreadExecutor()
    // Display-sized decodes (a maxEdge) for the viewer and previews: their own
    // thread, so they do not wait behind a 200 MP crop or an in-place write on
    // decodeExecutor (Hayn RUN-10). Bounded by maxEdge, so two at once fit.
    private val previewExecutor = Executors.newSingleThreadExecutor()
    // Two threads: the compare screen's two images decode side by side; one
    // decoder serialises its own regions anyway.
    private val regionExecutor = Executors.newFixedThreadPool(2)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var upscale: UpscaleNative? = null

    override fun onFlutterUiDisplayed() {
        super.onFlutterUiDisplayed()
        ModelPreparation.start(applicationContext, ModelPreparation.UPSCALE)
        ModelPreparation.start(applicationContext, ModelPreparation.MUSIC)
    }

    override fun onDestroy() {
        pendingInPlace?.result?.success(
            InPlaceWriter.Outcome.Refused("activity destroyed").toMap(),
        )
        pendingInPlace = null
        pendingWriteAccess?.success(false)
        pendingWriteAccess = null
        pendingTrash?.success("refused")
        pendingTrash = null
        pendingAudioPick?.success(null)
        pendingAudioPick = null
        sizeExecutor.shutdown()
        avifExecutor.shutdown()
        decodeExecutor.shutdown()
        saveExecutor.shutdown()
        previewExecutor.shutdown()
        regionExecutor.shutdown()
        upscale?.dispose()
        upscale = null
        super.onDestroy()
    }

    @Deprecated("Required for IntentSender write-permission callback")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQ_PICK_AUDIO) {
            val cb = pendingAudioPick
            pendingAudioPick = null
            val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
            if (cb != null) {
                if (uri == null) {
                    cb.success(null)
                } else {
                    decodeExecutor.execute {
                        val copied = runCatching { copyPickedAudio(uri) }.getOrNull()
                        mainHandler.post { cb.success(copied) }
                    }
                }
            }
            return
        }
        if (requestCode == REQ_WRITE_ACCESS) {
            pendingWriteAccess?.success(resultCode == Activity.RESULT_OK)
            pendingWriteAccess = null
            return
        }
        if (requestCode == REQ_TRASH) {
            pendingTrash?.success(if (resultCode == Activity.RESULT_OK) "ok" else "denied")
            pendingTrash = null
            return
        }
        if (requestCode == REQ_WRITE_IN_PLACE) {
            val req = pendingInPlace
            pendingInPlace = null
            if (req != null) {
                if (resultCode == Activity.RESULT_OK) {
                    decodeExecutor.execute {
                        val outcome = InPlaceWriter.write(
                            applicationContext, req.id, req.bytes, req.format, req.backupPath,
                        )
                        // A second permission request after a grant is a refusal.
                        val answer = if (outcome is InPlaceWriter.Outcome.NeedsPermission) {
                            InPlaceWriter.Outcome.Refused("still no write permission").toMap()
                        } else {
                            outcome.toMap()
                        }
                        mainHandler.post { req.result.success(answer) }
                    }
                } else {
                    req.result.success(mapOf("status" to "denied"))
                }
            }
            return
        }
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // Video compression with the hardware encoders (VideoCompressor). The
        // export runs on the main looper (Media3); its result answers the call.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hayn/video")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "encoders" -> result.success(VideoCompressor.encoders(this))
                    "compress" -> {
                        val id = call.argument<String>("id")
                        val input = call.argument<String>("input")
                        val output = call.argument<String>("output")
                        if (id == null || input == null || output == null) {
                            result.error("args", "missing arguments", null)
                        } else {
                            runCatching {
                                VideoCompressor.start(
                                    this, id, input, output,
                                    hevc = call.argument<Boolean>("hevc") ?: true,
                                    bitrate = (call.argument<Number>("bitrate") ?: 0).toInt(),
                                    shortSide = call.argument<Int>("shortSide") ?: 0,
                                    width = call.argument<Int>("width") ?: 0,
                                    height = call.argument<Int>("height") ?: 0,
                                    fps = call.argument<Int>("fps") ?: 0,
                                    keepHdr = call.argument<Boolean>("keepHdr") ?: false,
                                    audioBitrate = (call.argument<Number>("audioBitrate") ?: 0).toInt(),
                                    startUs = call.argument<Number>("startUs")?.toLong(),
                                    endUs = call.argument<Number>("endUs")?.toLong(),
                                    crop = call.argument<List<Double>>("crop"),
                                    upscaleInput = call.argument<List<Int>>("upscaleInput"),
                                    photoModel = call.argument<Boolean>("photoModel") ?: false,
                                ) { out, error ->
                                    if (error == null) result.success(out) else result.error("export", error, null)
                                }
                            }.onFailure { result.error("export", it.javaClass.simpleName, null) }
                        }
                    }
                    "progress" -> result.success(VideoCompressor.progress(call.argument<String>("id") ?: ""))
                    "cancel" -> {
                        VideoCompressor.cancel(call.argument<String>("id") ?: "")
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hayn/screen")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // The screen stays on while tasks run (AUD-33).
                    "keepOn" -> {
                        val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                        if (call.arguments == true) window.addFlags(flag) else window.clearFlags(flag)
                        result.success(null)
                    }
                    // The crop handles at the screen's sides are not "back" (AUD-50).
                    "excludeBack" -> {
                        if (Build.VERSION.SDK_INT >= 29) {
                            findViewById<View>(FLUTTER_VIEW_ID)?.systemGestureExclusionRects =
                                (call.arguments as List<*>).chunked(4) { r ->
                                    val (l, t, right, b) = r.map { (it as Number).toInt() }
                                    Rect(l, t, right, b)
                                }
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        upscale = UpscaleNative(applicationContext).also {
            it.register(flutterEngine.dartExecutor.binaryMessenger)
        }

        // On-device music removal (TIGER-DnR via LiteRT GPU/CPU, docs/29).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MUSIC_REMOVAL_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "capabilities" -> result.success(MusicRemover.capabilities(applicationContext))
                    // VID-38: debug builds only.
                    "debugMusicHooks" -> {
                        if (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE == 0) {
                            result.error("unavailable", "debug builds only", null)
                        } else {
                            if (call.argument<Boolean>("reset") == true) MusicRemoverDebug.reset()
                            MusicRemoverDebug.enabled = call.argument<Boolean>("enabled") ?: true
                            MusicRemoverDebug.failAt = call.argument<String>("failAt")
                            result.success(MusicRemoverDebug.ledger())
                        }
                    }
                    "process" -> {
                        val id = call.argument<String>("id")
                        val inputPath = call.argument<String>("inputPath")
                        val outputAudioPath = call.argument<String>("outputAudioPath")
                        if (id == null || inputPath == null || outputAudioPath == null) {
                            result.error("args", "missing arguments", null)
                        } else {
                            val strength = (call.argument<Number>("strength") ?: 1.0).toDouble()
                            MusicRemover.start(
                                context = applicationContext,
                                id = id,
                                inputPath = inputPath,
                                outputAudioPath = outputAudioPath,
                                strength = strength,
                            ) { out, code, error ->
                                mainHandler.post {
                                    if (code != null) result.error(code, error, null) else result.success(out)
                                }
                            }
                        }
                    }
                    "progress" -> result.success(MusicRemover.progress(call.argument<String>("id") ?: ""))
                    "cancel" -> {
                        MusicRemover.cancel(call.argument<String>("id") ?: "")
                        result.success(null)
                    }
                    "pickAudioFile" -> {
                        pendingAudioPick?.success(null)
                        pendingAudioPick = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "audio/*"
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_PICK_AUDIO)
                    }
                    "saveAudioFile" -> {
                        val path = call.argument<String>("path")
                        val filename = call.argument<String>("filename") ?: "clean_audio.m4a"
                        if (path == null) {
                            result.error("args", "missing path", null)
                        } else {
                            decodeExecutor.execute {
                                val saved = runCatching { saveAudioToMediaStore(path, filename) }.getOrDefault(false)
                                mainHandler.post { result.success(saved) }
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hayn/gallery")
            .setMethodCallHandler { call, result ->
                val title = call.argument<String>("title")
                val bytes = call.argument<ByteArray>("bytes")
                val path = call.argument<String>("path")
                if (call.method != "save" || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                    result.notImplemented()
                } else if (title == null || (bytes == null && path == null)) {
                    result.error("args", "missing arguments", null)
                } else {
                    val video = call.argument<Boolean>("video") == true
                    val takenMs = call.argument<Number>("takenMs")?.toLong()
                    saveExecutor.execute {
                        val saved = runCatching {
                            GalleryWriter.save(contentResolver, video, title, takenMs) {
                                bytes?.inputStream() ?: java.io.File(path!!).inputStream()
                            }
                        }
                        mainHandler.post {
                            saved
                                .onSuccess { result.success(it.toString()) }
                                .onFailure { result.error("save", it.message, null) }
                        }
                    }
                }
            }

        // The system's share sheet (AUD-05), as UIActivityViewController on iOS.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "hayn/share")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "shareFiles" -> runCatching {
                        startActivity(shareIntent(call.argument<List<String>>("paths").orEmpty()))
                    }
                        .onSuccess { result.success(null) }
                        .onFailure { result.error("share", it.message, null) }
                    else -> result.notImplemented()
                }
            }

        // The launcher icon as this device draws it: the adaptive layers
        // under the system's own mask shape (About screen).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, APP_ICON_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "appIcon" -> {
                        val size = call.argument<Int>("size") ?: 288
                        runCatching { appIconPng(size) }
                            .onSuccess { result.success(it) }
                            .onFailure { result.error("app_icon", it.message, null) }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SIZE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getSizes" -> {
                        val ids = call.argument<List<String>>("ids").orEmpty()
                        sizeExecutor.execute {
                            val sizes = runCatching { querySizes(ids) }.getOrElse { emptyMap() }
                            mainHandler.post { result.success(sizes) }
                        }
                    }
                    "getHeads" -> {
                        val ids = call.argument<List<String>>("ids").orEmpty()
                        sizeExecutor.execute {
                            val heads = readHeads(ids)
                            mainHandler.post { result.success(heads) }
                        }
                    }
                    // Bytes the app may write on the shared storage the
                    // gallery lives on (docs/36: a batch pauses when it runs
                    // out).
                    "freeBytes" -> result.success(
                        runCatching {
                            android.os.StatFs(
                                android.os.Environment.getExternalStorageDirectory().path,
                            ).availableBytes
                        }.getOrNull(),
                    )
                    else -> result.notImplemented()
                }
            }

        // Hardware AVIF (MediaCodec AV1). Encoding blocks, so run it off the
        // platform thread and post the result back. Any failure returns null →
        // Dart falls back to the software encoder, so output can't regress.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AVIF_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAvailable" -> result.success(AvifHwEncoder.isAvailable())
                    "encode" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        val quality = call.argument<Int>("quality") ?: 80
                        if (bytes == null) {
                            result.success(null)
                        } else {
                            avifExecutor.execute {
                                val out = runCatching { AvifHwEncoder.encode(bytes, quality) }
                                    .getOrNull()
                                mainHandler.post { result.success(out) }
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        // The iOS image channel's pixel bridge, as a file on Android (PERF-02);
        // its other methods stay iOS-only (notImplemented → MissingPlugin
        // in Dart, as before).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, IMAGE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Memory for the heavy-work gate (RUN-02): what can be
                    // allocated before the system reclaims, and its threshold.
                    // Whether HEIC can be written at 10 bits (IMG-23).
                    // Codec enumeration off the platform thread (RUN-11).
                    "heicTenBit" -> sizeExecutor.execute {
                        val available = runCatching { HeicTiles.tenBitAvailable() }.getOrDefault(false)
                        mainHandler.post { result.success(available) }
                    }
                    // Whether the system reads AV1 in hardware (IMG-95). Below 10
                    // Android does not say, nor does it read an AVIF.
                    "av1InHardware" -> sizeExecutor.execute {
                        val found = runCatching {
                            Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
                                MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.any { info ->
                                    !info.isEncoder && info.isHardwareAccelerated &&
                                        info.supportedTypes.any { it.equals("video/av01", ignoreCase = true) }
                                }
                        }.getOrDefault(true)
                        mainHandler.post { result.success(found) }
                    }
                    "memoryInfo" -> {
                        val info = ActivityManager.MemoryInfo()
                        (getSystemService(ACTIVITY_SERVICE) as ActivityManager)
                            .getMemoryInfo(info)
                        result.success(
                            mapOf("available" to info.availMem, "threshold" to info.threshold),
                        )
                    }
                    "bakeUprightFile" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        val toSdr = call.argument<Boolean>("toSdr") ?: false
                        val toneMapHlg = call.argument<Boolean>("toneMapHlg") ?: false
                        val maxEdge = call.argument<Int>("maxEdge") ?: 0
                        val colours = call.argument<String>("colours") ?: "srgb"
                        val space = call.argument<FloatArray>("space")
                        val jpegQuality = call.argument<Int>("jpegQuality") ?: 0
                        val orientation = call.argument<Int>("orientation") ?: 0
                        if (bytes == null) {
                            result.success(null)
                        } else {
                            val executor = if (maxEdge > 0 && jpegQuality == 0) previewExecutor else decodeExecutor
                            executor.execute {
                                val out = PlatformDecoder.bakeUprightToFile(
                                    bytes, toSdr, maxEdge, colours, space, cacheDir,
                                    jpegQuality, orientation, toneMapHlg,
                                )
                                mainHandler.post { result.success(out) }
                            }
                        }
                    }
                    // HEIC from bands and tiles (RUN-01): a file path plus the
                    // encoder and its rate mode, for the caller's records.
                    "encodeHeicTiles" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        // A PNG too large for the channel (IMG-75).
                        val png = call.argument<String>("png")
                        val quality = call.argument<Int>("quality") ?: 80
                        val orientation = call.argument<Int>("orientation") ?: 0
                        val depth = call.argument<Int>("depth") ?: 8
                        // Device tests only: another encoder, another rate mode.
                        val encoder = call.argument<String>("encoder")
                        val rateMode = call.argument<String>("rateMode")
                        val alpha = call.argument<Boolean>("alpha") == true
                        if (bytes == null && png == null) {
                            result.success(null)
                        } else {
                            decodeExecutor.execute {
                                val out = HeicTiles.encodeToFile(
                                    bytes, quality, orientation, depth, cacheDir, png, encoder, rateMode,
                                    alpha = alpha,
                                )
                                mainHandler.post {
                                    result.success(
                                        out?.let {
                                            mapOf(
                                                "path" to it.path,
                                                "codec" to it.codec,
                                                "rateMode" to it.rateMode,
                                                "alphaPath" to it.alphaPath,
                                            )
                                        },
                                    )
                                }
                            }
                        }
                    }
                    // Bounded-memory region/tiled crop (RUN-01 / RV-02): writes
                    // HEIC (banded via HeicTiles), JPEG or lossless PNG to cache.
                    "cropImageFile" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        val format = call.argument<String>("format")
                        if (bytes == null || format == null) {
                            result.success(null)
                        } else {
                            val srcOri = call.argument<Int>("orientation") ?: 1
                            val rot = call.argument<Int>("rotationQuarters") ?: 0
                            val flipH = call.argument<Boolean>("flipH") ?: false
                            val flipV = call.argument<Boolean>("flipV") ?: false
                            val fl = call.argument<Double>("fl") ?: 0.0
                            val ft = call.argument<Double>("ft") ?: 0.0
                            val fw = call.argument<Double>("fw") ?: 1.0
                            val fh = call.argument<Double>("fh") ?: 1.0
                            val quality = call.argument<Int>("quality") ?: 90
                            val depth = call.argument<Int>("bitDepth") ?: 0
                            val toSdr = call.argument<Boolean>("toSdr") ?: false
                            val hasAlpha = call.argument<Boolean>("hasAlpha") ?: false
                            decodeExecutor.execute {
                                val out = RegionCrop.cropToFile(
                                    bytes, srcOri, rot, flipH, flipV,
                                    fl, ft, fw, fh, format, quality, depth,
                                    toSdr, hasAlpha, cacheDir,
                                )
                                mainHandler.post {
                                    result.success(
                                        out?.let { mapOf("path" to it.path, "alphaPath" to it.alphaPath) },
                                    )
                                }
                            }
                        }
                    }
                    // EDIT-16: the dimensions the gallery recorded for a saved photo.
                    "recordedSize" -> {
                        val id = call.argument<String>("id")
                        if (id == null) {
                            result.success(null)
                        } else {
                            sizeExecutor.execute {
                                val size = InPlaceWriter.recordedSize(applicationContext, id)
                                mainHandler.post {
                                    result.success(size?.let { listOf(it.first, it.second) })
                                }
                            }
                        }
                    }
                    // One prompt for a batch of in-place replaces (EDIT-15).
                    "requestWriteAccess" -> {
                        val ids = call.argument<List<String>>("ids") ?: emptyList()
                        if (pendingWriteAccess != null || pendingInPlace != null) {
                            result.success(false)
                        } else {
                            sizeExecutor.execute {
                                val intent = runCatching {
                                    InPlaceWriter.batchWriteRequest(applicationContext, ids)
                                }.getOrNull()
                                mainHandler.post {
                                    if (intent == null) {
                                        result.success(true)
                                    } else {
                                        pendingWriteAccess = result
                                        try {
                                            @Suppress("DEPRECATION")
                                            startIntentSenderForResult(
                                                intent.intentSender, REQ_WRITE_ACCESS, null, 0, 0, 0,
                                            )
                                        } catch (_: IntentSender.SendIntentException) {
                                            pendingWriteAccess = null
                                            result.success(false)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    // Android 11+: moves the photos and videos to the trash
                    // after the system's prompt. The plugin asks MediaStore
                    // about each one first: seconds with nothing on screen for
                    // a large selection (AUD-69).
                    "deleteAssets" -> {
                        val ids = call.argument<List<String>>("ids").orEmpty()
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || pendingTrash != null) {
                            result.success("refused")
                        } else {
                            pendingTrash = result
                            sizeExecutor.execute {
                                val request = runCatching {
                                    presentUris(ids).takeIf { it.isNotEmpty() }?.let {
                                        MediaStore.createTrashRequest(contentResolver, it, true)
                                    }
                                }
                                mainHandler.post {
                                    // The activity may have ended and answered.
                                    val waiting = pendingTrash ?: return@post
                                    val answer = request.mapCatching { intent ->
                                        if (intent == null) {
                                            "ok" // all gone already
                                        } else {
                                            @Suppress("DEPRECATION")
                                            startIntentSenderForResult(
                                                intent.intentSender, REQ_TRASH, null, 0, 0, 0,
                                            )
                                            null
                                        }
                                    }.getOrElse { "refused" }
                                    if (answer != null) {
                                        pendingTrash = null
                                        waiting.success(answer)
                                    }
                                }
                            }
                        }
                    }
                    // In-place overwrite via MediaStore (docs/25-IN-PLACE-EDITING.md):
                    // writes directly if owned, or prompts once via createWriteRequest.
                    "editAssetInPlace" -> {
                        val id = call.argument<String>("id")
                        val bytes = call.argument<ByteArray>("bytes")
                        val format = call.argument<String>("format")
                        val backupPath = call.argument<String>("backupPath")
                        if (id == null || bytes == null || format == null) {
                            result.success(InPlaceWriter.Outcome.Refused("missing arguments").toMap())
                        } else {
                            decodeExecutor.execute {
                                val outcome = InPlaceWriter.write(applicationContext, id, bytes, format, backupPath)
                                mainHandler.post {
                                    if (outcome !is InPlaceWriter.Outcome.NeedsPermission) {
                                        result.success(outcome.toMap())
                                    } else if (pendingInPlace != null) {
                                        result.success(InPlaceWriter.Outcome.Refused("another request is open").toMap())
                                    } else {
                                        pendingInPlace = PendingInPlace(id, bytes, format, backupPath, result)
                                        try {
                                            @Suppress("DEPRECATION")
                                            startIntentSenderForResult(
                                                outcome.pendingIntent.intentSender,
                                                REQ_WRITE_IN_PLACE,
                                                null, 0, 0, 0,
                                            )
                                        } catch (_: IntentSender.SendIntentException) {
                                            pendingInPlace = null
                                            result.success(InPlaceWriter.Outcome.Refused("permission dialog failed").toMap())
                                        }
                                    }
                                }
                            }
                        }
                    }
                    // Integration tests only (EDIT-01): fail the next in-place
                    // write after truncation ("write") or its restore too.
                    "decodesFully" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        if (bytes == null) {
                            result.success(false)
                        } else {
                            decodeExecutor.execute {
                                val ok = PlatformDecoder.decodesFully(bytes)
                                mainHandler.post { result.success(ok) }
                            }
                        }
                    }
                    // Integration tests only: the MediaStore row as the
                    // gallery holds it (EDIT-03/04/11/14 checks).
                    // Test only (docs/27): how Android's readers see a
                    // research video, and the device's video encoders.
                    "debugVideoProbe" -> {
                        if (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE == 0) {
                            result.error("unavailable", "debug builds only", null)
                        } else {
                            val path = call.argument<String>("path")
                            val times = call.argument<List<Number>>("timesUs")?.map { it.toLong() } ?: emptyList()
                            if (path == null) {
                                result.success(null)
                            } else {
                                decodeExecutor.execute {
                                    val probe = VideoProbe.probe(path, times)
                                    mainHandler.post { result.success(probe) }
                                }
                            }
                        }
                    }
                    "debugVideoEncoders" -> {
                        if (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE == 0) {
                            result.error("unavailable", "debug builds only", null)
                        } else {
                            result.success(VideoProbe.encoders())
                        }
                    }
                    "debugMediaRow" -> {
                        if (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE == 0) {
                            result.error("unavailable", "debug builds only", null)
                        } else {
                            val id = call.argument<String>("id")?.toLongOrNull()
                            if (id == null) {
                                result.success(null)
                            } else {
                                sizeExecutor.execute {
                                    val row = runCatching { mediaRow(id) }.getOrNull()
                                    mainHandler.post { result.success(row) }
                                }
                            }
                        }
                    }
                    "debugInjectInPlaceFailure" -> {
                        if (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE == 0) {
                            result.error("unavailable", "debug builds only", null)
                        } else {
                            InPlaceWriter.injectFailure = call.argument<String>("mode")
                            result.success(true)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        // Region decoding for the zoomed viewer and compare screen (PERF-03):
        // tiles of the part in view, never the whole image.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, REGION_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "open" -> {
                        val path = call.argument<String>("path")
                        val orientation = call.argument<Int>("orientation") ?: 0
                        val space = call.argument<FloatArray>("space")
                        if (path == null) {
                            result.success(null)
                        } else {
                            regionExecutor.execute {
                                val out = RegionDecoders.open(path, orientation, space)
                                mainHandler.post {
                                    result.success(
                                        out?.let {
                                            mapOf("id" to it.id, "width" to it.width, "height" to it.height)
                                        },
                                    )
                                }
                            }
                        }
                    }
                    "tiles" -> {
                        val id = call.argument<Int>("id") ?: 0
                        val rect = call.argument<IntArray>("rect")
                        val cuts = call.argument<IntArray>("cuts") ?: IntArray(0)
                        val sample = call.argument<Int>("sample") ?: 1
                        if (rect == null || rect.size != 4) {
                            result.success(null)
                        } else {
                            regionExecutor.execute {
                                val out = RegionDecoders.tiles(
                                    id, rect[0], rect[1], rect[2], rect[3], cuts, sample,
                                )
                                mainHandler.post {
                                    result.success(
                                        out?.map {
                                            mapOf("width" to it.width, "height" to it.height, "pixels" to it.pixels)
                                        },
                                    )
                                }
                            }
                        }
                    }
                    "close" -> {
                        val id = call.argument<Int>("id") ?: 0
                        regionExecutor.execute { RegionDecoders.close(id) }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * Resolves byte sizes straight from MediaStore's `_size` column — no file
     * is opened or copied. photo_manager asset ids on Android are the
     * MediaStore `_id`, so we select rows by id and read their size.
     *
     * Returns `id -> size`; ids without a positive size are omitted so the Dart
     * side falls back for them.
     */
    private fun querySizes(ids: List<String>): Map<String, Long> {
        val out = HashMap<String, Long>()
        // Only numeric MediaStore ids are queryable here.
        val numeric = ids.filter { it.toLongOrNull() != null }
        if (numeric.isEmpty()) return out

        val resolver = applicationContext.contentResolver
        val uri = MediaStore.Files.getContentUri("external")
        val projection = arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.SIZE)

        // Chunk to stay well under SQLite's 999 bound-variable limit.
        numeric.chunked(900).forEach { chunk ->
            val placeholders = chunk.joinToString(",") { "?" }
            val selection = "${MediaStore.MediaColumns._ID} IN ($placeholders)"
            val args = chunk.toTypedArray()
            resolver.query(uri, projection, selection, args, null)?.use { cursor ->
                val idCol = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val sizeCol = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns.SIZE)
                while (cursor.moveToNext()) {
                    val size = cursor.getLong(sizeCol)
                    if (size > 0) {
                        out[cursor.getLong(idCol).toString()] = size
                    }
                }
            }
        }
        return out
    }

    /** Where MediaStore holds the photos and videos of [ids] still there. */
    private fun presentUris(ids: List<String>): List<android.net.Uri> {
        val out = ArrayList<android.net.Uri>()
        val columns = arrayOf(MediaStore.MediaColumns._ID, MediaStore.Files.FileColumns.MEDIA_TYPE)
        ids.mapNotNull { it.toLongOrNull() }.chunked(900).forEach { chunk ->
            // A failed read is not "all gone": it throws.
            checkNotNull(
                contentResolver.query(
                    MediaStore.Files.getContentUri("external"),
                    columns,
                    "${MediaStore.MediaColumns._ID} IN (${chunk.joinToString(",")})",
                    null,
                    null,
                ),
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    val collection = when (cursor.getInt(1)) {
                        MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO ->
                            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                        else -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                    }
                    out += android.content.ContentUris.withAppendedId(collection, cursor.getLong(0))
                }
            }
        }
        return out
    }

    /** The first 256 bytes of each photo; an unreadable one is left out. */
    private fun readHeads(ids: List<String>): Map<String, ByteArray> {
        val out = HashMap<String, ByteArray>()
        val files = MediaStore.Files.getContentUri("external")
        for (id in ids) {
            val uri = android.content.ContentUris.withAppendedId(files, id.toLongOrNull() ?: continue)
            runCatching {
                contentResolver.openInputStream(uri)?.use { stream ->
                    val head = ByteArray(256)
                    var read = 0
                    while (read < head.size) {
                        val n = stream.read(head, read, head.size - read)
                        if (n < 0) break
                        read += n
                    }
                    out[id] = head.copyOf(read)
                }
            }
        }
        return out
    }

    private fun mediaRow(id: Long): Map<String, Any?>? {
        val uri = android.content.ContentUris.withAppendedId(
            android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id,
        )
        val cols = mutableListOf(
            android.provider.MediaStore.MediaColumns.DISPLAY_NAME,
            android.provider.MediaStore.MediaColumns.MIME_TYPE,
            android.provider.MediaStore.MediaColumns.SIZE,
            android.provider.MediaStore.MediaColumns.WIDTH,
            android.provider.MediaStore.MediaColumns.HEIGHT,
            android.provider.MediaStore.Images.ImageColumns.DATE_TAKEN,
            android.provider.MediaStore.MediaColumns.DATE_ADDED,
        )
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.Q) {
            cols += android.provider.MediaStore.MediaColumns.IS_PENDING
            cols += android.provider.MediaStore.MediaColumns.OWNER_PACKAGE_NAME
        }
        val qargs = android.os.Bundle()
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.R) {
            qargs.putInt(
                android.provider.MediaStore.QUERY_ARG_MATCH_PENDING,
                android.provider.MediaStore.MATCH_INCLUDE,
            )
        }
        return contentResolver.query(uri, cols.toTypedArray(), qargs, null)?.use { c ->
            if (!c.moveToFirst()) return@use null
            cols.mapIndexed { i, name -> name to c.getString(i) }.toMap()
        }
    }

    private fun copyPickedAudio(uri: android.net.Uri): Map<String, String>? {
        var displayName = "audio.m4a"
        contentResolver.query(
            uri,
            arrayOf(android.provider.OpenableColumns.DISPLAY_NAME),
            null, null, null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val n = cursor.getString(0)
                if (!n.isNullOrBlank()) displayName = n
            }
        }
        val safeName = displayName.replace(Regex("[^A-Za-z0-9._-]"), "_")
        val outFile = java.io.File(cacheDir, "hayn_audio_${System.currentTimeMillis()}_$safeName")
        contentResolver.openInputStream(uri)?.use { input ->
            outFile.outputStream().use { output -> input.copyTo(output) }
        } ?: return null
        return mapOf("path" to outFile.absolutePath, "name" to displayName)
    }

    private fun saveAudioToMediaStore(sourcePath: String, filename: String): Boolean {
        val src = java.io.File(sourcePath)
        if (!src.exists() || src.length() == 0L) return false
        val values = android.content.ContentValues().apply {
            put(MediaStore.Audio.Media.DISPLAY_NAME, filename)
            put(MediaStore.Audio.Media.MIME_TYPE, "audio/mp4")
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.Q) {
                put(MediaStore.Audio.Media.RELATIVE_PATH, "Music/Hayn")
                put(MediaStore.Audio.Media.IS_PENDING, 1)
            }
        }
        val uri = contentResolver.insert(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, values) ?: return false
        return try {
            contentResolver.openOutputStream(uri)?.use { out ->
                src.inputStream().use { input -> input.copyTo(out) }
            } ?: return false
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.Q) {
                val done = android.content.ContentValues().apply {
                    put(MediaStore.Audio.Media.IS_PENDING, 0)
                }
                contentResolver.update(uri, done, null, null)
            }
            true
        } catch (_: Throwable) {
            contentResolver.delete(uri, null, null)
            false
        }
    }

    /** The app's icon drawn [size] px square, as PNG bytes. */
    private fun appIconPng(size: Int): ByteArray {
        val icon = packageManager.getApplicationIcon(applicationInfo)
        val bitmap = android.graphics.Bitmap.createBitmap(
            size, size, android.graphics.Bitmap.Config.ARGB_8888,
        )
        icon.setBounds(0, 0, size, size)
        icon.draw(android.graphics.Canvas(bitmap))
        return java.io.ByteArrayOutputStream().use { out ->
            bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, out)
            bitmap.recycle()
            out.toByteArray()
        }
    }

    private companion object {
        const val SIZE_CHANNEL = "hayn/media_size"
        const val APP_ICON_CHANNEL = "hayn/app_icon"
        const val AVIF_CHANNEL = "hayn/avif"
        const val IMAGE_CHANNEL = "hayn/metadata"
        const val REGION_CHANNEL = "hayn/region"
        const val MUSIC_REMOVAL_CHANNEL = "hayn/music_removal"
        const val REQ_WRITE_IN_PLACE = 9411
        const val REQ_WRITE_ACCESS = 9412
        const val REQ_TRASH = 9414
        const val REQ_PICK_AUDIO = 9413
    }
}
