package com.chirpdrop.app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.max
import kotlin.math.min

/**
 * Native Android audio engine implementing ChirpDrop 2.0 full-duplex 48 kHz
 * mono Float32/Int16 microphone capture ([AudioRecord]) and speaker playback
 * ([AudioTrack]) over Flutter [MethodChannel] + [EventChannel].
 */
class AndroidAudioPlugin(
    private val appContext: Context,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        const val METHOD_CHANNEL = "chirpdrop/android_audio"
        const val STREAM_CHANNEL = "chirpdrop/android_audio_stream"
        private const val REQUEST_CODE_RECORD_AUDIO = 48001
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val audioManager =
        appContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager

    private val permissionLock = Any()
    private var pendingPermissionResult: MethodChannel.Result? = null

    private val captureLock = Any()
    private var activeRecord: AudioRecord? = null
    private var captureThread: Thread? = null
    private val captureStopRequested = AtomicBoolean(false)
    private val captureRunning = AtomicBoolean(false)

    private val playLock = Any()
    private var activeTrack: AudioTrack? = null
    private val playbackRunning = AtomicBoolean(false)

    private val disposed = AtomicBoolean(false)
    private val executor: ExecutorService = Executors.newCachedThreadPool()

    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null

    @Volatile
    private var streamSink: EventChannel.EventSink? = null

    @Volatile
    private var activity: Activity? = null

    fun attachActivity(hostActivity: Activity?) {
        activity = hostActivity
    }

    fun registerWith(messenger: BinaryMessenger) {
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        eventChannel = EventChannel(messenger, STREAM_CHANNEL).also {
            it.setStreamHandler(this)
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        streamSink = events
    }

    override fun onCancel(arguments: Any?) {
        streamSink = null
    }

    fun handleRequestPermissionsResult(
        requestCode: Int,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQUEST_CODE_RECORD_AUDIO) return false
        val pending: MethodChannel.Result?
        synchronized(permissionLock) {
            pending = pendingPermissionResult
            pendingPermissionResult = null
        }
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        mainHandler.post { pending?.success(granted) }
        return true
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (disposed.get() && call.method != "dispose") {
            result.error("DISPOSED", "AndroidAudioPlugin has been disposed.", null)
            return
        }

        when (call.method) {
            "hasMicrophonePermission" -> handleHasMicrophonePermission(call, result)
            "getMicrophonePermissionState" -> handleGetMicrophonePermissionState(result)
            "openAppSettings" -> handleOpenAppSettings(result)
            "listInputDevices" -> handleListDevices(call, isInput = true, result = result)
            "listOutputDevices" -> handleListDevices(call, isInput = false, result = result)
            "play" -> handlePlay(call, result)
            "recordFixed" -> handleRecordFixed(call, result)
            "startCapture" -> handleStartCapture(call, result)
            "stopCapture" -> handleStopCapture(result)
            "dispose" -> {
                // Transient per-operation Dart AndroidAudioService instances call
                // dispose(); keep the Activity-scoped plugin channel active until
                // MainActivity tears down the Flutter engine.
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun isRecordAudioGranted(): Boolean {
        return ContextCompat.checkSelfPermission(
            appContext,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun handleHasMicrophonePermission(
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        if (isRecordAudioGranted()) {
            result.success(true)
            return
        }
        val promptIfDenied = call.argument<Boolean>("promptIfDenied") ?: true
        val hostActivity = activity
        if (!promptIfDenied || hostActivity == null) {
            result.success(false)
            return
        }

        synchronized(permissionLock) {
            if (pendingPermissionResult != null) {
                result.error(
                    "PERMISSION_BUSY",
                    "A microphone permission request is already in progress.",
                    null,
                )
                return
            }
            pendingPermissionResult = result
        }

        ActivityCompat.requestPermissions(
            hostActivity,
            arrayOf(Manifest.permission.RECORD_AUDIO),
            REQUEST_CODE_RECORD_AUDIO,
        )
    }

    private fun handleGetMicrophonePermissionState(result: MethodChannel.Result) {
        val granted = isRecordAudioGranted()
        val hostActivity = activity
        val shouldShowRationale = if (!granted && hostActivity != null) {
            ActivityCompat.shouldShowRequestPermissionRationale(
                hostActivity,
                Manifest.permission.RECORD_AUDIO,
            )
        } else {
            false
        }
        result.success(
            mapOf(
                "granted" to granted,
                "shouldShowRationale" to shouldShowRationale,
                "canOpenSettings" to true,
            )
        )
    }

    private fun handleOpenAppSettings(result: MethodChannel.Result) {
        try {
            val intent = Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.fromParts("package", appContext.packageName, null),
            )
            val hostActivity = activity
            if (hostActivity != null) {
                hostActivity.startActivity(intent)
            } else {
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                appContext.startActivity(intent)
            }
            result.success(true)
        } catch (t: Throwable) {
            result.error("SETTINGS_ERROR", t.message ?: "Failed to open app settings.", null)
        }
    }

    private fun handleListDevices(
        call: MethodCall,
        isInput: Boolean,
        result: MethodChannel.Result,
    ) {
        val sampleRate = call.argument<Int>("sampleRate") ?: 48000
        val channels = call.argument<Int>("channels") ?: 1
        val encodingName = call.argument<String>("encoding") ?: "float32"

        executor.execute {
            try {
                val list = enumerateDevices(
                    isInput = isInput,
                    targetSampleRate = sampleRate,
                    targetChannels = channels,
                    encodingName = encodingName,
                )
                mainHandler.post { result.success(list) }
            } catch (t: Throwable) {
                mainHandler.post {
                    result.error(
                        "DEVICE_ERROR",
                        t.message ?: "Failed to enumerate audio devices.",
                        null,
                    )
                }
            }
        }
    }

    private fun enumerateDevices(
        isInput: Boolean,
        targetSampleRate: Int,
        targetChannels: Int,
        encodingName: String,
    ): List<Map<String, Any>> {
        val mgr = audioManager ?: return emptyList()
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return listOf(
                mapOf(
                    "id" to "default",
                    "name" to if (isInput) "Built-in Microphone" else "Phone Speaker",
                    "isInput" to isInput,
                    "isOutput" to !isInput,
                    "maxChannels" to max(1, targetChannels),
                    "supportsTargetFormat" to true,
                    "isDefault" to true,
                ),
            )
        }

        val flag = if (isInput) {
            AudioManager.GET_DEVICES_INPUTS
        } else {
            AudioManager.GET_DEVICES_OUTPUTS
        }
        val rawDevices = mgr.getDevices(flag)
        val filtered = rawDevices.filter { dev ->
            isSuitableAcousticEndpoint(dev, isInput = isInput)
        }
        val candidates = if (filtered.isNotEmpty()) filtered else rawDevices.toList()
        if (candidates.isEmpty()) return emptyList()

        val preferredDefaultType = if (isInput) {
            AudioDeviceInfo.TYPE_BUILTIN_MIC
        } else {
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
        }
        val defaultId = candidates.firstOrNull { it.type == preferredDefaultType }?.id
            ?: candidates.first().id

        val wantsFloat = encodingName == "float32"
        return candidates.map { dev ->
            val maxCh = dev.channelCounts.maxOrNull() ?: max(1, targetChannels)
            val rateSupported = dev.sampleRates.isEmpty() || dev.sampleRates.contains(targetSampleRate)
            val encSupported = dev.encodings.isEmpty() ||
                dev.encodings.contains(AudioFormat.ENCODING_PCM_16BIT) ||
                (!wantsFloat || dev.encodings.contains(AudioFormat.ENCODING_PCM_FLOAT))
            val friendly = buildFriendlyName(dev, isInput)

            mapOf(
                "id" to dev.id.toString(),
                "name" to friendly,
                "isInput" to isInput,
                "isOutput" to !isInput,
                "maxChannels" to maxCh,
                "supportsTargetFormat" to (rateSupported && encSupported && maxCh >= targetChannels),
                "isDefault" to (dev.id == defaultId),
            )
        }
    }

    private fun isSuitableAcousticEndpoint(dev: AudioDeviceInfo, isInput: Boolean): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        return if (isInput) {
            when (dev.type) {
                AudioDeviceInfo.TYPE_TELEPHONY,
                AudioDeviceInfo.TYPE_FM_TUNER,
                AudioDeviceInfo.TYPE_REMOTE_SUBMIX,
                AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> false
                else -> true
            }
        } else {
            when (dev.type) {
                AudioDeviceInfo.TYPE_TELEPHONY,
                AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> false
                else -> true
            }
        }
    }

    private fun buildFriendlyName(dev: AudioDeviceInfo, isInput: Boolean): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return if (isInput) "Built-in Microphone" else "Phone Speaker"
        }
        val typeLabel = when (dev.type) {
            AudioDeviceInfo.TYPE_BUILTIN_MIC -> "Built-in Mic"
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "Phone Speaker"
            AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "Earpiece"
            AudioDeviceInfo.TYPE_WIRED_HEADSET -> "Wired Headset"
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "Wired Headphones"
            AudioDeviceInfo.TYPE_USB_DEVICE,
            AudioDeviceInfo.TYPE_USB_HEADSET,
            AudioDeviceInfo.TYPE_USB_ACCESSORY -> "USB Audio"
            else -> if (isInput) "Microphone" else "Speaker"
        }
        val product = dev.productName?.toString()?.trim().orEmpty()
        return if (product.isNotEmpty() && !product.equals(typeLabel, ignoreCase = true)) {
            "$product ($typeLabel)"
        } else {
            typeLabel
        }
    }

    private fun findNativeDeviceById(
        deviceId: String?,
        isInput: Boolean,
    ): AudioDeviceInfo? {
        if (deviceId.isNullOrBlank() || deviceId == "default") return null
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return null
        val targetInt = deviceId.trim().toIntOrNull()
            ?: throw IllegalArgumentException("Invalid Android audio device ID \"$deviceId\".")
        val flag = if (isInput) AudioManager.GET_DEVICES_INPUTS else AudioManager.GET_DEVICES_OUTPUTS
        return audioManager?.getDevices(flag)?.firstOrNull { it.id == targetInt }
            ?: throw IllegalStateException("Unknown audio ${if (isInput) "input" else "output"} device ID \"$deviceId\".")
    }

    private fun handlePlay(call: MethodCall, result: MethodChannel.Result) {
        val pcmBytes = call.argument<ByteArray>("pcmFloatBytes")
        val sampleRate = call.argument<Int>("sampleRate") ?: 48000
        val channels = call.argument<Int>("channels") ?: 1
        val encodingName = call.argument<String>("encoding") ?: "float32"
        val deviceId = call.argument<String>("deviceId")

        if (pcmBytes == null || pcmBytes.isEmpty() || pcmBytes.size % 4 != 0) {
            result.error(
                "INVALID_ARGS",
                "Expected non-empty little-endian Float32 PCM byte buffer.",
                null,
            )
            return
        }
        if (sampleRate <= 0 || channels !in 1..2) {
            result.error("INVALID_ARGS", "Unsupported sampleRate=$sampleRate channels=$channels.", null)
            return
        }
        if (!playbackRunning.compareAndSet(false, true)) {
            result.error(
                "STREAM_BUSY",
                "An audio playback operation is already in progress.",
                null,
            )
            return
        }

        executor.execute {
            try {
                playBlocking(
                    pcmFloatBytes = pcmBytes,
                    sampleRate = sampleRate,
                    channels = channels,
                    encodingName = encodingName,
                    deviceId = deviceId,
                )
                mainHandler.post { result.success(null) }
            } catch (e: IllegalArgumentException) {
                mainHandler.post {
                    result.error("INVALID_ARGS", e.message ?: "Invalid playback arguments.", null)
                }
            } catch (e: IllegalStateException) {
                mainHandler.post {
                    result.error("DEVICE_NOT_FOUND", e.message ?: "Audio output device unavailable.", null)
                }
            } catch (t: Throwable) {
                mainHandler.post {
                    result.error("DEVICE_ERROR", t.message ?: "Android AudioTrack playback failed.", null)
                }
            } finally {
                playbackRunning.set(false)
            }
        }
    }

    private fun playBlocking(
        pcmFloatBytes: ByteArray,
        sampleRate: Int,
        channels: Int,
        encodingName: String,
        deviceId: String?,
    ) {
        val preferredDevice = findNativeDeviceById(deviceId, isInput = false)
        val floatCount = pcmFloatBytes.size / 4
        val floatBuffer = ByteBuffer.wrap(pcmFloatBytes).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
        val floatSamples = FloatArray(floatCount)
        floatBuffer.get(floatSamples)

        val channelMask = if (channels == 1) {
            AudioFormat.CHANNEL_OUT_MONO
        } else {
            AudioFormat.CHANNEL_OUT_STEREO
        }

        val tryFloat = (encodingName != "int16")
        var selectedEncoding = if (tryFloat) {
            AudioFormat.ENCODING_PCM_FLOAT
        } else {
            AudioFormat.ENCODING_PCM_16BIT
        }
        var track = buildAudioTrack(
            sampleRate = sampleRate,
            channelMask = channelMask,
            encoding = selectedEncoding,
            totalSamples = floatSamples.size,
        )
        if (track == null && tryFloat) {
            selectedEncoding = AudioFormat.ENCODING_PCM_16BIT
            track = buildAudioTrack(
                sampleRate = sampleRate,
                channelMask = channelMask,
                encoding = selectedEncoding,
                totalSamples = floatSamples.size,
            )
        }
        if (track == null) {
            throw RuntimeException(
                "Unable to initialize Android AudioTrack for ${sampleRate}Hz ch=$channels.",
            )
        }

        synchronized(playLock) {
            activeTrack = track
        }

        try {
            if (preferredDevice != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                track.setPreferredDevice(preferredDevice)
            }
            track.play()

            var totalWrittenFrames = 0
            if (selectedEncoding == AudioFormat.ENCODING_PCM_FLOAT) {
                var offset = 0
                while (offset < floatSamples.size && !disposed.get()) {
                    val toWrite = min(4096, floatSamples.size - offset)
                    val written = track.write(
                        floatSamples,
                        offset,
                        toWrite,
                        AudioTrack.WRITE_BLOCKING,
                    )
                    if (written < 0) {
                        throw RuntimeException("AudioTrack float32 write error: $written")
                    }
                    if (written == 0) break
                    offset += written
                }
                totalWrittenFrames = offset / channels
            } else {
                val int16Samples = floatArrayToInt16(floatSamples)
                var offset = 0
                while (offset < int16Samples.size && !disposed.get()) {
                    val toWrite = min(4096, int16Samples.size - offset)
                    val written = track.write(int16Samples, offset, toWrite)
                    if (written < 0) {
                        throw RuntimeException("AudioTrack int16 write error: $written")
                    }
                    if (written == 0) break
                    offset += written
                }
                totalWrittenFrames = offset / channels
            }
            // Wait for queued kernel AudioTrack buffer to drain through the HAL
            // speaker before stop()/release() so trailing GGWave symbols aren't cut off.
            if (totalWrittenFrames > 0 && !disposed.get()) {
                val drainDeadlineMs = System.currentTimeMillis() +
                    (totalWrittenFrames * 1000L / sampleRate) + 1500L
                while (!disposed.get() && System.currentTimeMillis() < drainDeadlineMs) {
                    val playedFrames = track.playbackHeadPosition.toLong() and 0xFFFFFFFFL
                    if (playedFrames >= totalWrittenFrames.toLong()) {
                        break
                    }
                    try {
                        Thread.sleep(15)
                    } catch (_: InterruptedException) {
                        break
                    }
                }
                try {
                    Thread.sleep(60)
                } catch (_: InterruptedException) {
                }
            }
            try {
                track.stop()
            } catch (_: Throwable) {
            }
        } finally {
            synchronized(playLock) {
                if (activeTrack === track) {
                    activeTrack = null
                }
            }
            try {
                track.release()
            } catch (_: Throwable) {
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun buildAudioTrack(
        sampleRate: Int,
        channelMask: Int,
        encoding: Int,
        totalSamples: Int,
    ): AudioTrack? {
        val minBytes = AudioTrack.getMinBufferSize(sampleRate, channelMask, encoding)
        if (minBytes <= 0) return null
        val bytesPerSample = if (encoding == AudioFormat.ENCODING_PCM_FLOAT) 4 else 2
        val desiredBytes = max(minBytes, max(4096 * bytesPerSample, min(totalSamples * bytesPerSample, 32768)))
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()
        val audioFormat = AudioFormat.Builder()
            .setSampleRate(sampleRate)
            .setChannelMask(channelMask)
            .setEncoding(encoding)
            .build()

        val track = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            AudioTrack.Builder()
                .setAudioAttributes(attributes)
                .setAudioFormat(audioFormat)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setBufferSizeInBytes(desiredBytes)
                .build()
        } else {
            AudioTrack(
                attributes,
                audioFormat,
                desiredBytes,
                AudioTrack.MODE_STREAM,
                AudioManager.AUDIO_SESSION_ID_GENERATE,
            )
        }
        return if (track.state == AudioTrack.STATE_INITIALIZED) {
            track
        } else {
            try {
                track.release()
            } catch (_: Throwable) {
            }
            null
        }
    }

    private fun handleRecordFixed(call: MethodCall, result: MethodChannel.Result) {
        if (!isRecordAudioGranted()) {
            result.error("PERMISSION_DENIED", "Microphone permission is denied.", null)
            return
        }
        val sampleRate = call.argument<Int>("sampleRate") ?: 48000
        val channels = call.argument<Int>("channels") ?: 1
        val encodingName = call.argument<String>("encoding") ?: "float32"
        val sampleCount = call.argument<Int>("sampleCount") ?: 0
        val deviceId = call.argument<String>("deviceId")

        if (sampleCount <= 0 || sampleRate <= 0 || channels !in 1..2) {
            result.error("INVALID_ARGS", "Invalid capture parameters.", null)
            return
        }
        if (!captureRunning.compareAndSet(false, true)) {
            result.error("STREAM_BUSY", "An audio capture operation is already in progress.", null)
            return
        }

        executor.execute {
            try {
                val pcmBytes = recordBlocking(
                    sampleRate = sampleRate,
                    channels = channels,
                    encodingName = encodingName,
                    sampleCount = sampleCount,
                    deviceId = deviceId,
                )
                mainHandler.post { result.success(pcmBytes) }
            } catch (e: SecurityException) {
                mainHandler.post {
                    result.error("PERMISSION_DENIED", e.message ?: "Microphone permission denied.", null)
                }
            } catch (e: IllegalStateException) {
                mainHandler.post {
                    result.error("DEVICE_NOT_FOUND", e.message ?: "Audio input device unavailable.", null)
                }
            } catch (t: Throwable) {
                mainHandler.post {
                    result.error("DEVICE_ERROR", t.message ?: "Android AudioRecord capture failed.", null)
                }
            } finally {
                captureRunning.set(false)
            }
        }
    }

    private fun recordBlocking(
        sampleRate: Int,
        channels: Int,
        encodingName: String,
        sampleCount: Int,
        deviceId: String?,
    ): ByteArray {
        val preferredDevice = findNativeDeviceById(deviceId, isInput = true)
        val channelMask = if (channels == 1) {
            AudioFormat.CHANNEL_IN_MONO
        } else {
            AudioFormat.CHANNEL_IN_STEREO
        }
        val opened = createInitializedAudioRecord(
            sampleRate = sampleRate,
            channelMask = channelMask,
            encodingName = encodingName,
            requestedFrames = min(sampleCount, 4096),
        )
        val record = opened.record
        synchronized(captureLock) {
            activeRecord = record
        }
        try {
            if (preferredDevice != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                record.setPreferredDevice(preferredDevice)
            }
            record.startRecording()

            val totalValues = sampleCount * channels
            val outFloats = FloatArray(totalValues)
            var collected = 0
            val chunkSize = min(2048 * channels, totalValues)
            val floatBuf = if (opened.isFloat32) FloatArray(chunkSize) else null
            val shortBuf = if (!opened.isFloat32) ShortArray(chunkSize) else null

            while (collected < totalValues && !disposed.get()) {
                val want = min(chunkSize, totalValues - collected)
                if (opened.isFloat32 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    val read = record.read(floatBuf!!, 0, want, AudioRecord.READ_BLOCKING)
                    if (read < 0) {
                        throw RuntimeException("AudioRecord float32 read error: $read")
                    }
                    if (read == 0) continue
                    System.arraycopy(floatBuf, 0, outFloats, collected, read)
                    collected += read
                } else {
                    val read = record.read(shortBuf!!, 0, want)
                    if (read < 0) {
                        throw RuntimeException("AudioRecord int16 read error: $read")
                    }
                    if (read == 0) continue
                    for (i in 0 until read) {
                        outFloats[collected + i] = (shortBuf[i] / 32768.0f).coerceIn(-1.0f, 1.0f)
                    }
                    collected += read
                }
            }
            try {
                record.stop()
            } catch (_: Throwable) {
            }
            return floatArrayToLittleEndianBytes(outFloats, collected)
        } finally {
            synchronized(captureLock) {
                if (activeRecord === record) {
                    activeRecord = null
                }
            }
            try {
                record.release()
            } catch (_: Throwable) {
            }
        }
    }

    private fun handleStartCapture(call: MethodCall, result: MethodChannel.Result) {
        if (!isRecordAudioGranted()) {
            result.error("PERMISSION_DENIED", "Microphone permission is denied.", null)
            return
        }
        val sampleRate = call.argument<Int>("sampleRate") ?: 48000
        val channels = call.argument<Int>("channels") ?: 1
        val encodingName = call.argument<String>("encoding") ?: "float32"
        val chunkFrames = call.argument<Int>("chunkFrames") ?: 2048
        val deviceId = call.argument<String>("deviceId")

        if (chunkFrames <= 0 || sampleRate <= 0 || channels !in 1..2) {
            result.error("INVALID_ARGS", "Invalid continuous capture parameters.", null)
            return
        }
        if (!captureRunning.compareAndSet(false, true)) {
            result.error("STREAM_BUSY", "An audio capture operation is already in progress.", null)
            return
        }
        captureStopRequested.set(false)

        executor.execute {
            try {
                val preferredDevice = findNativeDeviceById(deviceId, isInput = true)
                val channelMask = if (channels == 1) {
                    AudioFormat.CHANNEL_IN_MONO
                } else {
                    AudioFormat.CHANNEL_IN_STEREO
                }
                val opened = createInitializedAudioRecord(
                    sampleRate = sampleRate,
                    channelMask = channelMask,
                    encodingName = encodingName,
                    requestedFrames = chunkFrames,
                )
                val record = opened.record
                if (preferredDevice != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    record.setPreferredDevice(preferredDevice)
                }
                record.startRecording()

                val worker = Thread(
                    {
                        Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
                        runContinuousCaptureLoop(
                            record = record,
                            isFloat32 = opened.isFloat32,
                            chunkValues = chunkFrames * channels,
                        )
                    },
                    "ChirpDrop-AudioRecord",
                )
                synchronized(captureLock) {
                    activeRecord = record
                    captureThread = worker
                }
                worker.start()
                mainHandler.post { result.success(null) }
            } catch (e: SecurityException) {
                captureRunning.set(false)
                mainHandler.post {
                    result.error("PERMISSION_DENIED", e.message ?: "Microphone permission denied.", null)
                }
            } catch (e: IllegalStateException) {
                captureRunning.set(false)
                mainHandler.post {
                    result.error("DEVICE_NOT_FOUND", e.message ?: "Audio input device unavailable.", null)
                }
            } catch (t: Throwable) {
                captureRunning.set(false)
                mainHandler.post {
                    result.error("DEVICE_ERROR", t.message ?: "Failed to start continuous capture.", null)
                }
            }
        }
    }

    private fun runContinuousCaptureLoop(
        record: AudioRecord,
        isFloat32: Boolean,
        chunkValues: Int,
    ) {
        val floatBuf = if (isFloat32) FloatArray(chunkValues) else null
        val shortBuf = if (!isFloat32) ShortArray(chunkValues) else null
        val convertedFloats = if (!isFloat32) FloatArray(chunkValues) else null
        var loopError: String? = null

        try {
            while (!captureStopRequested.get() && !disposed.get()) {
                val read: Int
                val bytesToEmit: ByteArray
                if (isFloat32 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    read = record.read(floatBuf!!, 0, chunkValues, AudioRecord.READ_BLOCKING)
                    if (read < 0) {
                        if (!captureStopRequested.get()) {
                            loopError = "AudioRecord float32 read error: $read"
                        }
                        break
                    }
                    if (read == 0) continue
                    bytesToEmit = floatArrayToLittleEndianBytes(floatBuf, read)
                } else {
                    read = record.read(shortBuf!!, 0, chunkValues)
                    if (read < 0) {
                        if (!captureStopRequested.get()) {
                            loopError = "AudioRecord int16 read error: $read"
                        }
                        break
                    }
                    if (read == 0) continue
                    for (i in 0 until read) {
                        convertedFloats!![i] = (shortBuf[i] / 32768.0f).coerceIn(-1.0f, 1.0f)
                    }
                    bytesToEmit = floatArrayToLittleEndianBytes(convertedFloats!!, read)
                }

                if (!captureStopRequested.get() && !disposed.get()) {
                    mainHandler.post {
                        if (!captureStopRequested.get() && !disposed.get()) {
                            streamSink?.success(bytesToEmit)
                        }
                    }
                }
            }
        } catch (t: Throwable) {
            if (!captureStopRequested.get()) {
                loopError = t.message ?: "Continuous microphone capture failed."
            }
        } finally {
            try {
                if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
                    record.stop()
                }
            } catch (_: Throwable) {
            }
            try {
                record.release()
            } catch (_: Throwable) {
            }
            synchronized(captureLock) {
                if (activeRecord === record) {
                    activeRecord = null
                }
                captureThread = null
            }
            captureRunning.set(false)
            val err = loopError
            mainHandler.post {
                if (err != null) {
                    streamSink?.error("DEVICE_ERROR", err, null)
                } else {
                    streamSink?.endOfStream()
                }
            }
        }
    }

    private fun handleStopCapture(result: MethodChannel.Result) {
        executor.execute {
            stopActiveCaptureSync()
            mainHandler.post { result.success(null) }
        }
    }

    private fun stopActiveCaptureSync() {
        captureStopRequested.set(true)
        val recordToStop: AudioRecord?
        val threadToJoin: Thread?
        synchronized(captureLock) {
            recordToStop = activeRecord
            threadToJoin = captureThread
        }
        try {
            recordToStop?.stop()
        } catch (_: Throwable) {
        }
        if (threadToJoin != null && Thread.currentThread() !== threadToJoin) {
            try {
                threadToJoin.join(1500)
            } catch (_: InterruptedException) {
            }
        }
    }

    private data class OpenedRecord(
        val record: AudioRecord,
        val isFloat32: Boolean,
    )

    @Suppress("DEPRECATION")
    private fun createInitializedAudioRecord(
        sampleRate: Int,
        channelMask: Int,
        encodingName: String,
        requestedFrames: Int,
    ): OpenedRecord {
        val audioSource = resolveBestAudioSource()
        val tryFloat = (encodingName != "int16") &&
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M)

        if (tryFloat) {
            val rec = tryInitRecord(
                source = audioSource,
                sampleRate = sampleRate,
                channelMask = channelMask,
                encoding = AudioFormat.ENCODING_PCM_FLOAT,
                bytesPerSample = 4,
                requestedFrames = requestedFrames,
            ) ?: if (audioSource != MediaRecorder.AudioSource.MIC) {
                tryInitRecord(
                    source = MediaRecorder.AudioSource.MIC,
                    sampleRate = sampleRate,
                    channelMask = channelMask,
                    encoding = AudioFormat.ENCODING_PCM_FLOAT,
                    bytesPerSample = 4,
                    requestedFrames = requestedFrames,
                )
            } else {
                null
            }
            if (rec != null) {
                return OpenedRecord(record = rec, isFloat32 = true)
            }
        }

        val rec16 = tryInitRecord(
            source = audioSource,
            sampleRate = sampleRate,
            channelMask = channelMask,
            encoding = AudioFormat.ENCODING_PCM_16BIT,
            bytesPerSample = 2,
            requestedFrames = requestedFrames,
        ) ?: if (audioSource != MediaRecorder.AudioSource.MIC) {
            tryInitRecord(
                source = MediaRecorder.AudioSource.MIC,
                sampleRate = sampleRate,
                channelMask = channelMask,
                encoding = AudioFormat.ENCODING_PCM_16BIT,
                bytesPerSample = 2,
                requestedFrames = requestedFrames,
            )
        } else {
            null
        }

        if (rec16 != null) {
            return OpenedRecord(record = rec16, isFloat32 = false)
        }
        throw RuntimeException(
            "Unable to initialize Android AudioRecord at ${sampleRate}Hz.",
        )
    }

    private fun resolveBestAudioSource(): Int {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val prop = audioManager?.getProperty(
                AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED,
            )
            if (prop == "true") {
                return MediaRecorder.AudioSource.UNPROCESSED
            }
        }
        return MediaRecorder.AudioSource.MIC
    }

    @Suppress("DEPRECATION")
    private fun tryInitRecord(
        source: Int,
        sampleRate: Int,
        channelMask: Int,
        encoding: Int,
        bytesPerSample: Int,
        requestedFrames: Int,
    ): AudioRecord? {
        val minBytes = AudioRecord.getMinBufferSize(sampleRate, channelMask, encoding)
        if (minBytes <= 0) return null
        val bufferBytes = max(minBytes * 2, requestedFrames * bytesPerSample * 4)
        val record = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val fmt = AudioFormat.Builder()
                .setSampleRate(sampleRate)
                .setChannelMask(channelMask)
                .setEncoding(encoding)
                .build()
            AudioRecord.Builder()
                .setAudioSource(source)
                .setAudioFormat(fmt)
                .setBufferSizeInBytes(bufferBytes)
                .build()
        } else {
            AudioRecord(source, sampleRate, channelMask, encoding, bufferBytes)
        }
        return if (record.state == AudioRecord.STATE_INITIALIZED) {
            record
        } else {
            try {
                record.release()
            } catch (_: Throwable) {
            }
            null
        }
    }

    private fun floatArrayToLittleEndianBytes(
        samples: FloatArray,
        count: Int,
    ): ByteArray {
        val byteBuf = ByteBuffer.allocate(count * 4).order(ByteOrder.LITTLE_ENDIAN)
        for (i in 0 until count) {
            byteBuf.putFloat(samples[i])
        }
        return byteBuf.array()
    }

    private fun floatArrayToInt16(samples: FloatArray): ShortArray {
        val out = ShortArray(samples.size)
        for (i in samples.indices) {
            val clamped = samples[i].coerceIn(-1.0f, 1.0f)
            val scaled = (clamped * 32767.0f).toInt().coerceIn(-32768, 32767)
            out[i] = scaled.toShort()
        }
        return out
    }

    fun dispose() {
        if (!disposed.compareAndSet(false, true)) {
            return
        }
        stopActiveCaptureSync()
        synchronized(playLock) {
            try {
                activeTrack?.stop()
            } catch (_: Throwable) {
            }
            try {
                activeTrack?.release()
            } catch (_: Throwable) {
            }
            activeTrack = null
        }
        val pending: MethodChannel.Result?
        synchronized(permissionLock) {
            pending = pendingPermissionResult
            pendingPermissionResult = null
        }
        pending?.let { res ->
            mainHandler.post { res.success(false) }
        }
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        eventChannel?.setStreamHandler(null)
        eventChannel = null
        streamSink = null
        activity = null
        executor.shutdown()
    }
}
