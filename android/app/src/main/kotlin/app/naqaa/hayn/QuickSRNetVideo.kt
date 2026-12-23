package app.naqaa.hayn

import android.content.Context
import android.opengl.GLES20
import android.opengl.GLES30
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

/**
 * QuickSRNet-Small ×2 on one upright SDR frame at a time, or with [photoModel]
 * the photos' Fallin Soft ×2 (VID-59).
 */
internal class QuickSRNetVideo(
    private val context: Context,
    private val width: Int,
    private val height: Int,
    private val photoModel: Boolean,
) : BaseGlShaderProgram(false, 1) {
    companion object {
        private const val MODEL = "models/quicksrnet_x2.tflite"
        private const val SIDE = 512
        private const val HALO = 4
        private const val PHOTO_HALO = 48
    }

    // LiteRT's GPU context is independent of the Media3 effect's GL context.
    private val worker = Executors.newSingleThreadExecutor()
    private var engine: Model? = null
    private var producedTile = false
    private val side = if (photoModel) UpscaleNative.SIDE else SIDE
    private val halo = if (photoModel) PHOTO_HALO else HALO
    private val values = FloatArray(side * side * 3)
    private var inputFbo = 0
    private var byteFbo = 0
    private var byteTexture = 0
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
                readAsBytes()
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

    /**
     * Media3 tone-maps an HDR frame into a half-float texture, already SDR,
     * which cannot be read as bytes: read an 8-bit copy of it (VID-57).
     */
    private fun readAsBytes() {
        val type = IntArray(1)
        GLES20.glGetIntegerv(GLES20.GL_IMPLEMENTATION_COLOR_READ_TYPE, type, 0)
        if (type[0] == GLES20.GL_UNSIGNED_BYTE) return
        if (byteFbo == 0) {
            byteTexture = GlUtil.createTexture(width, height, false)
            byteFbo = GlUtil.createFboForTexture(byteTexture)
        }
        GLES30.glBindFramebuffer(GLES30.GL_READ_FRAMEBUFFER, inputFbo)
        GLES30.glBindFramebuffer(GLES30.GL_DRAW_FRAMEBUFFER, byteFbo)
        GLES30.glBlitFramebuffer(
            0, 0, width, height, 0, 0, width, height,
            GLES30.GL_COLOR_BUFFER_BIT, GLES30.GL_NEAREST,
        )
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, byteFbo)
    }

    private fun render() {
        var y = 0
        while (y < height) {
            val tileY = (y - halo).coerceIn(0, maxOf(0, height - side))
            val rows = owned(y, tileY, height)
            var x = 0
            while (x < width) {
                val tileX = (x - halo).coerceIn(0, maxOf(0, width - side))
                val columns = owned(x, tileX, width)
                val tile = intArrayOf(side, tileX, tileY, x, y, columns, rows)
                if (photoModel) {
                    check(UpscalePixels.readPlanes(source, width, height, tile, values))
                    check(UpscalePixels.writePlanes(predict(), width, height, tile, result))
                } else {
                    check(UpscalePixels.readTile(source, width, height, tile, values))
                    check(UpscalePixels.writeTile(predict(), width, height, tile, result))
                }
                x += columns
            }
            y += rows
        }
    }

    /** What a tile starting to own at [at] owns: up to the frame's edge, or short of its window's by the halo. */
    private fun owned(at: Int, window: Int, size: Int): Int =
        if (window + side >= size) size - at else window + side - halo - at

    private fun predict(): FloatArray {
        val output = try {
            val current = engine
                ?: (if (photoModel) PhotoModel(context) else GpuModel(context)).also { engine = it }
            current.run(values)
        } catch (error: Exception) {
            // The photos' model has no CPU path (user decision 2026-12-23).
            if (producedTile || photoModel) throw error
            engine?.close()
            Log.i("HaynQuickSRNet", "Using LiteRT CPU FP32: ${error.javaClass.simpleName}")
            CpuModel(context).also { engine = it }.run(values)
        }
        producedTile = true
        check(output.size == 4 * side * side * 3)
        return output
    }

    override fun release() {
        try {
            worker.submit { engine?.close() }.get()
        } finally {
            worker.shutdown()
            if (inputFbo != 0) GLES20.glDeleteFramebuffers(1, intArrayOf(inputFbo), 0)
            if (byteFbo != 0) GLES20.glDeleteFramebuffers(1, intArrayOf(byteFbo), 0)
            if (byteTexture != 0) GLES20.glDeleteTextures(1, intArrayOf(byteTexture), 0)
            super.release()
        }
    }

    private interface Model : AutoCloseable {
        fun run(values: FloatArray): FloatArray
    }

    private class PhotoModel(context: Context) : Model {
        private val engine = UpscaleNative.open(context)
        override fun run(values: FloatArray): FloatArray = engine.run(values, 4 * values.size)
        override fun close() = engine.close()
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
