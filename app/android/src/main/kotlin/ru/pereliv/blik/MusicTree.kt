package ru.pereliv.blik

import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.Environment
import android.provider.DocumentsContract as Documents
import android.provider.DocumentsContract.Document
import org.json.JSONArray
import java.io.File

// Только системная Music во внутреннем хранилище. Идентификаторы других
// поставщиков не являются путями и не подходят для совмещения с MediaStore.
internal object MusicTree {
    private const val authority = "com.android.externalstorage.documents"
    private const val root = "primary:Music"
    private val tree = Documents.buildTreeDocumentUri(authority, root)
    private val music = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC)
    private val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    @Volatile private var resolver: ContentResolver? = null
    @Volatile private var hidden = emptySet<String>()

    fun picker() = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        .putExtra(Documents.EXTRA_INITIAL_URI, Documents.buildDocumentUri(authority, root))
        .addFlags(flags or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or Intent.FLAG_GRANT_PREFIX_URI_PERMISSION)

    fun grant(access: ContentResolver, uri: Uri) {
        require(uri == tree) { ui(R.string.p_music_only) }
        access.takePersistableUriPermission(uri, flags)
    }

    private fun document(path: String) = Documents.buildDocumentUriUsingTree(tree,
        root + path.removePrefix(music.path))

    fun uri(path: String): Uri? = if (path in hidden) document(path) else null

    fun original(uri: Uri): File? {
        if (uri.authority != authority) return null
        val id = runCatching { Documents.getDocumentId(uri) }.getOrNull() ?: return null
        if (!id.startsWith("$root/")) return null
        return File(music, id.substring(root.length + 1)).takeIf { it.path in hidden }
    }

    // Вызов из Rust. Каждый декодер получает независимое смещение и закрывает свой fd.
    fun open(path: String): Int {
        val uri = uri(path) ?: return -1
        return resolver?.openFileDescriptor(uri, "r")?.detachFd() ?: -1
    }

    fun scan(access: ContentResolver) {
        val paths = HashSet<String>()
        if (access.persistedUriPermissions.any { it.uri == tree && it.isReadPermission }) {
            val pending = ArrayDeque<String>()
            pending.add(root)
            val columns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_MIME_TYPE)
            while (pending.isNotEmpty()) {
                val dir = pending.removeLast()
                val children = Documents.buildChildDocumentsUriUsingTree(tree, dir)
                val cursor = access.query(children, columns, null, null, null) ?: error(ui(R.string.p_file_unavailable))
                cursor.use {
                    while (it.moveToNext()) {
                        val id = it.getString(0)
                        if (id.substringBeforeLast('/') != dir) continue
                        val name = id.substringAfterLast('/')
                        if (name.isEmpty() || name.startsWith('.')) continue
                        if (it.getString(1) == Document.MIME_TYPE_DIR) {
                            pending.add(id)
                            continue
                        }
                        when (name.substringAfterLast('.').lowercase()) {
                            "ape", "wv", "wvc", "zvell" -> {
                                val file = File(music, id.substring(root.length + 1))
                                if (!file.canRead()) paths.add(file.path)
                            }
                        }
                    }
                }
            }
        }
        resolver = access
        hidden = paths
        Native.musicDocuments(this, JSONArray(paths).toString())
    }
}
