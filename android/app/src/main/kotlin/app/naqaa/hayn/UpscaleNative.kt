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
import java.io.File
import java.util.concurrent.Executors
import kotlin.math.roundToInt

/**
 * Fallin Soft ×2 on the LiteRT GPU delegate, one fixed tile at a time
 * (docs/28). DarkLib cuts the image into 608×608 RGB tiles with context and
 * joins the 1216×1216 results. The model stays loaded for one image and is
 * released after it; the compiled GPU program is cached between images.
 */
internal class UpscaleNative(private val context: Context) {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var model: CompiledModel? = null
    private var inputs: List<TensorBuffer> = emptyList()
    private var outputs: List<TensorBuffer> = emptyList()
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
        inputs.forEach { it.close() }
        outputs.forEach { it.close() }
        model?.close()
        inputs = emptyList()
        outputs = emptyList()
        model = null
    }

    private fun loaded(): CompiledModel {
        model?.let { return it }
        val options = CompiledModel.Options(Accelerator.GPU)
        options.gpuOptions = CompiledModel.GpuOptions(
            precision = CompiledModel.GpuOptions.Precision.FP16,
            serializationDir = File(context.cacheDir, "litert_gpu_cache").apply { mkdirs() }.absolutePath,
            modelCacheKey = "fallin_x2_608",
            serializeProgramCache = true,
        )
        val created = CompiledModel.create(context.assets, MODEL, options)
        model = created
        inputs = created.createInputBuffers()
        outputs = created.createOutputBuffers()
        return created
    }

    /** 608×608 RGB (8-bit, row-major) in, 1216×1216 RGB out. */
    private fun run(tile: ByteArray): ByteArray {
        val n = SIDE * SIDE
        require(tile.size == n * 3) { "tile of ${tile.size} bytes" }
        val model = loaded()
        for (i in 0 until n) {
            planes[i] = (tile[i * 3].toInt() and 0xFF) / 255f
            planes[n + i] = (tile[i * 3 + 1].toInt() and 0xFF) / 255f
            planes[2 * n + i] = (tile[i * 3 + 2].toInt() and 0xFF) / 255f
        }
        inputs[0].writeFloat(planes)
        model.run(inputs, outputs)
        val y = outputs[0].readFloat()
        val m = 4 * n
        check(y.size == 3 * m) { "output of ${y.size} values" }
        val rgb = ByteArray(m * 3)
        for (i in 0 until m) {
            rgb[i * 3] = toByte(y[i])
            rgb[i * 3 + 1] = toByte(y[m + i])
            rgb[i * 3 + 2] = toByte(y[2 * m + i])
        }
        return rgb
    }

    private fun toByte(value: Float): Byte = (value * 255f).roundToInt().coerceIn(0, 255).toByte()

    private companion object {
        const val TAG = "HaynUpscale"
        const val SIDE = 608
        const val MODEL = "models/fallin/fallin_x2_608.tflite"
    }
}
