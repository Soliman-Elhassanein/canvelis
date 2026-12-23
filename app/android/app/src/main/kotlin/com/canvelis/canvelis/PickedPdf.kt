package com.canvelis.canvelis

import android.content.Context
import android.net.Uri
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import java.io.File
import java.io.FileNotFoundException

class PickedPdf(private val context: Context) {
    fun open(uri: Uri): Map<String, Any> {
        val (name, size) = nameAndSize(uri)
        val real = runCatching { realFile(uri) }.getOrNull()
        if (real != null && real.isFile && real.canRead() && real.canWrite() && real.length() == size) {
            return mapOf("path" to real.path, "mayEdit" to true)
        }
        val folder = File(context.cacheDir, "pdf-import")
        folder.deleteRecursively()
        folder.mkdirs()
        val copy = File(folder, File(name).name.ifBlank { "PDF.pdf" })
        val stream = context.contentResolver.openInputStream(uri) ?: throw FileNotFoundException(uri.toString())
        stream.use { input -> copy.outputStream().use(input::copyTo) }
        return mapOf("path" to copy.path, "mayEdit" to false)
    }

    private fun nameAndSize(uri: Uri): Pair<String, Long> {
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        context.contentResolver.query(uri, columns, null, null, null)?.use {
            if (it.moveToFirst()) {
                return (it.getString(0) ?: "") to if (it.isNull(1)) -1L else it.getLong(1)
            }
        }
        return "" to -1L
    }

    private fun realFile(uri: Uri): File? {
        if (!DocumentsContract.isDocumentUri(context, uri)) return null
        val (kind, rest) = DocumentsContract.getDocumentId(uri).split(":", limit = 2)
            .takeIf { it.size == 2 } ?: return null
        return when (uri.authority) {
            "com.android.externalstorage.documents" ->
                if (kind == "primary") File(Environment.getExternalStorageDirectory(), rest)
                else File("/storage/$kind", rest)
            "com.android.providers.downloads.documents" ->
                if (kind == "raw") File(rest) else mediaFile(rest)
            "com.android.providers.media.documents" -> mediaFile(rest)
            else -> null
        }
    }

    private fun mediaFile(id: String): File? {
        val row = MediaStore.Files.getContentUri("external", id.toLongOrNull() ?: return null)
        return context.contentResolver.query(row, arrayOf(MediaStore.MediaColumns.DATA), null, null, null)
            ?.use { if (it.moveToFirst()) it.getString(0)?.let(::File) else null }
    }
}
