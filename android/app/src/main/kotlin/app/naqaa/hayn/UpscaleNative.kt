package app.naqaa.hayn

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.google.ai.edge.litert.Accelerator
import com.google.ai.edge.litert.CompiledModel
import com.google.ai.edge.litert.TensorBuffer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * Fallin Soft ×2 on LiteRT, one fixed tile at a time
 * (docs/28). DarkLib cuts the image into 608×608 RGB tiles with context and
 * joins the 1216×1216 results. The model stays loaded for one image and is
 * released after it.
 */
internal class UpscaleNative(private val context: Context) {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var engine: Engine? = null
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

    private fun release() {
        val loaded = engine
        engine = null
        loaded?.close()
    }

    /** Called in [ModelPreparation]'s process. */
    fun fillGpuCache() = open(context).close()

    /** 608×608 RGB (8-bit, row-major) in, 1216×1216 RGB out. */
    private fun run(tile: ByteArray): ByteArray {
        val n = SIDE * SIDE
        require(tile.size == n * 3) { "tile of ${tile.size} bytes" }
        check(UpscalePixels.toPlanes(tile, planes))
        val m = 4 * n
        val loaded = engine ?: open(context).also { engine = it }
        val y = loaded.run(planes, 3 * m)
        val rgb = ByteArray(m * 3)
        check(UpscalePixels.fromPlanes(y, rgb))
        return rgb
    }

    /** Also the video upscale's, when the user chose this model for it. */
    class Engine(private val model: CompiledModel) : AutoCloseable {
        private var inputs: List<TensorBuffer> = emptyList()
        private var outputs: List<TensorBuffer> = emptyList()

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
            return output
        }

        override fun close() {
            try {
                inputs.forEach { it.close() }
                outputs.forEach { it.close() }
            } finally {
                model.close()
            }
        }
    }

    companion object {
        private const val TAG = "HaynUpscale"
        const val SIDE = 608
        private const val MODEL = "models/fallin/fallin_x2_608.tflite"

        fun open(context: Context): Engine {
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
    }
}
