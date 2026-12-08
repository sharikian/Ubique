package dev.sharik.ubique.plugins

import android.content.Intent
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import dev.sharik.ubique.common.Components
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.InputStream

class LinkPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware,
    PluginRegistry.NewIntentListener, ActivityPluginBinding.OnSaveInstanceStateListener {
    private companion object {
        const val MAX_OPEN_FILE_SIZE = 64 * 1024 * 1024
    }

    private lateinit var channel: MethodChannel

    private val pending = mutableListOf<String>()

    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private var taken = false

    private var activityBinding: ActivityPluginBinding? = null

    private var launchIntent: Intent? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "${Components.PACKAGE_NAME}/link")
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        ioScope.cancel()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "takeLinks" -> {
                taken = true
                result.success(pending.toList())
                pending.clear()
            }

            else -> result.notImplemented()
        }
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        attach(binding)
        launchIntent = binding.activity.intent
    }

    override fun onSaveInstanceState(bundle: Bundle) {}

    // Only an activity Android rebuilds after its process died gets saved state,
    // and it comes back with the intent that first opened it.
    override fun onRestoreInstanceState(bundle: Bundle?) {
        val intent = launchIntent ?: return
        launchIntent = null
        if (bundle == null) {
            receive(intent)
        }
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        attach(binding)
    }

    override fun onDetachedFromActivityForConfigChanges() = detach()

    override fun onDetachedFromActivity() = detach()

    override fun onNewIntent(intent: Intent): Boolean = receive(intent)

    private fun attach(binding: ActivityPluginBinding) {
        detach()
        activityBinding = binding
        binding.addOnNewIntentListener(this)
        binding.addOnSaveStateListener(this)
    }

    private fun detach() {
        activityBinding?.removeOnNewIntentListener(this)
        activityBinding?.removeOnSaveStateListener(this)
        activityBinding = null
    }

    // Recents relaunches an activity with the intent that first opened it.
    private fun receive(intent: Intent?): Boolean {
        if (intent?.action != Intent.ACTION_VIEW ||
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        ) {
            return false
        }
        val uri = intent.data ?: return false
        if (uri.scheme == "content" || uri.scheme == "file") {
            val context = activityBinding?.activity?.applicationContext ?: return false
            ioScope.launch {
                val file = try {
                    copyOpenFile(
                        context.contentResolver.openInputStream(uri),
                        uri,
                        context.contentResolver,
                        context.cacheDir,
                    )
                } catch (_: Exception) {
                    null
                }
                if (file != null) {
                    withContext(Dispatchers.Main) {
                        deliver(file.toURI().toString())
                    }
                }
            }
            return true
        }
        val link = intent.dataString ?: return false
        deliver(link)
        return true
    }

    private fun copyOpenFile(
        input: InputStream?,
        uri: Uri,
        resolver: android.content.ContentResolver,
        cacheDirectory: File,
    ): File? {
        input ?: return null
        val fileName = queryDisplayName(uri, resolver) ?: uri.lastPathSegment ?: "import"
        val extension = File(fileName).extension
            .filter { it.isLetterOrDigit() }
            .take(12)
        val suffix = if (extension.isEmpty()) ".tmp" else ".${extension}"
        val importDirectory = File(cacheDirectory, "imports")
        if (!importDirectory.exists() && !importDirectory.mkdirs()) return null
        val outputFile = File.createTempFile("ubique-import-", suffix, importDirectory)
        return try {
            input.use { source ->
                outputFile.outputStream().use { target ->
                    val buffer = ByteArray(8192)
                    var total = 0
                    while (true) {
                        val read = source.read(buffer)
                        if (read < 0) break
                        total += read
                        if (total > MAX_OPEN_FILE_SIZE) {
                            outputFile.delete()
                            return null
                        }
                        target.write(buffer, 0, read)
                    }
                }
            }
            outputFile
        } catch (_: Exception) {
            outputFile.delete()
            null
        }
    }

    private fun queryDisplayName(
        uri: Uri,
        resolver: android.content.ContentResolver,
    ): String? {
        var cursor: Cursor? = null
        return try {
            val resultCursor = resolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null,
            ) ?: return null
            cursor = resultCursor
            if (resultCursor.moveToFirst()) {
                resultCursor.getString(
                    resultCursor.getColumnIndexOrThrow(OpenableColumns.DISPLAY_NAME),
                )
            } else {
                null
            }
        } catch (_: Exception) {
            null
        } finally {
            cursor?.close()
        }
    }

    private fun deliver(link: String) {
        if (!taken) {
            pending.add(link)
            return
        }
        channel.invokeMethod("link", link, object : MethodChannel.Result {
            override fun success(result: Any?) {}

            override fun error(code: String, message: String?, details: Any?) {
                pending.add(link)
            }

            override fun notImplemented() {
                pending.add(link)
            }
        })
    }
}
