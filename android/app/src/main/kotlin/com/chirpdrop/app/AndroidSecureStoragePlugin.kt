package com.chirpdrop.app

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Hardware/OS-backed key wrapping storage using AndroidKeyStore AES-256-GCM
 * master key to wrap long-term identity & pairing secrets stored in private SharedPreferences.
 */
class AndroidSecureStoragePlugin(
    private val appContext: Context,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val METHOD_CHANNEL = "chirpdrop/android_keystore"
        private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val MASTER_KEY_ALIAS = "chirpdrop_v2_master_wrap_key"
        private const val PREFS_NAME = "chirpdrop_secure_keystore_v2"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val GCM_IV_LENGTH = 12
        private const val GCM_TAG_BITS = 128
    }

    private var methodChannel: MethodChannel? = null
    private val lock = Any()

    private val prefs: SharedPreferences by lazy {
        appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    }

    fun registerWith(messenger: BinaryMessenger) {
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    fun dispose() {
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        synchronized(lock) {
            try {
                when (call.method) {
                    "readSecret" -> {
                        val key = call.argument<String>("key")
                        if (key.isNullOrEmpty()) {
                            result.error("INVALID_ARG", "Missing key.", null)
                            return
                        }
                        result.success(readSecretInternal(key))
                    }
                    "writeSecret" -> {
                        val key = call.argument<String>("key")
                        val value = call.argument<ByteArray>("value")
                        if (key.isNullOrEmpty() || value == null) {
                            result.error("INVALID_ARG", "Missing key or value.", null)
                            return
                        }
                        writeSecretInternal(key, value)
                        result.success(null)
                    }
                    "deleteSecret" -> {
                        val key = call.argument<String>("key")
                        if (key.isNullOrEmpty()) {
                            result.error("INVALID_ARG", "Missing key.", null)
                            return
                        }
                        if (!prefs.edit().remove(key).commit()) {
                            result.error("KEYSTORE_IO", "Failed to persist key removal.", null)
                            return
                        }
                        result.success(null)
                    }
                    "listKeys" -> {
                        val prefix = call.argument<String>("prefix") ?: ""
                        val matching = prefs.all.keys.filter { it.startsWith(prefix) }.sorted()
                        result.success(matching)
                    }
                    "clearAll" -> {
                        if (!prefs.edit().clear().commit()) {
                            result.error("KEYSTORE_IO", "Failed to clear keystore preferences.", null)
                            return
                        }
                        val ks = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
                        if (ks.containsAlias(MASTER_KEY_ALIAS)) {
                            ks.deleteEntry(MASTER_KEY_ALIAS)
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("KEYSTORE_ERROR", e.message ?: e.javaClass.simpleName, null)
            }
        }
    }

    private fun getOrCreateMasterKey(): SecretKey {
        val keyStore = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        val existing = keyStore.getKey(MASTER_KEY_ALIAS, null)
        if (existing is SecretKey) {
            return existing
        }

        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            KEYSTORE_PROVIDER,
        )
        val builder = KeyGenParameterSpec.Builder(
            MASTER_KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            builder.setUnlockedDeviceRequired(false)
        }
        generator.init(builder.build())
        return generator.generateKey()
    }

    private fun writeSecretInternal(key: String, plaintext: ByteArray) {
        val masterKey = getOrCreateMasterKey()
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, masterKey)
        cipher.updateAAD(key.toByteArray(StandardCharsets.UTF_8))
        val iv = cipher.iv
        require(iv.size == GCM_IV_LENGTH) { "Unexpected GCM IV length: ${iv.size}" }
        val ciphertext = cipher.doFinal(plaintext)
        val combined = ByteArray(GCM_IV_LENGTH + ciphertext.size)
        System.arraycopy(iv, 0, combined, 0, GCM_IV_LENGTH)
        System.arraycopy(ciphertext, 0, combined, GCM_IV_LENGTH, ciphertext.size)
        val encoded = Base64.encodeToString(combined, Base64.NO_WRAP)
        combined.fill(0)
        if (!prefs.edit().putString(key, encoded).commit()) {
            throw IllegalStateException("Failed to commit wrapped key to SharedPreferences.")
        }
    }

    private fun readSecretInternal(key: String): ByteArray? {
        val encoded = prefs.getString(key, null) ?: return null
        val combined = Base64.decode(encoded, Base64.NO_WRAP)
        if (combined.size <= GCM_IV_LENGTH) {
            return null
        }
        val iv = combined.copyOfRange(0, GCM_IV_LENGTH)
        val ciphertext = combined.copyOfRange(GCM_IV_LENGTH, combined.size)
        val masterKey = getOrCreateMasterKey()
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, masterKey, GCMParameterSpec(GCM_TAG_BITS, iv))
        cipher.updateAAD(key.toByteArray(StandardCharsets.UTF_8))
        return cipher.doFinal(ciphertext)
    }
}
