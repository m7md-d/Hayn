package app.naqaa.hayn

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.Build
import android.os.PowerManager
import android.util.Log
import com.google.ai.edge.litert.Accelerator
import com.google.ai.edge.litert.CompiledModel
import com.google.ai.edge.litert.TensorBuffer
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.ByteOrder
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin

// ─────────────────────────────────────────────────────────────────────────────
// MusicRemover — on-device music removal (TIGER-DnR music branch, 1.4M).
//
// Pipeline (constant low RAM, streams any duration without loading full PCM):
//   MediaExtractor + MediaCodec decode -> mono downmix + streaming resampler to
//   44.1 kHz Float32 -> rolling overlap-add ring buffer (130,560 samples, hop
//   65,536, 50% Hann window) -> radix-2 FFT STFT (n_fft=2048, hop=512) ->
//   LiteRT CompiledModel (NPU -> GPU -> XNNPACK CPU fallback; Encoder + 1-Step
//   Separator x8 + Decoder) -> iSTFT -> clean = mix - strength * music ->
//   16-bit PCM WAV; FFmpeg makes the single AAC encode (VID-21).
// ─────────────────────────────────────────────────────────────────────────────

/**
 * Test hooks for the engine's resources (VID-38), off unless a debug
 * build's integration test turns them on through the channel: a failure
 * injected at a named point, and a count of each resource created and closed.
 */
internal object MusicRemoverDebug {
    @Volatile
    var enabled = false

    @Volatile
    var failAt: String? = null
    private val created = ConcurrentHashMap<String, Int>()
    private val closed = ConcurrentHashMap<String, Int>()

    fun fail(point: String) {
        if (enabled && failAt == point) throw java.io.IOException("injected failure at $point")
    }

    fun created(kind: String, count: Int = 1) {
        if (enabled && count > 0) created.merge(kind, count, Int::plus)
    }

    fun closed(kind: String) {
        if (enabled) closed.merge(kind, 1, Int::plus)
    }

    fun ledger(): Map<String, Any> = mapOf("created" to HashMap(created), "closed" to HashMap(closed))

    fun reset() {
        created.clear()
        closed.clear()
        failAt = null
    }
}

object MusicRemover {
    private const val TAG = "HaynMusicRemover"
    const val SAMPLE_RATE = 44_100
    const val N_FFT = 2048
    const val HALF_FFT = 1024
    const val N_FREQ = 1025
    const val STFT_HOP = 512
    const val N_FRAMES = 256
    const val CHUNK_SAMPLES = (N_FRAMES - 1) * STFT_HOP // 130,560 (~2.9605 s)
    const val HOP_SAMPLES = 128 * STFT_HOP              //  65,536 (~1.4861 s)

    private const val ASSET_DIR = "models/tiger_dnr"

    private val executor = Executors.newSingleThreadExecutor()
    private val progressMap = ConcurrentHashMap<String, Double>()
    private val cancelledIds = ConcurrentHashMap.newKeySet<String>()

    /** Ends a job that waits for the engine; a cancel takes it (VID-53). */
    private val waiting = ConcurrentHashMap<String, () -> Unit>()

    @Volatile
    private var engine: TigerLiteRtEngine? = null

    fun capabilities(context: Context): Map<String, Any> {
        val available = runCatching {
            val files = context.assets.list(ASSET_DIR)?.toSet() ?: emptySet()
            files.contains("tiger_enc_T256.tflite") &&
                files.contains("tiger_sep_step_T256.tflite") &&
                files.contains("tiger_dec_T256.tflite")
        }.getOrDefault(false)
        return mapOf(
            "available" to available,
            "model" to "TIGER-DnR (music branch, 1.4M)",
            "accelerator" to (engine?.acceleratorLabel ?: "LiteRT (NPU/GPU/CPU)"),
            "sampleRate" to SAMPLE_RATE,
            "chunkSamples" to CHUNK_SAMPLES,
            "hopSamples" to HOP_SAMPLES,
        )
    }

    fun progress(id: String): Double = progressMap[id] ?: 0.0

    /**
     * A job that still waits for the engine ends now, before it opened a file;
     * the load goes on for the next one. A running one ends after its chunk.
     */
    fun cancel(id: String) {
        val end = waiting.remove(id)
        if (end != null) end() else cancelledIds.add(id)
    }

    /** Called in [ModelPreparation]'s process. GPU only: the CPU has no programs to build. */
    fun fillGpuCache(context: Context) = withGpuCache(context, ModelPreparation.MUSIC) {
        TigerLiteRtEngine.MODELS.forEach { TigerLiteRtEngine.open(context, it, arrayOf(Accelerator.GPU)).close() }
    }

    fun start(
        context: Context,
        id: String,
        inputPath: String,
        outputAudioPath: String,
        strength: Double,
        // (result, error code, message): the code is "cancelled", "source"
        // when the demuxer or decoder refused the input, else "process" (N3).
        onComplete: (Map<String, Any>?, String?, String?) -> Unit,
    ) {
        val appContext = context.applicationContext
        progressMap[id] = 0.0
        waiting[id] = {
            clearState(id)
            onComplete(null, "cancelled", "cancelled")
        }
        executor.execute {
            val t0 = System.nanoTime()
            val loaded = runCatching { getOrLoadEngine(appContext) }
            val loadTime = System.nanoTime() - t0
            waiting.remove(id) ?: return@execute // cancelled while it waited
            try {
                val stats = processStreaming(
                    context = appContext,
                    eng = loaded.getOrThrow(),
                    loadTime = loadTime,
                    id = id,
                    inputPath = inputPath,
                    outputAudioPath = outputAudioPath,
                    strength = strength.toFloat().coerceIn(0f, 1f),
                )
                val elapsedMs = ((System.nanoTime() - t0) / 1_000_000L).toInt()
                val out = stats.toMutableMap()
                out["elapsedMs"] = elapsedMs
                clearState(id)
                onComplete(out, null, null)
            } catch (_: CancelledException) {
                File(outputAudioPath).delete()
                clearState(id)
                onComplete(null, "cancelled", "cancelled")
            } catch (s: SourceRejected) {
                Log.w(TAG, "Source refused", s)
                File(outputAudioPath).delete()
                clearState(id)
                onComplete(null, "source", s.message)
            } catch (t: Throwable) {
                Log.e(TAG, "Music removal failed", t)
                File(outputAudioPath).delete()
                clearState(id)
                onComplete(null, "process", t.message ?: t.javaClass.simpleName)
            }
        }
    }

    private fun clearState(id: String) {
        progressMap.remove(id)
        cancelledIds.remove(id)
    }

    private fun checkCancelled(id: String) {
        if (cancelledIds.contains(id)) throw CancelledException()
    }

    /**
     * One step of opening or decoding the source (N3): what it throws means
     * the demuxer or decoder refused the input, which FFmpeg's PCM may still
     * serve. Not a cancel, nor a codec out of device resources, which another
     * input would not change; an Error (out of memory) is not an Exception.
     */
    private inline fun <T> source(step: String, block: () -> T): T = try {
        block()
    } catch (e: CancelledException) {
        throw e
    } catch (e: MediaCodec.CodecException) {
        if (outOfResources(e)) throw e
        throw SourceRejected("$step: ${e.diagnosticInfo}", e)
    } catch (e: Exception) {
        throw SourceRejected("$step: ${e.message ?: e.javaClass.simpleName}", e)
    }

    private fun outOfResources(e: MediaCodec.CodecException): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
            (e.errorCode == MediaCodec.CodecException.ERROR_INSUFFICIENT_RESOURCE ||
                e.errorCode == MediaCodec.CodecException.ERROR_RECLAIMED)

    @Synchronized
    private fun getOrLoadEngine(context: Context): TigerLiteRtEngine {
        engine?.let { return it }
        val loaded = withGpuCache(context, ModelPreparation.MUSIC) { TigerLiteRtEngine(context) }
        engine = loaded
        return loaded
    }

    private fun processStreaming(
        context: Context,
        eng: TigerLiteRtEngine,
        loadTime: Long,
        id: String,
        inputPath: String,
        outputAudioPath: String,
        strength: Float,
    ): Map<String, Any> {
        var readTime = 0L
        var inferenceTime = 0L
        var writeTime = 0L
        // FFmpeg owns the AAC encode (VID-21): the engine writes PCM only.
        require(outputAudioPath.endsWith(".wav", ignoreCase = true)) { "PCM output must be .wav" }
        File(outputAudioPath).delete()

        // Each resource is owned from the moment it exists, and released in
        // reverse order however the run ends, a failed setup included (N2).
        val extractor = MediaExtractor()
        MusicRemoverDebug.created("extractor")
        var decoderOrNull: MediaCodec? = null
        var decoderStarted = false
        var writer: StreamingWavWriter? = null
        try {
            source("open") {
                MusicRemoverDebug.fail("open")
                extractor.setDataSource(inputPath)
            }
            val (audioTrackIndex, inputFormat) = source("tracks") {
                (0 until extractor.trackCount).firstNotNullOfOrNull { i ->
                    val fmt = extractor.getTrackFormat(i)
                    if (fmt.getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true) i to fmt else null
                }
            } ?: throw SourceRejected("Input file has no readable audio track")

            val mime = source("format") { inputFormat.getString(MediaFormat.KEY_MIME)!! }
            val srcSampleRate = source("format") { inputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE) }
            val srcChannels = source("format") { inputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT) }
            val durationUs = source("format") {
                if (inputFormat.containsKey(MediaFormat.KEY_DURATION)) inputFormat.getLong(MediaFormat.KEY_DURATION) else 0L
            }
            val estTotalSamples = max(1L, (durationUs * SAMPLE_RATE) / 1_000_000L)

            source("select") { extractor.selectTrack(audioTrackIndex) }
            val decoder = source("decoder") { MediaCodec.createDecoderByType(mime) }
            decoderOrNull = decoder
            MusicRemoverDebug.created("decoder")
            source("configure") {
                MusicRemoverDebug.fail("configure")
                decoder.configure(inputFormat, null, null, 0)
            }
            source("start") {
                MusicRemoverDebug.fail("start")
                decoder.start()
            }
            decoderStarted = true

            val encoder = StreamingWavWriter(outputAudioPath, SAMPLE_RATE)
            writer = encoder

            val leftPad = CHUNK_SAMPLES / 2
            val olaWin = FloatArray(CHUNK_SAMPLES) { i ->
                (0.5 * (1.0 - cos(2.0 * PI * i / (CHUNK_SAMPLES - 1)))).toFloat()
            }

            // Rolling input & output buffers (constant ~4 MB working set).
            var inBuf = FloatArray(CHUNK_SAMPLES * 3)
            var inCount = 0
            var inBufStart = 0L

            var outAcc = FloatArray(CHUNK_SAMPLES * 2)
            var outW = FloatArray(CHUNK_SAMPLES * 2)
            var outAccStart = 0L
            var nextChunkStart = 0L
            var totalRealSamples = 0L
            var leftPadInserted = false
            var decoderInputDone = false
            var decoderOutputDone = false
            var chunksProcessed = 0
            var activeSrcRate = srcSampleRate
            var activeSrcChannels = srcChannels
            val resampler = StreamingCubicResampler(srcSampleRate, SAMPLE_RATE)
            val decInfo = MediaCodec.BufferInfo()

            fun ensureInCapacity(needed: Int) {
                if (needed <= inBuf.size) return
                var next = inBuf.size * 2
                while (next < needed) next *= 2
                inBuf = inBuf.copyOf(next)
            }

            fun appendRealSamples(samples: FloatArray, count: Int) {
                if (count <= 0) return
                if (!leftPadInserted) {
                    ensureInCapacity(inCount + leftPad + count)
                    for (i in 0 until leftPad) {
                        val srcIdx = (leftPad - i).coerceIn(0, count - 1)
                        inBuf[inCount + i] = samples[srcIdx]
                    }
                    inCount += leftPad
                    leftPadInserted = true
                }
                ensureInCapacity(inCount + count)
                System.arraycopy(samples, 0, inBuf, inCount, count)
                inCount += count
                totalRealSamples += count.toLong()
            }

            fun pumpDecoder(minNeededInBuf: Int) {
                while (!decoderOutputDone && inCount < minNeededInBuf) {
                    checkCancelled(id)
                    if (!decoderInputDone) source("decode") {
                        val inIdx = decoder.dequeueInputBuffer(5_000)
                        if (inIdx >= 0) {
                            val buf = decoder.getInputBuffer(inIdx)!!
                            val sampleSize = extractor.readSampleData(buf, 0)
                            if (sampleSize < 0) {
                                decoder.queueInputBuffer(
                                    inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                                )
                                decoderInputDone = true
                            } else {
                                decoder.queueInputBuffer(inIdx, 0, sampleSize, extractor.sampleTime, 0)
                                extractor.advance()
                            }
                        }
                    }

                    val outIdx = source("decode") {
                        MusicRemoverDebug.fail("decode")
                        decoder.dequeueOutputBuffer(decInfo, 5_000)
                    }
                    when {
                        outIdx >= 0 -> {
                            val outBuf = decoder.getOutputBuffer(outIdx)
                            if (outBuf != null && decInfo.size > 0) {
                                outBuf.position(decInfo.offset)
                                outBuf.limit(decInfo.offset + decInfo.size)
                                val shortBuf = outBuf.order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
                                val totalShorts = shortBuf.remaining()
                                val frames = totalShorts / max(1, activeSrcChannels)
                                val mono = FloatArray(frames)
                                val invScale = 1.0f / (32768.0f * max(1, activeSrcChannels))
                                for (f in 0 until frames) {
                                    var sum = 0f
                                    for (c in 0 until activeSrcChannels) {
                                        sum += shortBuf.get().toFloat()
                                    }
                                    mono[f] = sum * invScale
                                }
                                if (activeSrcRate == SAMPLE_RATE) {
                                    appendRealSamples(mono, frames)
                                } else {
                                    val resampled = resampler.process(mono, frames)
                                    appendRealSamples(resampled, resampled.size)
                                }
                            }
                            decoder.releaseOutputBuffer(outIdx, false)
                            if ((decInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                decoderOutputDone = true
                            }
                        }
                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            val fmt = decoder.outputFormat
                            if (fmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                                activeSrcRate = fmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                                resampler.updateSourceRate(activeSrcRate)
                            }
                            if (fmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                                activeSrcChannels = fmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                            }
                        }
                    }
                }

                if (decoderOutputDone) {
                    if (!leftPadInserted) {
                        ensureInCapacity(leftPad)
                        for (i in 0 until leftPad) inBuf[i] = 0f
                        inCount = leftPad
                        leftPadInserted = true
                    }
                    val paddedEndNeeded = leftPad.toLong() + totalRealSamples + CHUNK_SAMPLES.toLong()
                    val curEnd = inBufStart + inCount.toLong()
                    if (curEnd < paddedEndNeeded) {
                        val extra = (paddedEndNeeded - curEnd).toInt()
                        ensureInCapacity(inCount + extra)
                        val avail = inCount
                        for (i in 0 until extra) {
                            inBuf[inCount + i] = if (avail > 1) {
                                val idx = (avail - 2 - (i % max(1, avail - 1))).coerceAtLeast(0)
                                inBuf[idx]
                            } else {
                                0f
                            }
                        }
                        inCount += extra
                    }
                }
            }

            fun flushFinalized(targetGlobal: Long) {
                val realEndGlobal = if (decoderOutputDone) leftPad.toLong() + totalRealSamples else Long.MAX_VALUE / 2
                val flushEnd = min(targetGlobal, realEndGlobal)
                if (flushEnd <= outAccStart) return
                val count = (flushEnd - outAccStart).toInt()
                val emit = FloatArray(count)
                var emitLen = 0
                for (i in 0 until count) {
                    val g = outAccStart + i.toLong()
                    if (g >= leftPad.toLong() && (!decoderOutputDone || g < leftPad.toLong() + totalRealSamples)) {
                        val w = max(outW[i], 1e-8f)
                        emit[emitLen++] = (outAcc[i] / w).coerceIn(-1f, 1f)
                    }
                }
                if (emitLen > 0) {
                    val writeStart = System.nanoTime()
                    encoder.writeFloatSamples(emit, emitLen)
                    writeTime += System.nanoTime() - writeStart
                }
                val remaining = outAcc.size - count
                if (remaining > 0) {
                    System.arraycopy(outAcc, count, outAcc, 0, remaining)
                    System.arraycopy(outW, count, outW, 0, remaining)
                    java.util.Arrays.fill(outAcc, remaining, outAcc.size, 0f)
                    java.util.Arrays.fill(outW, remaining, outW.size, 0f)
                } else {
                    java.util.Arrays.fill(outAcc, 0f)
                    java.util.Arrays.fill(outW, 0f)
                }
                outAccStart += count.toLong()
            }

            val chunk = FloatArray(CHUNK_SAMPLES)
            while (true) {
                checkCancelled(id)
                val offsetInBuf = (nextChunkStart - inBufStart).toInt()
                val readStart = System.nanoTime()
                pumpDecoder(offsetInBuf + CHUNK_SAMPLES)
                readTime += System.nanoTime() - readStart

                if (decoderOutputDone && nextChunkStart >= leftPad.toLong() + totalRealSamples) break
                if (offsetInBuf + CHUNK_SAMPLES > inCount) break

                System.arraycopy(inBuf, offsetInBuf, chunk, 0, CHUNK_SAMPLES)
                val inferenceStart = System.nanoTime()
                val cleanChunk = eng.removeMusicChunk(chunk, strength)
                inferenceTime += System.nanoTime() - inferenceStart
                chunksProcessed++

                val relStart = (nextChunkStart - outAccStart).toInt()
                if (relStart + CHUNK_SAMPLES > outAcc.size) {
                    val nextSize = max(outAcc.size * 2, relStart + CHUNK_SAMPLES)
                    outAcc = outAcc.copyOf(nextSize)
                    outW = outW.copyOf(nextSize)
                }
                for (i in 0 until CHUNK_SAMPLES) {
                    val w = olaWin[i]
                    outAcc[relStart + i] += cleanChunk[i] * w
                    outW[relStart + i] += w
                }

                nextChunkStart += HOP_SAMPLES.toLong()
                flushFinalized(nextChunkStart)

                val dropCount = (nextChunkStart - inBufStart).toInt()
                if (dropCount in 1..inCount) {
                    val rem = inCount - dropCount
                    System.arraycopy(inBuf, dropCount, inBuf, 0, rem)
                    inCount = rem
                    inBufStart += dropCount.toLong()
                }

                val expectedSamples = if (decoderOutputDone) totalRealSamples else estTotalSamples
                val expectedChunks = max(1L, (expectedSamples + leftPad + HOP_SAMPLES - 1) / HOP_SAMPLES)
                progressMap[id] = min(0.95, chunksProcessed.toDouble() / expectedChunks)
                applyThermalPacing(context)
            }

            flushFinalized(leftPad.toLong() + totalRealSamples)
            val finishStart = System.nanoTime()
            encoder.finish()
            writeTime += System.nanoTime() - finishStart
            progressMap[id] = 1.0

            return mapOf(
                "outputPath" to outputAudioPath,
                "sampleRate" to SAMPLE_RATE,
                "samples" to encoder.totalSamplesWritten.toInt(),
                "chunks" to chunksProcessed,
                "accelerator" to eng.acceleratorLabel,
                "timingsMs" to mapOf(
                    "modelLoad" to loadTime / 1_000_000L,
                    "audioRead" to readTime / 1_000_000L,
                    "inference" to inferenceTime / 1_000_000L,
                    "audioWrite" to writeTime / 1_000_000L,
                ),
            )
        } finally {
            writer?.let { runCatching { it.release() } }
            decoderOrNull?.let { d ->
                if (decoderStarted) {
                    runCatching {
                        MusicRemoverDebug.fail("stop")
                        d.stop()
                    }
                }
                runCatching { d.release() }
                MusicRemoverDebug.closed("decoder")
            }
            runCatching { extractor.release() }
            MusicRemoverDebug.closed("extractor")
        }
    }

    private fun applyThermalPacing(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
        when (pm.currentThermalStatus) {
            PowerManager.THERMAL_STATUS_MODERATE -> Thread.sleep(20)
            PowerManager.THERMAL_STATUS_SEVERE,
            PowerManager.THERMAL_STATUS_CRITICAL,
            PowerManager.THERMAL_STATUS_EMERGENCY,
            PowerManager.THERMAL_STATUS_SHUTDOWN,
            -> Thread.sleep(60)
        }
    }

    private class CancelledException : RuntimeException("cancelled")

    /** The demuxer or decoder refused the input (N3). */
    private class SourceRejected(message: String, cause: Throwable? = null) :
        RuntimeException(message, cause)
}

/// LiteRT CompiledModel engine for TIGER-DnR (music branch) with automatic NPU -> GPU -> CPU selection.
private class TigerLiteRtEngine(context: Context) {
    private val stft = TigerKotlinStft()
    private val enc: CompiledModel
    private val sep: CompiledModel
    private val dec: CompiledModel

    private val encIn: List<TensorBuffer>
    private val encOut: List<TensorBuffer>
    private val sepIn: List<TensorBuffer>
    private val sepInAlt: List<TensorBuffer>
    private val sepOut: List<TensorBuffer>
    private val sepPing: TensorBuffer
    private val sepPong: TensorBuffer
    private val sepInIter0: List<TensorBuffer>
    private val sepInEven: List<TensorBuffer>
    private val sepInOdd: List<TensorBuffer>
    private val sepOutEven: List<TensorBuffer>
    private val sepOutOdd: List<TensorBuffer>
    private val decIn: List<TensorBuffer>
    private val decOut: List<TensorBuffer>

    private val specRI = FloatArray(2 * MusicRemover.N_FREQ * MusicRemover.N_FRAMES)
    private val musicScratch = FloatArray(MusicRemover.CHUNK_SAMPLES)

    val acceleratorLabel: String

    init {
        val candidates = listOf(
            "LiteRT (NPU+GPU+CPU)" to arrayOf(Accelerator.NPU, Accelerator.GPU, Accelerator.CPU),
            "LiteRT (GPU+CPU)" to arrayOf(Accelerator.GPU, Accelerator.CPU),
            "LiteRT (CPU XNNPACK)" to arrayOf(Accelerator.CPU),
        )
        var chosenLabel = "LiteRT (CPU XNNPACK)"
        var encModel: CompiledModel? = null
        var sepModel: CompiledModel? = null
        var decModel: CompiledModel? = null
        var lastError: Throwable? = null

        for ((label, accelerators) in candidates) {
            val created = mutableListOf<CompiledModel>()
            try {
                val e = open(context, MODELS[0], accelerators).also(created::add).also { MusicRemoverDebug.created("model") }
                MusicRemoverDebug.fail("model-2")
                val s = open(context, MODELS[1], accelerators).also(created::add).also { MusicRemoverDebug.created("model") }
                val d = open(context, MODELS[2], accelerators).also(created::add).also { MusicRemoverDebug.created("model") }
                encModel = e
                sepModel = s
                decModel = d
                chosenLabel = label
                break
            } catch (t: Throwable) {
                // This candidate's models go before the next is tried (N2).
                created.asReversed().forEach {
                    runCatching { it.close() }
                    MusicRemoverDebug.closed("model")
                }
                lastError = t
                Log.w("HaynMusicRemover", "LiteRT init with $label failed, trying next: ${t.message}")
            }
        }
        if (encModel == null || sepModel == null || decModel == null) {
            throw IllegalStateException("Failed to load LiteRT models: ${lastError?.message}", lastError)
        }
        enc = encModel
        sep = sepModel
        dec = decModel
        acceleratorLabel = chosenLabel

        // Buffers are owned as each list arrives. A failure closes them in
        // reverse, then the models: no partial engine is kept (N2). The
        // aliases below (ping, pong, flags) are entries of these lists, so
        // each buffer is closed once.
        val owned = mutableListOf<AutoCloseable>()
        fun <T : AutoCloseable> own(list: List<T>): List<T> = list.also {
            owned.addAll(it)
            MusicRemoverDebug.created("buffer", it.size)
        }
        try {
            encIn = own(enc.createInputBuffers())
            encOut = own(enc.createOutputBuffers())
            sepIn = own(sep.createInputBuffers())
            sepInAlt = own(sep.createInputBuffers())
            sepOut = own(sep.createOutputBuffers())
            decIn = own(dec.createInputBuffers())
            decOut = own(dec.createOutputBuffers())
            MusicRemoverDebug.fail("buffer-last")
            sepIn[2].writeFloat(floatArrayOf(1.0f))
            sepInAlt[2].writeFloat(floatArrayOf(0.0f))
        } catch (t: Throwable) {
            owned.asReversed().forEach {
                runCatching { it.close() }
                MusicRemoverDebug.closed("buffer")
            }
            listOf(dec, sep, enc).forEach {
                runCatching { it.close() }
                MusicRemoverDebug.closed("model")
            }
            throw t
        }

        val flagFirstBuf = sepIn[2]
        val flagNextBuf = sepInAlt[2]
        sepPing = sepIn[0]
        sepPong = sepOut[0]
        sepInIter0 = listOf(sepPing, sepIn[1], flagFirstBuf)
        sepInEven = listOf(sepPing, sepIn[1], flagNextBuf)
        sepInOdd = listOf(sepPong, sepIn[1], flagNextBuf)
        sepOutEven = listOf(sepPong)
        sepOutOdd = listOf(sepPing)
    }

    companion object {
        val MODELS = listOf("tiger_enc_T256", "tiger_sep_step_T256", "tiger_dec_T256")

        fun open(context: Context, name: String, accelerators: Array<Accelerator>): CompiledModel {
            val options = CompiledModel.Options(*accelerators)
            if (accelerators.contains(Accelerator.GPU)) {
                options.gpuOptions = CompiledModel.GpuOptions(
                    precision = CompiledModel.GpuOptions.Precision.FP16,
                    serializationDir = gpuCacheDir(context).absolutePath,
                    modelCacheKey = name,
                    serializeProgramCache = true,
                )
            }
            return CompiledModel.create(context.assets, "models/tiger_dnr/$name.tflite", options)
        }
    }

    fun removeMusicChunk(chunk: FloatArray, strength: Float): FloatArray {
        stft.stft(chunk, specRI)

        encIn[0].writeFloat(specRI)
        enc.run(encIn, encOut)
        val x0 = encOut[0].readFloat()

        sepPing.writeFloat(x0)
        sepIn[1].writeFloat(x0)
        sep.run(sepInIter0, sepOutEven)
        sep.run(sepInOdd, sepOutOdd)
        sep.run(sepInEven, sepOutEven)
        sep.run(sepInOdd, sepOutOdd)
        sep.run(sepInEven, sepOutEven)
        sep.run(sepInOdd, sepOutOdd)
        sep.run(sepInEven, sepOutEven)
        sep.run(sepInOdd, sepOutOdd)

        decIn[0].writeFloat(sepPing.readFloat())
        dec.run(decIn, decOut)
        val maskRI = decOut[0].readFloat()

        stft.applyMaskAndIstft(specRI, maskRI, musicScratch)
        val clean = FloatArray(MusicRemover.CHUNK_SAMPLES)
        for (i in 0 until MusicRemover.CHUNK_SAMPLES) {
            clean[i] = chunk[i] - strength * musicScratch[i]
        }
        return clean
    }
}

/// Exact radix-2 Cooley-Tukey STFT/iSTFT matching PyTorch `torch.stft(..., n_fft=2048, hop_length=512, center=True)`.
private class TigerKotlinStft {
    private val n = MusicRemover.N_FFT
    private val half = MusicRemover.HALF_FFT
    private val nFreq = MusicRemover.N_FREQ
    private val hop = MusicRemover.STFT_HOP
    private val nFrames = MusicRemover.N_FRAMES
    private val chunkSamples = MusicRemover.CHUNK_SAMPLES
    private val paddedLen = chunkSamples + n

    private val hann = FloatArray(n) { i -> (0.5 * (1.0 - cos(2.0 * PI * i / n))).toFloat() }
    private val bitRev = IntArray(n)
    private val cosTable = FloatArray(half) { i -> cos(-2.0 * PI * i / n).toFloat() }
    private val sinTable = FloatArray(half) { i -> sin(-2.0 * PI * i / n).toFloat() }
    private val istftWinSq = FloatArray(paddedLen)

    private val padded = FloatArray(paddedLen)
    private val fftRe = FloatArray(n)
    private val fftIm = FloatArray(n)
    private val istftAcc = FloatArray(paddedLen)

    init {
        val bits = 11 // log2(2048)
        for (i in 0 until n) {
            var x = i
            var r = 0
            for (b in 0 until bits) {
                r = (r shl 1) or (x and 1)
                x = x ushr 1
            }
            bitRev[i] = r
        }
        for (t in 0 until nFrames) {
            val base = t * hop
            for (i in 0 until n) {
                val w = hann[i]
                istftWinSq[base + i] += w * w
            }
        }
    }

    private fun fftInPlace(re: FloatArray, im: FloatArray, inverse: Boolean) {
        for (i in 0 until n) {
            val j = bitRev[i]
            if (j > i) {
                val tr = re[i]; re[i] = re[j]; re[j] = tr
                val ti = im[i]; im[i] = im[j]; im[j] = ti
            }
        }
        var len = 2
        while (len <= n) {
            val halfLen = len ushr 1
            val step = n / len
            var i = 0
            while (i < n) {
                var k = 0
                for (j in 0 until halfLen) {
                    val wr = cosTable[k]
                    val wi = if (inverse) -sinTable[k] else sinTable[k]
                    val u = i + j
                    val v = u + halfLen
                    val vr = re[v] * wr - im[v] * wi
                    val vi = re[v] * wi + im[v] * wr
                    re[v] = re[u] - vr
                    im[v] = im[u] - vi
                    re[u] += vr
                    im[u] += vi
                    k += step
                }
                i += len
            }
            len = len shl 1
        }
        if (inverse) {
            val invN = 1.0f / n
            for (i in 0 until n) {
                re[i] *= invN
                im[i] *= invN
            }
        }
    }

    fun stft(chunk: FloatArray, specRI: FloatArray) {
        for (i in 0 until half) padded[i] = chunk[half - i]
        System.arraycopy(chunk, 0, padded, half, chunkSamples)
        for (i in 0 until half) padded[half + chunkSamples + i] = chunk[chunkSamples - 2 - i]

        val planeStride = nFreq * nFrames
        for (t in 0 until nFrames) {
            val offset = t * hop
            for (i in 0 until n) {
                fftRe[i] = padded[offset + i] * hann[i]
                fftIm[i] = 0f
            }
            fftInPlace(fftRe, fftIm, inverse = false)
            for (k in 0 until nFreq) {
                val idx = k * nFrames + t
                specRI[idx] = fftRe[k]
                specRI[planeStride + idx] = fftIm[k]
            }
        }
    }

    fun applyMaskAndIstft(specRI: FloatArray, maskRI: FloatArray, out: FloatArray) {
        java.util.Arrays.fill(istftAcc, 0f)
        val planeStride = nFreq * nFrames
        for (t in 0 until nFrames) {
            for (k in 0 until nFreq) {
                val idx = k * nFrames + t
                val sr = specRI[idx]
                val si = specRI[planeStride + idx]
                val mr = maskRI[idx]
                val mi = maskRI[planeStride + idx]
                fftRe[k] = sr * mr - si * mi
                fftIm[k] = sr * mi + si * mr
            }
            // Hermitian conjugate symmetry for bins n/2+1 .. n-1
            for (k in 1 until half) {
                fftRe[n - k] = fftRe[k]
                fftIm[n - k] = -fftIm[k]
            }
            fftIm[0] = 0f
            fftIm[half] = 0f
            fftInPlace(fftRe, fftIm, inverse = true)

            val offset = t * hop
            for (i in 0 until n) {
                istftAcc[offset + i] += fftRe[i] * hann[i]
            }
        }
        for (i in 0 until chunkSamples) {
            out[i] = istftAcc[half + i] / max(istftWinSq[half + i], 1e-8f)
        }
    }
}

/// Streaming 4-point Catmull-Rom cubic resampler for arbitrary source sample rates -> 44.1 kHz.
private class StreamingCubicResampler(srcRate: Int, private val dstRate: Int) {
    private var ratio: Double = srcRate.toDouble() / dstRate.toDouble()
    private var phase: Double = 0.0
    private var hist = FloatArray(4)
    private var initialized = false

    fun updateSourceRate(newRate: Int) {
        if (newRate > 0) ratio = newRate.toDouble() / dstRate.toDouble()
    }

    fun process(input: FloatArray, count: Int): FloatArray {
        if (count <= 0) return FloatArray(0)
        val combined = FloatArray(4 + count)
        if (!initialized) {
            val s0 = input[0]
            hist[0] = s0; hist[1] = s0; hist[2] = s0; hist[3] = s0
            initialized = true
        }
        System.arraycopy(hist, 0, combined, 0, 4)
        System.arraycopy(input, 0, combined, 4, count)

        val maxOut = ((count / ratio) + 4).toInt().coerceAtLeast(1)
        val out = FloatArray(maxOut)
        var outLen = 0
        val limit = count.toDouble()
        while (phase < limit) {
            val idx = phase.toInt()
            val t = (phase - idx).toFloat()
            val y0 = combined[idx + 1]
            val y1 = combined[idx + 2]
            val y2 = combined[idx + 3]
            val y3 = combined[min(idx + 4, combined.size - 1)]
            val c0 = y1
            val c1 = 0.5f * (y2 - y0)
            val c2 = y0 - 2.5f * y1 + 2.0f * y2 - 0.5f * y3
            val c3 = 0.5f * (y3 - y0) + 1.5f * (y1 - y2)
            out[outLen++] = ((c3 * t + c2) * t + c1) * t + c0
            phase += ratio
        }
        phase -= limit
        for (i in 0 until 4) {
            hist[i] = combined[combined.size - 4 + i]
        }
        return if (outLen == out.size) out else out.copyOf(outLen)
    }
}

/// Streaming Mono 44.1 kHz 16-bit PCM (.wav) writer so FFmpeg owns the single AAC encode
/// and writes proper MP4 edit-list (elst) priming metadata without 46ms offset.
private class StreamingWavWriter(
    private val outputPath: String,
    sampleRate: Int,
) {
    private val out = BufferedOutputStream(FileOutputStream(outputPath), 65_536)
    private var pcmScratch = ByteArray(131_072)
    private var finished = false
    private var closed = false
    var totalSamplesWritten: Long = 0
        private set

    init {
        val byteRate = sampleRate * 2
        val header = byteArrayOf(
            'R'.code.toByte(), 'I'.code.toByte(), 'F'.code.toByte(), 'F'.code.toByte(),
            0, 0, 0, 0,
            'W'.code.toByte(), 'A'.code.toByte(), 'V'.code.toByte(), 'E'.code.toByte(),
            'f'.code.toByte(), 'm'.code.toByte(), 't'.code.toByte(), ' '.code.toByte(),
            16, 0, 0, 0,
            1, 0, // PCM
            1, 0, // Mono
            (sampleRate and 0xFF).toByte(),
            ((sampleRate ushr 8) and 0xFF).toByte(),
            ((sampleRate ushr 16) and 0xFF).toByte(),
            ((sampleRate ushr 24) and 0xFF).toByte(),
            (byteRate and 0xFF).toByte(),
            ((byteRate ushr 8) and 0xFF).toByte(),
            ((byteRate ushr 16) and 0xFF).toByte(),
            ((byteRate ushr 24) and 0xFF).toByte(),
            2, 0, // blockAlign
            16, 0, // bitsPerSample
            'd'.code.toByte(), 'a'.code.toByte(), 't'.code.toByte(), 'a'.code.toByte(),
            0, 0, 0, 0,
        )
        // The stream is open: a header that fails to write closes it (N2).
        MusicRemoverDebug.created("wav")
        try {
            MusicRemoverDebug.fail("writer")
            out.write(header)
        } catch (t: Throwable) {
            runCatching { out.close() }
            MusicRemoverDebug.closed("wav")
            throw t
        }
    }

    fun writeFloatSamples(samples: FloatArray, count: Int) {
        if (count <= 0 || finished) return
        val bytesNeeded = count * 2
        if (pcmScratch.size < bytesNeeded) pcmScratch = ByteArray(bytesNeeded)
        for (i in 0 until count) {
            val s = (samples[i].coerceIn(-1f, 1f) * 32767f).toInt()
            pcmScratch[i * 2] = (s and 0xFF).toByte()
            pcmScratch[i * 2 + 1] = ((s ushr 8) and 0xFF).toByte()
        }
        out.write(pcmScratch, 0, bytesNeeded)
        totalSamplesWritten += count.toLong()
    }

    fun finish() {
        if (finished) return
        finished = true
        closed = true
        try {
            out.flush()
        } finally {
            out.close()
            MusicRemoverDebug.closed("wav")
        }
        val dataBytes = totalSamplesWritten * 2L
        val riffSize = 36L + dataBytes
        RandomAccessFile(outputPath, "rw").use { raf ->
            fun writeIntLe(offset: Long, v: Long) {
                raf.seek(offset)
                raf.write(
                    byteArrayOf(
                        (v and 0xFF).toByte(),
                        ((v ushr 8) and 0xFF).toByte(),
                        ((v ushr 16) and 0xFF).toByte(),
                        ((v ushr 24) and 0xFF).toByte(),
                    ),
                )
            }
            writeIntLe(4L, riffSize)
            writeIntLe(40L, dataBytes)
        }
    }

    fun release() {
        if (!closed) {
            closed = true
            runCatching { out.close() }
            MusicRemoverDebug.closed("wav")
        }
    }
}
