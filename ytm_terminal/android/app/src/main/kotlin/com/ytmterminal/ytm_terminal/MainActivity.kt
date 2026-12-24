package com.ytmterminal.ytm_terminal

import android.app.Activity
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.MediaStore
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.core.content.FileProvider
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : AudioServiceActivity() {
    private val updaterChannel = "com.ytmterminal/updater"
    private val securityChannel = "com.ytmterminal/security"
    private val backupChannel = "com.ytmterminal/backup"
    private val intentsChannelName = "com.ytmterminal/intents"

    private val keystoreProvider = "AndroidKeyStore"
    private val keyAlias = "ytm_terminal_google_sync_key"
    private val prefsName = "ytm_secure_vault"
    private val gcmTagLengthBits = 128
    private val maxBackupBytes = 5 * 1024 * 1024
    private val backupFileName = "ytm_library_backup.json"
    private val backupSubDir = "YTM_Terminal"
    private val pickBackupRequestCode = 0x5954

    private val allowedYoutubeHosts = setOf(
        "youtube.com",
        "www.youtube.com",
        "m.youtube.com",
        "music.youtube.com",
        "youtu.be"
    )
    private val videoIdRegex = Regex("^[A-Za-z0-9_-]{6,32}$")
    private val httpsUrlRegex = Regex("https://[^\\s<>\"'\\)\\]]+", RegexOption.IGNORE_CASE)
    private val controlCharsRegex = Regex("[\\x00-\\x1f\\x7f]")

    private var intentsChannel: MethodChannel? = null
    private var pendingVideoId: String? = null
    private var pendingBackupPickResult: MethodChannel.Result? = null
    private var activeBackupPickReplied: AtomicBoolean? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) {
            extractYoutubeVideoIdFromIntent(intent)?.let { videoId ->
                pendingVideoId = videoId
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val videoId = extractYoutubeVideoIdFromIntent(intent) ?: return
        val channel = intentsChannel
        if (channel != null) {
            try {
                channel.invokeMethod("onVideoId", videoId)
            } catch (_: Exception) {
                pendingVideoId = videoId
            }
        } else {
            pendingVideoId = videoId
        }
    }

    override fun onDestroy() {
        val callback = pendingBackupPickResult
        val replied = activeBackupPickReplied
        pendingBackupPickResult = null
        activeBackupPickReplied = null
        if (callback != null && (replied == null || replied.compareAndSet(false, true))) {
            callback.error(
                "ACTIVITY_DESTROYED",
                "Activity destroyed before backup selection completed",
                null
            )
        }
        intentsChannel = null
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != pickBackupRequestCode) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val callback = pendingBackupPickResult ?: return
        val replied = activeBackupPickReplied ?: AtomicBoolean(false)
        pendingBackupPickResult = null
        activeBackupPickReplied = null
        if (resultCode != Activity.RESULT_OK) {
            if (replied.compareAndSet(false, true)) {
                callback.success(null)
            }
            return
        }
        val uri = data?.data
        if (uri == null) {
            if (replied.compareAndSet(false, true)) {
                callback.success(null)
            }
            return
        }
        Thread {
            try {
                val stream = contentResolver.openInputStream(uri)
                val jsonText = if (stream == null) {
                    null
                } else {
                    stream.use { readBoundedUtf8(it) }
                }
                runOnUiThread {
                    if (replied.compareAndSet(false, true)) {
                        callback.success(jsonText)
                    }
                }
            } catch (e: Exception) {
                runOnUiThread {
                    if (replied.compareAndSet(false, true)) {
                        callback.error("BACKUP_PICK_READ_ERROR", e.message, null)
                    }
                }
            }
        }.start()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        intentsChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, intentsChannelName)
            .also { channel ->
                channel.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "getInitialVideoId" -> {
                            val id = pendingVideoId
                            pendingVideoId = null
                            result.success(id)
                        }

                        else -> result.notImplemented()
                    }
                }
            }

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

                    "checkApkSignatureMatch" -> {
                        val path = call.argument<String>("path")
                        if (path.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing APK file path", null)
                            return@setMethodCallHandler
                        }
                        try {
                            result.success(checkApkSignatureMatch(path))
                        } catch (e: Exception) {
                            result.error("SIG_CHECK_ERROR", e.message, null)
                        }
                    }

                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, backupChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "saveLibraryBackup" -> {
                        val jsonText = call.argument<String>("jsonText")
                        if (jsonText == null) {
                            result.error("INVALID_ARGS", "Missing jsonText", null)
                            return@setMethodCallHandler
                        }
                        try {
                            result.success(saveLibraryBackup(jsonText))
                        } catch (e: Exception) {
                            result.error("BACKUP_WRITE_ERROR", e.message, null)
                        }
                    }

                    "readLibraryBackup" -> {
                        try {
                            result.success(readLibraryBackup())
                        } catch (e: Exception) {
                            result.error("BACKUP_READ_ERROR", e.message, null)
                        }
                    }

                    "hasLibraryBackup" -> {
                        try {
                            result.success(hasLibraryBackup())
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    }

                    "pickLibraryBackup" -> {
                        if (pendingBackupPickResult != null) {
                            result.error(
                                "PICK_IN_PROGRESS",
                                "A backup file picker request is already active",
                                null
                            )
                            return@setMethodCallHandler
                        }
                        val pickIntent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            putExtra(
                                Intent.EXTRA_MIME_TYPES,
                                arrayOf("application/json", "text/plain")
                            )
                        }
                        pendingBackupPickResult = result
                        activeBackupPickReplied = AtomicBoolean(false)
                        try {
                            startActivityForResult(pickIntent, pickBackupRequestCode)
                        } catch (e: Exception) {
                            val replied = activeBackupPickReplied
                            pendingBackupPickResult = null
                            activeBackupPickReplied = null
                            if (replied == null || replied.compareAndSet(false, true)) {
                                result.error("PICK_LAUNCH_ERROR", e.message, null)
                            }
                        }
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

    private fun extractYoutubeVideoIdFromIntent(intent: Intent?): String? {
        if (intent == null) return null
        return when (intent.action) {
            Intent.ACTION_VIEW -> intent.data?.let { extractYoutubeVideoIdFromUri(it) }
            Intent.ACTION_SEND -> {
                val mime = intent.type?.lowercase(Locale.ROOT)?.trim()
                if (mime != null && !mime.startsWith("text/plain")) {
                    return null
                }
                val rawText = intent.getStringExtra(Intent.EXTRA_TEXT) ?: return null
                val bounded = if (rawText.length > 4096) rawText.substring(0, 4096) else rawText
                for (match in httpsUrlRegex.findAll(bounded)) {
                    val videoId = extractYoutubeVideoIdFromString(match.value)
                    if (videoId != null) {
                        return videoId
                    }
                }
                null
            }

            else -> null
        }
    }

    private fun extractYoutubeVideoIdFromString(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() || controlCharsRegex.containsMatchIn(trimmed)) {
            return null
        }
        if (!trimmed.lowercase(Locale.ROOT).startsWith("https://")) {
            return null
        }
        return try {
            extractYoutubeVideoIdFromUri(Uri.parse(trimmed))
        } catch (_: Exception) {
            null
        }
    }

    private fun extractYoutubeVideoIdFromUri(uri: Uri): String? {
        val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
        if (scheme != "https") return null
        if (!uri.userInfo.isNullOrEmpty()) return null
        val authority = uri.encodedAuthority ?: return null
        if (authority.contains("@")) return null
        if (uri.port != -1 && uri.port != 443) return null
        val host = uri.host?.lowercase(Locale.ROOT)?.trimEnd('.') ?: return null
        if (host !in allowedYoutubeHosts) return null

        val candidate: String? = if (host == "youtu.be") {
            val segments = uri.pathSegments.filter { it.isNotEmpty() }
            if (segments.size == 1) segments[0].trim() else null
        } else {
            val path = uri.path ?: ""
            when {
                path == "/watch" -> uri.getQueryParameter("v")?.trim()
                path.startsWith("/shorts/") || path.startsWith("/live/") -> {
                    val segments = uri.pathSegments.filter { it.isNotEmpty() }
                    if (segments.size >= 2) segments[1].trim() else null
                }

                else -> null
            }
        }
        return if (candidate != null && videoIdRegex.matches(candidate)) {
            candidate
        } else {
            null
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

    private fun resolveConfinedApkFile(filePath: String): File {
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
            throw IllegalArgumentException("Only .apk files may be processed")
        }
        return apkFile
    }

    private fun checkApkSignatureMatch(filePath: String): Map<String, Any> {
        val apkFile = resolveConfinedApkFile(filePath)
        val installedCerts = getInstalledSigningCerts()
        val (archivePackage, apkCerts) = getArchiveSigningCerts(apkFile.path)
        val packageMatches = archivePackage == packageName
        val matches = packageMatches &&
            installedCerts.isNotEmpty() &&
            apkCerts.isNotEmpty() &&
            installedCerts.intersect(apkCerts).isNotEmpty()
        val installedPrefix = installedCerts.firstOrNull()?.take(16) ?: ""
        val apkPrefix = apkCerts.firstOrNull()?.take(16) ?: ""
        return mapOf(
            "matches" to matches,
            "installedCert" to installedPrefix,
            "apkCert" to apkPrefix,
            "packageMatches" to packageMatches
        )
    }

    private fun getInstalledSigningCerts(): Set<String> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val info = packageManager.getPackageInfo(
                packageName,
                PackageManager.GET_SIGNING_CERTIFICATES
            )
            val certs = extractSigningCertsApi28(info)
            if (certs.isNotEmpty()) return certs
        }
        return getLegacyInstalledSigningCerts()
    }

    @Suppress("DEPRECATION")
    private fun getLegacyInstalledSigningCerts(): Set<String> {
        val info = packageManager.getPackageInfo(packageName, PackageManager.GET_SIGNATURES)
        return hashSignatures(info.signatures)
    }

    private fun getArchiveSigningCerts(apkPath: String): Pair<String?, Set<String>> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val info = packageManager.getPackageArchiveInfo(
                apkPath,
                PackageManager.GET_SIGNING_CERTIFICATES
            ) ?: throw SecurityException("Unable to parse APK archive metadata")
            val certs = extractSigningCertsApi28(info)
            if (certs.isNotEmpty()) {
                return Pair(info.packageName, certs)
            }
            @Suppress("DEPRECATION")
            val legacyInfo = packageManager.getPackageArchiveInfo(
                apkPath,
                PackageManager.GET_SIGNATURES
            ) ?: info
            @Suppress("DEPRECATION")
            return Pair(legacyInfo.packageName, hashSignatures(legacyInfo.signatures))
        }
        @Suppress("DEPRECATION")
        val legacyInfo = packageManager.getPackageArchiveInfo(
            apkPath,
            PackageManager.GET_SIGNATURES
        ) ?: throw SecurityException("Unable to parse APK archive metadata")
        @Suppress("DEPRECATION")
        return Pair(legacyInfo.packageName, hashSignatures(legacyInfo.signatures))
    }

    private fun extractSigningCertsApi28(info: PackageInfo): Set<String> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return emptySet()
        val signingInfo = info.signingInfo ?: return emptySet()
        val signers = if (signingInfo.hasMultipleSigners()) {
            signingInfo.apkContentsSigners
        } else {
            signingInfo.signingCertificateHistory
        }
        return hashSignatures(signers)
    }

    private fun hashSignatures(signatures: Array<Signature>?): Set<String> {
        if (signatures.isNullOrEmpty()) return emptySet()
        val result = LinkedHashSet<String>()
        for (sig in signatures) {
            val digest = MessageDigest.getInstance("SHA-256").digest(sig.toByteArray())
            result.add(bytesToHex(digest))
        }
        return result
    }

    private fun saveLibraryBackup(jsonText: String): Boolean {
        val bytes = jsonText.toByteArray(StandardCharsets.UTF_8)
        if (bytes.size > maxBackupBytes) {
            throw IllegalArgumentException("Backup payload exceeds 5 MiB limit")
        }
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            saveLibraryBackupMediaStore(bytes)
        } else {
            saveLibraryBackupLegacy(bytes)
        }
    }

    private fun readLibraryBackup(): String? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            readLibraryBackupMediaStore()
        } else {
            readLibraryBackupLegacy()
        }
    }

    private fun hasLibraryBackup(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            hasLibraryBackupMediaStore()
        } else {
            val file = legacyBackupFile() ?: return false
            file.exists() && file.isFile && file.length() <= maxBackupBytes
        }
    }

    private fun backupRelativePathWithSlash(): String =
        "${Environment.DIRECTORY_DOWNLOADS}/$backupSubDir/"

    private fun backupRelativePathNoSlash(): String =
        "${Environment.DIRECTORY_DOWNLOADS}/$backupSubDir"

    private fun queryBackupUrisMediaStore(): List<Uri> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return emptyList()
        val uris = mutableListOf<Uri>()
        val projection = arrayOf(MediaStore.MediaColumns._ID)
        val selection =
            "${MediaStore.MediaColumns.DISPLAY_NAME} = ? AND (" +
                "${MediaStore.MediaColumns.RELATIVE_PATH} = ? OR " +
                "${MediaStore.MediaColumns.RELATIVE_PATH} = ?)"
        val selectionArgs = arrayOf(
            backupFileName,
            backupRelativePathWithSlash(),
            backupRelativePathNoSlash()
        )
        val sortOrder = "${MediaStore.MediaColumns.DATE_MODIFIED} DESC"
        contentResolver.query(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI,
            projection,
            selection,
            selectionArgs,
            sortOrder
        )?.use { cursor ->
            val idIdx = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
            while (cursor.moveToNext()) {
                val id = cursor.getLong(idIdx)
                uris.add(
                    ContentUris.withAppendedId(MediaStore.Downloads.EXTERNAL_CONTENT_URI, id)
                )
            }
        }
        return uris
    }

    private fun saveLibraryBackupMediaStore(bytes: ByteArray): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        val existingUris = try {
            queryBackupUrisMediaStore()
        } catch (_: Exception) {
            emptyList()
        }

        // Prefer updating our existing entry cleanly to avoid (1), (2) duplicates.
        if (existingUris.isNotEmpty()) {
            val primaryUri = existingUris.first()
            try {
                val stream = contentResolver.openOutputStream(primaryUri, "wt")
                if (stream != null) {
                    stream.use { out ->
                        out.write(bytes)
                        out.flush()
                    }
                    // Best-effort cleanup of any duplicate entries owned by this app.
                    for (dup in existingUris.drop(1)) {
                        try {
                            contentResolver.delete(dup, null, null)
                        } catch (_: Exception) {
                        }
                    }
                    return true
                }
            } catch (_: Exception) {
                // Could not overwrite (e.g., owned by a different app UID after reinstall).
                try {
                    contentResolver.delete(primaryUri, null, null)
                } catch (_: Exception) {
                }
            }
        }

        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, backupFileName)
            put(MediaStore.MediaColumns.MIME_TYPE, "application/json")
            put(MediaStore.MediaColumns.RELATIVE_PATH, backupRelativePathNoSlash())
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: return false
        return try {
            val stream = contentResolver.openOutputStream(uri, "wt")
                ?: throw IllegalStateException("Unable to open MediaStore backup output stream")
            stream.use { out ->
                out.write(bytes)
                out.flush()
            }
            val commitValues = ContentValues().apply {
                put(MediaStore.MediaColumns.IS_PENDING, 0)
            }
            contentResolver.update(uri, commitValues, null, null)
            true
        } catch (e: Exception) {
            try {
                contentResolver.delete(uri, null, null)
            } catch (_: Exception) {
            }
            throw e
        }
    }

    private fun readLibraryBackupMediaStore(): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
        val uris = try {
            queryBackupUrisMediaStore()
        } catch (_: Exception) {
            return null
        }
        for (uri in uris) {
            try {
                val stream = contentResolver.openInputStream(uri) ?: continue
                return stream.use { readBoundedUtf8(it) }
            } catch (e: IllegalStateException) {
                throw e
            } catch (_: Exception) {
                continue
            }
        }
        return null
    }

    private fun hasLibraryBackupMediaStore(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        val uris = try {
            queryBackupUrisMediaStore()
        } catch (_: Exception) {
            return false
        }
        for (uri in uris) {
            try {
                contentResolver.openInputStream(uri)?.use { return true }
            } catch (_: Exception) {
                continue
            }
        }
        return false
    }

    private fun legacyBackupFile(): File? {
        val baseDir = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: return null
        return File(File(baseDir, backupSubDir), backupFileName)
    }

    private fun saveLibraryBackupLegacy(bytes: ByteArray): Boolean {
        val target = legacyBackupFile() ?: return false
        val dir = target.parentFile ?: return false
        if (!dir.exists() && !dir.mkdirs()) {
            return false
        }
        val tmp = File(dir, "$backupFileName.tmp")
        FileOutputStream(tmp).use { out ->
            out.write(bytes)
            out.flush()
        }
        if (target.exists() && !target.delete()) {
            tmp.delete()
            return false
        }
        return if (tmp.renameTo(target)) {
            true
        } else {
            tmp.delete()
            false
        }
    }

    private fun readLibraryBackupLegacy(): String? {
        val file = legacyBackupFile() ?: return null
        if (!file.exists() || !file.isFile) return null
        if (file.length() > maxBackupBytes) {
            throw IllegalStateException("Backup payload exceeds 5 MiB limit")
        }
        return FileInputStream(file).use { readBoundedUtf8(it) }
    }

    private fun readBoundedUtf8(input: InputStream): String {
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(8192)
        var total = 0
        while (true) {
            val read = input.read(buffer)
            if (read <= 0) break
            total += read
            if (total > maxBackupBytes) {
                throw IllegalStateException("Backup payload exceeds 5 MiB limit")
            }
            out.write(buffer, 0, read)
        }
        return String(out.toByteArray(), StandardCharsets.UTF_8)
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

        val apkFile = resolveConfinedApkFile(filePath)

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

    private fun bytesToHex(bytes: ByteArray): String {
        val hexChars = CharArray(bytes.size * 2)
        val digits = "0123456789abcdef"
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xFF
            hexChars[i * 2] = digits[v ushr 4]
            hexChars[i * 2 + 1] = digits[v and 0x0F]
        }
        return String(hexChars)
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
