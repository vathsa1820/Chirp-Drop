package com.chirpdrop.app

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Native Android attachment picker & app-scoped storage bridge.
 *
 * Copies user-selected `content://` URIs verbatim via [ContentResolver.openInputStream]
 * into app cache so original bytes (including EXIF/GIF animation/non-recompressed
 * images, PDFs, ZIPs, and arbitrary files) remain unmodified.
 */
class AndroidFilePlugin(
    private val appContext: Context,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val METHOD_CHANNEL = "chirpdrop/android_files"
        private const val REQUEST_CODE_PICK_FILE = 48101
        private const val STAGED_DIR_NAME = "chirpdrop_picked"
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val pickerLock = Any()
    private var pendingPickResult: MethodChannel.Result? = null
    private val disposed = AtomicBoolean(false)
    private val executor: ExecutorService = Executors.newSingleThreadExecutor()
    private var methodChannel: MethodChannel? = null

    @Volatile
    private var activity: Activity? = null

    fun attachActivity(hostActivity: Activity?) {
        activity = hostActivity
    }

    fun registerWith(messenger: BinaryMessenger) {
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        executor.execute { cleanupStagedRootSafely() }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (disposed.get() && call.method != "dispose") {
            result.error("DISPOSED", "AndroidFilePlugin has been disposed.", null)
            return
        }

        when (call.method) {
            "pickImage" -> handlePick(isImageOnly = true, result = result)
            "pickDocument" -> handlePick(isImageOnly = false, result = result)
            "cleanupTempFile" -> handleCleanupTempFile(call, result)
            "cleanupAllTempFiles" -> {
                executor.execute {
                    cleanupStagedRootSafely()
                    mainHandler.post { result.success(true) }
                }
            }
            "getStorageDirectories" -> handleGetStorageDirectories(result)
            else -> result.notImplemented()
        }
    }

    private fun handleGetStorageDirectories(result: MethodChannel.Result) {
        val receiveBase =
            appContext.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
                ?: appContext.filesDir
        val receiveDir = File(receiveBase, "ChirpDrop").apply { mkdirs() }
        val resumeDir = File(appContext.filesDir, "ChirpDrop").apply { mkdirs() }
        result.success(
            mapOf(
                "receiveDir" to receiveDir.absolutePath,
                "resumeDir" to resumeDir.absolutePath,
                "cacheDir" to appContext.cacheDir.absolutePath,
            ),
        )
    }

    private fun handleCleanupTempFile(
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        val rawPath = call.argument<String>("path")?.trim()
        if (rawPath.isNullOrEmpty()) {
            result.success(false)
            return
        }
        executor.execute {
            val deleted = deleteStagedFileIfSafe(rawPath)
            mainHandler.post { result.success(deleted) }
        }
    }

    private fun handlePick(
        isImageOnly: Boolean,
        result: MethodChannel.Result,
    ) {
        val hostActivity = activity
        if (hostActivity == null) {
            result.error(
                "NO_ACTIVITY",
                "Android Activity is unavailable for launching file selection.",
                null,
            )
            return
        }

        synchronized(pickerLock) {
            if (pendingPickResult != null) {
                result.error(
                    "PICKER_BUSY",
                    "An Android file picker dialog is already open.",
                    null,
                )
                return
            }
            pendingPickResult = result
        }

        try {
            launchPickerWithFallback(hostActivity, isImageOnly)
        } catch (t: Throwable) {
            val pending = takePendingResult()
            pending?.error(
                "PICKER_LAUNCH_FAILED",
                t.message ?: "Unable to open Android file picker.",
                null,
            )
        }
    }

    private fun launchPickerWithFallback(
        hostActivity: Activity,
        isImageOnly: Boolean,
    ) {
        if (isImageOnly && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val photoPickerIntent = Intent(MediaStore.ACTION_PICK_IMAGES).apply {
                type = "image/*"
            }
            try {
                hostActivity.startActivityForResult(
                    photoPickerIntent,
                    REQUEST_CODE_PICK_FILE,
                )
                return
            } catch (_: ActivityNotFoundException) {
                // Fall through to Storage Access Framework document picker.
            }
        }

        val docIntent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
            )
            if (isImageOnly) {
                type = "image/*"
                putExtra(
                    Intent.EXTRA_MIME_TYPES,
                    arrayOf(
                        "image/jpeg",
                        "image/png",
                        "image/webp",
                        "image/gif",
                        "image/*",
                    ),
                )
            } else {
                type = "*/*"
            }
        }
        try {
            hostActivity.startActivityForResult(docIntent, REQUEST_CODE_PICK_FILE)
            return
        } catch (_: ActivityNotFoundException) {
            val legacyIntent = Intent(Intent.ACTION_GET_CONTENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                type = if (isImageOnly) "image/*" else "*/*"
            }
            hostActivity.startActivityForResult(
                Intent.createChooser(
                    legacyIntent,
                    if (isImageOnly) "Select image" else "Select file",
                ),
                REQUEST_CODE_PICK_FILE,
            )
        }
    }

    fun handleActivityResult(
        requestCode: Int,
        resultCode: Int,
        data: Intent?,
    ): Boolean {
        if (requestCode != REQUEST_CODE_PICK_FILE) {
            return false
        }
        val pending = takePendingResult() ?: return true
        if (resultCode != Activity.RESULT_OK) {
            mainHandler.post { pending.success(null) }
            return true
        }

        val uri: Uri? = data?.data
            ?: data?.clipData?.let { clip ->
                if (clip.itemCount > 0) clip.getItemAt(0).uri else null
            }
        if (uri == null) {
            mainHandler.post { pending.success(null) }
            return true
        }

        val flags = data?.flags ?: 0
        executor.execute {
            try {
                val staged = stageUriToCache(uri, flags)
                mainHandler.post { pending.success(staged) }
            } catch (t: Throwable) {
                mainHandler.post {
                    pending.error(
                        "URI_READ_FAILED",
                        t.message ?: "Failed to read selected Android file.",
                        null,
                    )
                }
            }
        }
        return true
    }

    private fun stageUriToCache(uri: Uri, intentFlags: Int): Map<String, Any?> {
        val resolver = appContext.contentResolver
        if ((intentFlags and Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION) != 0) {
            try {
                resolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            } catch (_: SecurityException) {
                // Non-persistable URI providers only grant transient read access.
            } catch (_: UnsupportedOperationException) {
            }
        }

        val mimeType = resolver.getType(uri)
        val rawName = queryDisplayName(uri)
            ?: buildFallbackFileName(uri, mimeType)
        val safeName = ensureSensibleName(rawName, mimeType)

        val rootDir = File(appContext.cacheDir, STAGED_DIR_NAME).apply { mkdirs() }
        val batchDir = File(rootDir, UUID.randomUUID().toString()).apply { mkdirs() }
        val destFile = File(batchDir, safeName)

        try {
            val stream = resolver.openInputStream(uri)
                ?: throw IllegalStateException("Cannot open input stream for selected file.")
            stream.use { input ->
                FileOutputStream(destFile).use { output ->
                    input.copyTo(output)
                    output.flush()
                }
            }
        } catch (t: Throwable) {
            destFile.delete()
            batchDir.deleteRecursively()
            throw t
        }

        return mapOf(
            "path" to destFile.absolutePath,
            "fileName" to safeName,
            "sizeBytes" to destFile.length(),
            "mimeType" to mimeType,
            "isTemporary" to true,
        )
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            appContext.contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) cursor.getString(idx) else null
                } else {
                    null
                }
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun resolveExtensionForMime(mimeType: String?): String? {
        val normalized = mimeType?.trim()?.lowercase() ?: return null
        if (normalized.isEmpty()) return null
        return when (normalized) {
            "application/pdf" -> "pdf"
            "application/zip",
            "application/x-zip-compressed",
            "application/x-zip" -> "zip"
            else -> MimeTypeMap.getSingleton().getExtensionFromMimeType(normalized)
        }
    }

    private fun buildFallbackFileName(uri: Uri, mimeType: String?): String {
        val seg = uri.lastPathSegment
            ?.substringAfterLast('/')
            ?.substringAfterLast(':')
            ?.trim()
        if (!seg.isNullOrEmpty() && seg.contains('.')) {
            return seg
        }
        val ext = resolveExtensionForMime(mimeType)
        val base = if (!seg.isNullOrEmpty()) seg else "chirpdrop_file"
        return if (!ext.isNullOrBlank()) "$base.$ext" else base
    }

    private fun ensureSensibleName(rawName: String, mimeType: String?): String {
        val stripped = rawName
            .substringAfterLast('/')
            .substringAfterLast('\\')
            .replace(Regex("[<>:\"/\\\\|?*\\x00-\\x1F]"), "_")
            .trim()
        val clean = if (stripped.isEmpty() || stripped == "." || stripped == "..") {
            "attachment"
        } else {
            stripped
        }
        if (clean.contains('.')) {
            return clean
        }
        val ext = resolveExtensionForMime(mimeType)
        return if (!ext.isNullOrBlank()) "$clean.$ext" else clean
    }

    private fun deleteStagedFileIfSafe(rawPath: String): Boolean {
        return try {
            val root = File(appContext.cacheDir, STAGED_DIR_NAME).canonicalFile
            val target = File(rawPath).canonicalFile
            val rootPrefix = root.path + File.separator
            if (!target.path.startsWith(rootPrefix)) {
                return false
            }
            val deleted = if (target.isFile) target.delete() else false
            val parent = target.parentFile
            if (parent != null && parent != root && parent.listFiles()?.isEmpty() == true) {
                parent.delete()
            }
            deleted
        } catch (_: Throwable) {
            false
        }
    }

    private fun cleanupStagedRootSafely() {
        try {
            val root = File(appContext.cacheDir, STAGED_DIR_NAME)
            if (root.exists()) {
                root.deleteRecursively()
            }
        } catch (_: Throwable) {
        }
    }

    private fun takePendingResult(): MethodChannel.Result? {
        synchronized(pickerLock) {
            val current = pendingPickResult
            pendingPickResult = null
            return current
        }
    }

    fun dispose() {
        if (!disposed.compareAndSet(false, true)) {
            return
        }
        takePendingResult()
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        activity = null
        executor.shutdown()
    }
}
