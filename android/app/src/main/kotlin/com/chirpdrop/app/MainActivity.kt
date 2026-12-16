package com.chirpdrop.app

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var audioPlugin: AndroidAudioPlugin? = null
    private var filePlugin: AndroidFilePlugin? = null
    private var keystorePlugin: AndroidSecureStoragePlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val audio = AndroidAudioPlugin(applicationContext)
        audio.attachActivity(this)
        audio.registerWith(flutterEngine.dartExecutor.binaryMessenger)
        audioPlugin = audio

        val files = AndroidFilePlugin(applicationContext)
        files.attachActivity(this)
        files.registerWith(flutterEngine.dartExecutor.binaryMessenger)
        filePlugin = files

        val keystore = AndroidSecureStoragePlugin(applicationContext)
        keystore.registerWith(flutterEngine.dartExecutor.binaryMessenger)
        keystorePlugin = keystore
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (audioPlugin?.handleRequestPermissionsResult(requestCode, grantResults) == true) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(
        requestCode: Int,
        resultCode: Int,
        data: Intent?,
    ) {
        if (filePlugin?.handleActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        audioPlugin?.dispose()
        audioPlugin = null
        filePlugin?.dispose()
        filePlugin = null
        keystorePlugin?.dispose()
        keystorePlugin = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        audioPlugin?.dispose()
        audioPlugin = null
        filePlugin?.dispose()
        filePlugin = null
        keystorePlugin?.dispose()
        keystorePlugin = null
        super.onDestroy()
    }
}
