package app.naqaa.hayn

import android.content.Context
import android.opengl.GLES20
import android.util.Log
import androidx.media3.common.VideoFrameProcessingException
import androidx.media3.common.util.GlUtil
import androidx.media3.common.util.Size
import androidx.media3.effect.BaseGlShaderProgram
import com.google.ai.edge.litert.Accelerator
import com.google.ai.edge.litert.CompiledModel
import com.google.ai.edge.litert.TensorBuffer
import org.tensorflow.lite.Interpreter
import java.io.FileInputStream
import java.nio.channels.FileChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import kotlin.math.roundToInt

/** QuickSRNet-Small ×2 on one upright SDR frame at a time. */
internal class QuickSRNetVideo(
    private val context: Context,
    private val width: Int,
    private val height: Int,
) : BaseGlShaderProgram(false, 1) {
    companion object {
        private const val MODEL = "models/quicksrnet_x2.tflite"
        private const val SIDE = 512
        private const val HALO = 4
        private const val STEP = SIDE - 2 * HALO
    }

    // LiteRT's GPU context is independent of the Media3 effect's GL context.
    private val worker = Executors.newSingleThreadExecutor()
    private var engine: Model? = null
    private var producedTile = false
    private val values = FloatArray(SIDE * SIDE * 3)
    private var inputFbo = 0
    private lateinit var source: ByteBuffer
    private lateinit var result: ByteBuffer

    override fun configure(inputWidth: Int, inputHeight: Int): Size {
        check(inputWidth == width && inputHeight == height)
        source = rgba(width, height)
        result = rgba(width * 2, height * 2)
        return Size(width * 2, height * 2)
    }

    private fun rgba(w: Int, h: Int): ByteBuffer =
        ByteBuffer.allocateDirect(w * h * 4).order(ByteOrder.LITTLE_ENDIAN)

    override fun drawFrame(inputTexId: Int, presentationTimeUs: Long) {
        try {
            val outputFbo = IntArray(1)
            GLES20.glGetIntegerv(GLES20.GL_FRAMEBUFFER_BINDING, outputFbo, 0)
            val attachment = IntArray(1)
            try {
                GLES20.glGetFramebufferAttachmentParameteriv(
                    GLES20.GL_FRAMEBUFFER, GLES20.GL_COLOR_ATTACHMENT0,
                    GLES20.GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, attachment, 0,
                )
                if (inputFbo == 0) inputFbo = GlUtil.createFboForTexture(inputTexId)
                GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, inputFbo)
                GLES20.glFramebufferTexture2D(
                    GLES20.GL_FRAMEBUFFER, GLES20.GL_COLOR_ATTACHMENT0,
                    GLES20.GL_TEXTURE_2D, inputTexId, 0,
                )
                source.rewind()
                GLES20.glReadPixels(0, 0, width, height, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, source)
                GlUtil.checkGlError()
            } finally {
                GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, outputFbo[0])
            }
            check(attachment[0] != 0)
            worker.submit { render() }.get()
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, attachment[0])
            result.rewind()
            GLES20.glTexSubImage2D(
                GLES20.GL_TEXTURE_2D, 0, 0, 0, width * 2, height * 2,
                GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, result,
            )
            GlUtil.checkGlError()
        } catch (error: Exception) {
            throw VideoFrameProcessingException(error, presentationTimeUs)
        }
    }

    private fun render() {
        val pixels = source.asIntBuffer()
        result.rewind()
        val output = result.asIntBuffer()
        val outputWidth = width * 2
        val outputHeight = height * 2
        for (y in 0 until height step STEP) {
            val tileY = (y - HALO).coerceIn(0, maxOf(0, height - SIDE))
            for (x in 0 until width step STEP) {
                val tileX = (x - HALO).coerceIn(0, maxOf(0, width - SIDE))
                val rows = minOf(SIDE, height - tileY)
                val columns = minOf(SIDE, width - tileX)
                if (rows != SIDE || columns != SIDE) values.fill(0f)
                for (row in 0 until rows) {
                    // GL textures start at the bottom. The model starts at the top.
                    val index = (height - 1 - tileY - row) * width + tileX
                    for (column in 0 until columns) {
                        val rgba = pixels[index + column]
                        val i = (row * SIDE + column) * 3
                        values[i] = (rgba and 255) / 255f
                        values[i + 1] = ((rgba ushr 8) and 255) / 255f
                        values[i + 2] = ((rgba ushr 16) and 255) / 255f
                    }
                }
                val scaled = predict()
                for (row in 0 until 2 * minOf(STEP, height - y)) {
                    val index = (outputHeight - 1 - 2 * y - row) * outputWidth + 2 * x
                    val tileRow = (y - tileY + row / 2) * SIDE + x - tileX
                    for (column in 0 until 2 * minOf(STEP, width - x)) {
                        val phase = (row % 2) * 2 + column % 2
                        val i = (tileRow + column / 2) * 12 + phase
                        output.put(index + column, 0xff000000.toInt() or
                            byte(scaled[i]) or (byte(scaled[i + 4]) shl 8) or (byte(scaled[i + 8]) shl 16))
                    }
                }
            }
        }
    }

    private fun byte(value: Float) = (value.coerceIn(0f, 1f) * 255f).roundToInt()

    private fun predict(): FloatArray {
        val output = try {
            val current = engine ?: GpuModel(context).also { engine = it }
            current.run(values)
        } catch (error: Exception) {
            if (producedTile) throw error
            engine?.close()
            Log.i("HaynQuickSRNet", "Using LiteRT CPU FP32: ${error.javaClass.simpleName}")
            CpuModel(context).also { engine = it }.run(values)
        }
        producedTile = true
        check(output.size == 4 * SIDE * SIDE * 3)
        return output
    }

    override fun release() {
        try {
            worker.submit { engine?.close() }.get()
        } finally {
            worker.shutdown()
            if (inputFbo != 0) GLES20.glDeleteFramebuffers(1, intArrayOf(inputFbo), 0)
            super.release()
        }
    }

    private interface Model : AutoCloseable {
        fun run(values: FloatArray): FloatArray
    }

    private class CpuModel(context: Context) : Model {
        private val model = context.assets.openFd(MODEL).use { asset ->
            val bytes = FileInputStream(asset.fileDescriptor).use { file ->
                file.channel.map(FileChannel.MapMode.READ_ONLY, asset.startOffset, asset.length)
            }
            // LiteRT 2.3.2 XNNPACK can execute an SME instruction while
            // preparing this graph on a CPU without SME (see VID-19).
            Interpreter(bytes, Interpreter.Options().setUseXNNPACK(false).setNumThreads(4))
        }
        private val input = ByteBuffer.allocateDirect(SIDE * SIDE * 3 * 4).order(ByteOrder.nativeOrder())
        private val output = ByteBuffer.allocateDirect(SIDE * SIDE * 12 * 4).order(ByteOrder.nativeOrder())
        private val result = FloatArray(SIDE * SIDE * 12)

        override fun run(values: FloatArray): FloatArray {
            input.asFloatBuffer().put(values)
            model.run(input, output)
            output.rewind()
            output.asFloatBuffer().get(result)
            return result
        }

        override fun close() = model.close()
    }

    private class GpuModel(context: Context) : Model {
        private val model: CompiledModel
        private var inputs = emptyList<TensorBuffer>()
        private var outputs = emptyList<TensorBuffer>()

        init {
            val options = CompiledModel.Options(Accelerator.GPU)
            options.gpuOptions = CompiledModel.GpuOptions(
                precision = CompiledModel.GpuOptions.Precision.FP32,
            )
            model = CompiledModel.create(context.assets, MODEL, options)
            try {
                inputs = model.createInputBuffers()
                outputs = model.createOutputBuffers()
            } catch (error: Exception) {
                close()
                throw error
            }
        }

        override fun run(values: FloatArray): FloatArray {
            inputs.single().writeFloat(values)
            model.run(inputs, outputs)
            return outputs.single().readFloat()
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
}
