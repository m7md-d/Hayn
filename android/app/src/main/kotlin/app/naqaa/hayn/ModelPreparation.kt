package app.naqaa.hayn

import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Binder
import android.os.Build
import android.os.IBinder
import android.os.Process
import android.util.Log
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.util.concurrent.Executors

/** Where LiteRT keeps the GPU programs it built, for every model of the app. */
internal fun gpuCacheDir(context: Context): File = File(context.cacheDir, "litert_gpu_cache").apply { mkdirs() }

/**
 * Loads [model] with its cache to itself: [ModelPreparation] writes the same
 * files from another process. The system drops the lock if that one ends.
 */
internal fun <T> withGpuCache(context: Context, model: String, load: () -> T): T {
    val file = try {
        RandomAccessFile(File(gpuCacheDir(context), "$model.lock"), "rw")
    } catch (error: IOException) {
        return load() // no room for a lock: load as if alone
    }
    return file.use { it.channel.lock().use { load() } }
}

/**
 * Builds a model's GPU programs once after an install or an update of the app
 * or the system, so its first run does not wait (3.1 s for the music model on
 * a Galaxy S25 Edge, VID-53). In a process of its own: LiteRT aborts the
 * process on a GPU it cannot use, and the app must not end with it.
 */
class ModelPreparation : Service() {
    private val worker = Executors.newSingleThreadExecutor()

    override fun onBind(intent: Intent?): IBinder = Binder()

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val model = intent?.getStringExtra(MODEL)
        worker.execute {
            try {
                if (model != null) {
                    // Before it runs: a GPU that aborts here is not tried on every launch.
                    mark(this, model).writeText(installed(this))
                    when (model) {
                        MUSIC -> MusicRemover.fillGpuCache(this)
                        UPSCALE -> UpscaleNative(this).fillGpuCache()
                    }
                }
            } catch (error: Throwable) {
                Log.w(TAG, "$model not prepared: ${error.javaClass.simpleName}: ${error.message}")
            }
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        super.onDestroy()
        Process.killProcess(Process.myPid()) // its GPU memory goes now
    }

    companion object {
        private const val TAG = "HaynModels"
        private const val MODEL = "model"
        const val MUSIC = "tiger_dnr"
        const val UPSCALE = "fallin"

        private fun mark(context: Context, model: String) = File(gpuCacheDir(context), "$model.prepared")

        private fun installed(context: Context): String {
            val updated = context.packageManager.getPackageInfo(context.packageName, 0).lastUpdateTime
            return "$updated ${Build.FINGERPRINT}"
        }

        fun start(context: Context, model: String) {
            try {
                val mark = mark(context, model)
                if (mark.exists() && mark.readText() == installed(context)) return
                val service = Intent(context, ModelPreparation::class.java).putExtra(MODEL, model)
                context.startService(service)
                // Bound for its priority only: on the background cores it takes
                // three times as long, and a run started meanwhile waits for it.
                context.bindService(service, object : ServiceConnection {
                    override fun onServiceConnected(name: ComponentName?, binder: IBinder?) = Unit
                    override fun onServiceDisconnected(name: ComponentName?) = context.unbindService(this)
                }, Context.BIND_IMPORTANT)
            } catch (error: Exception) {
                // The tool loads its model itself; the next launch tries again.
                Log.w(TAG, "$model not prepared: ${error.javaClass.simpleName}: ${error.message}")
            }
        }
    }
}
