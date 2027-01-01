package com.follow.clash.plugins

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal class PartyDavStore(context: Context) {
    private val file = AtomicFile(File(context.noBackupFilesDir, "party-dav.gcm"))
    private val alias = "flclash-party-dav-v1"

    private fun keyStore(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun key(create: Boolean): SecretKey {
        check(Build.VERSION.SDK_INT >= 23)
        val store = keyStore()
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        check(create)
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(
                KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build(),
            )
            generateKey()
        }
    }

    @Synchronized
    fun save(value: String) {
        val bytes = value.toByteArray(Charsets.UTF_8)
        require(bytes.size <= 32 * 1024)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key(true))
        val iv = cipher.iv
        check(iv.size == 12)
        val encrypted = cipher.doFinal(bytes)
        val stream = file.startWrite()
        try {
            stream.write(byteArrayOf(1))
            stream.write(iv)
            stream.write(encrypted)
            file.finishWrite(stream)
        } catch (error: Exception) {
            file.failWrite(stream)
            throw error
        } finally {
            bytes.fill(0)
        }
    }

    @Synchronized
    fun load(): String? {
        if (!file.baseFile.exists()) return null
        check(file.baseFile.length() in 29..(32 * 1024 + 29))
        val blob = file.readFully()
        check(blob[0] == 1.toByte() && blob.size in 29..(32 * 1024 + 29))
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(false), GCMParameterSpec(128, blob.copyOfRange(1, 13)))
        return cipher.doFinal(blob, 13, blob.size - 13).toString(Charsets.UTF_8)
    }

    @Synchronized
    fun clear() {
        file.delete()
        if (Build.VERSION.SDK_INT >= 23) keyStore().deleteEntry(alias)
    }
}
