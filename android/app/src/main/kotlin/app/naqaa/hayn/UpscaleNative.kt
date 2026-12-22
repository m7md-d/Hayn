package app.naqaa.hayn

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.google.ai.edge.litert.Accelerator
import com.google.ai.edge.litert.CompiledModel
import com.google.ai.edge.litert.Environment
import com.google.ai.edge.litert.LiteRtException
import com.google.ai.edge.litert.TensorBuffer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.Locale
import java.util.concurrent.Executors
import kotlin.math.roundToInt

/**
 * Fallin Soft ×2 on LiteRT, one fixed tile at a time
 * (docs/28). DarkLib cuts the image into 608×608 RGB tiles with context and
 * joins the 1216×1216 results. The model stays loaded for one image and is
 * released after it. The shipped NPU model is already compiled for its SoC.
 */
internal class UpscaleNative(private val context: Context) {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var engine: Engine? = null
    private var npuDisabled = false
    private var prepared = false
    private val npuAsset by lazy { compatibleNpuAsset() }
    private val planes = FloatArray(3 * SIDE * SIDE)

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "hayn/upscale").setMethodCallHandler { call, result ->
            when (call.method) {
                "run" -> {
                    val tile = call.arguments as? ByteArray
                    if (tile == null) {
                        result.error("engine", "no tile", null)
                        return@setMethodCallHandler
                    }
                    worker.execute {
                        try {
                            val out = run(tile)
                            main.post { result.success(out) }
                        } catch (t: Throwable) {
                            Log.e(TAG, "upscale tile failed: ${t.javaClass.simpleName}: ${t.message}")
                            main.post { result.error("engine", "${t.javaClass.simpleName}: ${t.message}", null) }
                        }
                    }
                }
                "release" -> worker.execute {
                    release()
                    main.post { result.success(null) }
                }
                else -> result.notImplemented()
            }
        }
    }

    fun dispose() {
        worker.execute { release() }
        worker.shutdown()
    }

    fun prepare() {
        worker.execute {
            if (prepared) return@execute
            prepared = true
            if (engine != null) return@execute
            // Warm the dispatcher after Flutter's first frame. Do not retain NPU memory
            // while the user is browsing the library.
            val npu = openNpu()
            if (npu != null) {
                npu.use { Log.i(TAG, "Fallin Soft NPU ready") }
            } else {
                ModelPreparation.start(context, ModelPreparation.UPSCALE)
            }
        }
    }

    private fun release() {
        val loaded = engine
        engine = null
        loaded?.close()
    }

    private fun compatibleNpuAsset(): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null
        val soc = Build.SOC_MODEL.lowercase(Locale.ROOT)
        if (!SOC_NAME.matches(soc)) return null
        val name = "fallin_x2_608_${soc}_o1.tflite"
        return try {
            if (context.assets.list(AOT_MODELS)?.contains(name) == true) "$AOT_MODELS/$name" else null
        } catch (error: IOException) {
            disableNpu(error)
            null
        }
    }

    private fun openNpu(): Engine? {
        val asset = npuAsset ?: return null
        if (npuDisabled) return null
        return try {
            val directory = context.applicationInfo.nativeLibraryDir
            check(File(directory, "libLiteRtDispatch_Qualcomm.so").isFile) { "Qualcomm dispatcher missing" }
            val environment = Environment.create(context, mapOf(
                Environment.Option.DispatchLibraryDir to directory,
            ), false)
            val model = try {
                check(Accelerator.NPU in environment.getAvailableAccelerators()) { "NPU accelerator unavailable" }
                val options = CompiledModel.Options(Accelerator.NPU)
                options.qualcommOptions = CompiledModel.QualcommOptions(
                    htpPerformanceMode = CompiledModel.QualcommOptions.HtpPerformanceMode.BURST,
                )
                CompiledModel.create(context.assets, asset, options, environment)
            } catch (error: Throwable) {
                environment.close()
                throw error
            }
            Engine(model, environment)
        } catch (error: LiteRtException) {
            disableNpu(error)
            null
        } catch (error: IllegalStateException) {
            disableNpu(error)
            null
        } catch (error: LinkageError) {
            disableNpu(error)
            null
        }
    }

    private fun disableNpu(error: Throwable) {
        npuDisabled = true
        Log.w(TAG, "Fallin Soft NPU disabled for this session: ${error.javaClass.simpleName}: ${error.message}")
    }

    private fun openGpu(): Engine {
        val options = CompiledModel.Options(Accelerator.GPU)
        options.gpuOptions = CompiledModel.GpuOptions(
            precision = CompiledModel.GpuOptions.Precision.FP16,
            serializationDir = gpuCacheDir(context).absolutePath,
            modelCacheKey = "fallin_x2_608",
            serializeProgramCache = true,
        )
        return withGpuCache(context, ModelPreparation.UPSCALE) {
            Engine(CompiledModel.create(context.assets, MODEL, options))
        }
    }

    /** Called in [ModelPreparation]'s process. */
    fun fillGpuCache() = openGpu().close()

    /** 608×608 RGB (8-bit, row-major) in, 1216×1216 RGB out. */
    private fun run(tile: ByteArray): ByteArray {
        val n = SIDE * SIDE
        require(tile.size == n * 3) { "tile of ${tile.size} bytes" }
        for (i in 0 until n) {
            planes[i] = (tile[i * 3].toInt() and 0xFF) / 255f
            planes[n + i] = (tile[i * 3 + 1].toInt() and 0xFF) / 255f
            planes[2 * n + i] = (tile[i * 3 + 2].toInt() and 0xFF) / 255f
        }
        val m = 4 * n
        val loaded = engine ?: (openNpu() ?: openGpu()).also { engine = it }
        val y = try {
            loaded.run(planes, 3 * m)
        } catch (error: LiteRtException) {
            if (!loaded.isNpu) throw error
            disableNpu(error)
            release()
            // Retrying before the first output keeps one backend for the whole image.
            if (loaded.producedTile) throw error
            openGpu().also { engine = it }.run(planes, 3 * m)
        }
        val rgb = ByteArray(m * 3)
        for (i in 0 until m) {
            rgb[i * 3] = toByte(y[i])
            rgb[i * 3 + 1] = toByte(y[m + i])
            rgb[i * 3 + 2] = toByte(y[2 * m + i])
        }
        return rgb
    }

    private fun toByte(value: Float): Byte = (value * 255f).roundToInt().coerceIn(0, 255).toByte()

    private class Engine(
        private val model: CompiledModel,
        private val environment: Environment? = null,
    ) : AutoCloseable {
        private var inputs: List<TensorBuffer> = emptyList()
        private var outputs: List<TensorBuffer> = emptyList()
        val isNpu: Boolean get() = environment != null
        var producedTile = false
            private set

        init {
            try {
                inputs = model.createInputBuffers()
                outputs = model.createOutputBuffers()
            } catch (error: Throwable) {
                close()
                throw error
            }
        }

        fun run(planes: FloatArray, expectedValues: Int): FloatArray {
            inputs.single().writeFloat(planes)
            model.run(inputs, outputs)
            val output = outputs.single().readFloat()
            check(output.size == expectedValues) { "output of ${output.size} values" }
            if (!producedTile) Log.i(TAG, "Fallin Soft tile backend=${if (isNpu) "qnn_npu" else "litert_gpu"}")
            producedTile = true
            return output
        }

        override fun close() {
            try {
                inputs.forEach { it.close() }
                outputs.forEach { it.close() }
            } finally {
                try {
                    model.close()
                } finally {
                    environment?.close()
                }
            }
        }
    }

    private companion object {
        const val TAG = "HaynUpscale"
        const val SIDE = 608
        const val MODEL = "models/fallin/fallin_x2_608.tflite"
        const val AOT_MODELS = "models/fallin/aot"
        val SOC_NAME = Regex("[a-z0-9]+")
    }
}
