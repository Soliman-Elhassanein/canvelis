package com.canvelis.canvelis

import android.content.Context
import android.net.Uri
import android.content.Intent
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.File
import java.io.FileNotFoundException

class PickedPdf(private val context: Context) {
    fun open(uri: Uri): Map<String, Any> {
        val name = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
        val editable = runCatching {
            descriptor(uri).use {
                val file = File("/proc/self/fd/${it.fd}")
                require(file.isFile)
                java.io.RandomAccessFile(file, "rw").use { opened -> require(opened.length() > 0) }
            }
            context.contentResolver.takePersistableUriPermission(uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        }.isSuccess
        val folder = File(context.cacheDir, "pdf-import")
        folder.deleteRecursively()
        folder.mkdirs()
        val copy = File(folder, File(name.orEmpty()).name.takeUnless { it.isBlank() || it == "." || it == ".." } ?: "PDF.pdf")
        val stream = context.contentResolver.openInputStream(uri) ?: throw FileNotFoundException(uri.toString())
        stream.use { input -> copy.outputStream().use(input::copyTo) }
        return mapOf("path" to copy.path, "original" to if (editable) uri.toString() else "")
    }

    private val files = mutableMapOf<String, ParcelFileDescriptor>()

    private fun descriptor(uri: Uri) = context.contentResolver.openFileDescriptor(uri, "rw")
        ?: throw FileNotFoundException(uri.toString())

    fun reopen(uri: Uri): String {
        require(context.contentResolver.persistedUriPermissions.any {
            it.uri == uri && it.isReadPermission && it.isWritePermission
        })
        val file = descriptor(uri)
        val path = "/proc/self/fd/${file.fd}"
        files[path] = file
        return path
    }

    fun close(path: String) {
        files.remove(path)?.close()
    }

    fun dispose() {
        files.values.forEach { it.close() }
        files.clear()
    }
}
