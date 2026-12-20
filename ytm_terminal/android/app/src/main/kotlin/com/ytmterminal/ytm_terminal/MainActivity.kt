package com.ytmterminal.ytm_terminal

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.core.content.FileProvider
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import java.security.MessageDigest
import java.util.Locale
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : AudioServiceActivity() {
    private val updaterChannel = "com.ytmterminal/updater"
    private val securityChannel = "com.ytmterminal/security"

    private val keystoreProvider = "AndroidKeyStore"
    private val keyAlias = "ytm_terminal_google_sync_key"
    private val prefsName = "ytm_secure_vault"
    private val gcmTagLengthBits = 128

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, updaterChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "installApk" -> {
                        val path = call.argument<String>("path")
                        val expectedSha256 = call.argument<String>("expectedSha256")
                        if (path.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing APK file path", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val launched = installApk(path, expectedSha256)
                            result.success(launched)
                        } catch (e: Exception) {
                            result.error("INSTALL_ERROR", e.message, null)
                        }
                    }

                    "getPrimaryAbi" -> {
                        val abi = Build.SUPPORTED_ABIS.firstOrNull()?.takeIf { it.isNotBlank() }
                            ?: "arm64-v8a"
                        result.success(abi)
                    }

                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, securityChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "writeSecret" -> {
                        val key = call.argument<String>("key")
                        val value = call.argument<String>("value")
                        if (key.isNullOrBlank() || value == null) {
                            result.error("INVALID_ARGS", "Missing key or value", null)
                            return@setMethodCallHandler
                        }
                        try {
                            writeSecret(key, value)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("VAULT_WRITE_ERROR", e.message, null)
                        }
                    }

                    "readSecret" -> {
                        val key = call.argument<String>("key")
                        if (key.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing key", null)
                            return@setMethodCallHandler
                        }
                        try {
                            result.success(readSecret(key))
                        } catch (e: Exception) {
                            result.error("VAULT_READ_ERROR", e.message, null)
                        }
                    }

                    "deleteSecret" -> {
                        val key = call.argument<String>("key")
                        if (key.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing key", null)
                            return@setMethodCallHandler
                        }
                        try {
                            deleteSecret(key)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("VAULT_DELETE_ERROR", e.message, null)
                        }
                    }

                    "clearAllSecrets" -> {
                        try {
                            clearAllSecrets()
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("VAULT_CLEAR_ERROR", e.message, null)
                        }
                    }

                    "openExternalUrl" -> {
                        val url = call.argument<String>("url")
                        if (url.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing url", null)
                            return@setMethodCallHandler
                        }
                        try {
                            openExternalUrl(url)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("OPEN_URL_ERROR", e.message, null)
                        }
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private fun getOrCreateSecretKey(): SecretKey {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            throw IllegalStateException("Android 6.0+ required for Keystore AES-GCM")
        }
        val keyStore = KeyStore.getInstance(keystoreProvider).apply { load(null) }
        val existing = keyStore.getKey(keyAlias, null) as? SecretKey
        if (existing != null) {
            return existing
        }
        val keyGenerator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            keystoreProvider
        )
        val spec = KeyGenParameterSpec.Builder(
            keyAlias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .build()
        keyGenerator.init(spec)
        return keyGenerator.generateKey()
    }

    private fun securePrefs() = getSharedPreferences(prefsName, Context.MODE_PRIVATE)

    private fun writeSecret(key: String, value: String) {
        val secretKey = getOrCreateSecretKey()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, secretKey)
        val iv = cipher.iv
        val encrypted = cipher.doFinal(value.toByteArray(StandardCharsets.UTF_8))
        val encoded = "${Base64.encodeToString(iv, Base64.NO_WRAP)}:${
            Base64.encodeToString(encrypted, Base64.NO_WRAP)
        }"
        if (!securePrefs().edit().putString(key, encoded).commit()) {
            throw IllegalStateException("Failed to persist secret to secure vault")
        }
    }

    private fun readSecret(key: String): String? {
        val stored = securePrefs().getString(key, null) ?: return null
        val parts = stored.split(":", limit = 2)
        if (parts.size != 2) {
            return null
        }
        return try {
            val iv = Base64.decode(parts[0], Base64.NO_WRAP)
            val encrypted = Base64.decode(parts[1], Base64.NO_WRAP)
            val secretKey = getOrCreateSecretKey()
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            val spec = GCMParameterSpec(gcmTagLengthBits, iv)
            cipher.init(Cipher.DECRYPT_MODE, secretKey, spec)
            val decrypted = cipher.doFinal(encrypted)
            String(decrypted, StandardCharsets.UTF_8)
        } catch (_: Exception) {
            null
        }
    }

    private fun deleteSecret(key: String) {
        if (!securePrefs().edit().remove(key).commit()) {
            throw IllegalStateException("Failed to remove secret from secure vault")
        }
    }

    private fun clearAllSecrets() {
        if (!securePrefs().edit().clear().commit()) {
            throw IllegalStateException("Failed to clear secure vault")
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val keyStore = KeyStore.getInstance(keystoreProvider).apply { load(null) }
            if (keyStore.containsAlias(keyAlias)) {
                keyStore.deleteEntry(keyAlias)
            }
        }
    }

    private fun openExternalUrl(url: String) {
        val uri = Uri.parse(url.trim())
        val scheme = uri.scheme?.lowercase()
        if (scheme != "https" || uri.host.isNullOrBlank()) {
            throw IllegalArgumentException("Only valid https:// URLs are allowed")
        }
        val intent = Intent(Intent.ACTION_VIEW, uri).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(intent)
    }

    private fun installApk(filePath: String, expectedSha256: String? = null): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            val settingsIntent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:$packageName")
            ).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(settingsIntent)
            return false
        }

        val updatesDir = File(cacheDir, "updates").canonicalFile
        val updatesDirPrefix = if (updatesDir.path.endsWith(File.separator)) {
            updatesDir.path
        } else {
            updatesDir.path + File.separator
        }
        val apkFile = File(filePath).canonicalFile
        if (!apkFile.path.startsWith(updatesDirPrefix)) {
            throw SecurityException("APK path must reside inside the private updates cache directory")
        }
        if (!apkFile.exists() || !apkFile.isFile) {
            throw IllegalArgumentException("APK file not found or not a regular file")
        }
        if (!apkFile.name.lowercase(Locale.ROOT).endsWith(".apk")) {
            throw IllegalArgumentException("Only .apk files may be installed")
        }

        if (!expectedSha256.isNullOrBlank()) {
            val normalizedExpected = expectedSha256
                .trim()
                .lowercase(Locale.ROOT)
                .removePrefix("sha256:")
                .trim()
            if (!Regex("^[0-9a-f]{64}$").matches(normalizedExpected)) {
                throw IllegalArgumentException("Invalid expected SHA-256 format")
            }
            val expectedBytes = hexToBytes(normalizedExpected)
            val actualBytes = computeSha256(apkFile)
            if (!MessageDigest.isEqual(actualBytes, expectedBytes)) {
                throw SecurityException("APK SHA-256 verification failed before install")
            }
        }

        val archiveInfo = packageManager.getPackageArchiveInfo(apkFile.path, 0)
            ?: throw SecurityException("Unable to parse APK archive metadata")
        if (archiveInfo.packageName != packageName) {
            throw SecurityException(
                "APK package name mismatch: expected $packageName, got ${archiveInfo.packageName}"
            )
        }

        val apkUri = FileProvider.getUriForFile(
            this,
            "${applicationContext.packageName}.fileprovider",
            apkFile
        )

        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(apkUri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (installIntent.resolveActivity(packageManager) == null) {
            throw IllegalStateException("No Android package installer activity available")
        }
        startActivity(installIntent)
        return true
    }

    private fun computeSha256(file: File): ByteArray {
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(8192)
        FileInputStream(file).use { input ->
            while (true) {
                val read = input.read(buffer)
                if (read <= 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest()
    }

    private fun hexToBytes(hex: String): ByteArray {
        val result = ByteArray(hex.length / 2)
        var i = 0
        while (i < hex.length) {
            result[i / 2] = hex.substring(i, i + 2).toInt(16).toByte()
            i += 2
        }
        return result
    }
}
