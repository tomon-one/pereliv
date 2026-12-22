package ru.pereliv.blik

import android.app.PendingIntent
import android.content.ContentResolver
import android.content.ContentUris
import android.content.ContentValues
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.provider.MediaStore.MediaColumns.*
import android.system.Os
import android.util.AtomicFile
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

internal enum class MediaAction { WRITE, TRASH, DELETE }

// Только общая папка Music с Android 11. Профиль и проверенная копия остаются внутри приложения.
internal class MediaFiles(private val resolver: ContentResolver, private val dir: File) {
    private val audio by lazy { MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY) }
    private val mark = AtomicFile(File(dir, "pending.json"))
    private val legacyMark = File(dir, "replacing")
    private val legacy get() = !mark.baseFile.exists() && legacyMark.isFile
    private val copy get() = File(dir, if (legacy) "replacing.audio" else "replacement.audio")
    val pending get() = mark.baseFile.exists() || legacyMark.isFile

    fun request(rows: List<JSONObject>, operation: MediaAction): PendingIntent {
        require(rows.size in 1..2000) { "Выбери от 1 до 2000 файлов" }
        if (pending) {
            check(operation == MediaAction.WRITE && rows.size == 1 && rows.first().has("uri")) { "Сначала заверши прерванную запись" }
            return MediaStore.createWriteRequest(resolver, listOf(Uri.parse(rows.first().getString("uri"))))
        }
        val uris = HashMap<String, Uri>()
        // Один запрос на группу вместо отдельного обращения к медиатеке на каждый трек.
        for (group in rows.chunked(400)) {
            val paths = group.map { it.getString("path") }.toTypedArray()
            resolver.query(audio, arrayOf(_ID, DATA), "$DATA IN (${paths.joinToString { "?" }})", paths, null)?.use {
                while (it.moveToNext()) uris[it.getString(1)] = ContentUris.withAppendedId(audio, it.getLong(0))
            }
        }
        val selected = rows.map { row ->
            val path = row.getString("path")
            val uri = uris[path] ?: error("Нет в медиатеке: ${File(path).name}")
            row.put("uri", uri.toString())
            uri
        }
        if (operation != MediaAction.WRITE) {
            val row = rows.single()
            val path = row.getString("path")
            Native.mediaTarget(path, row.getString("stamp"), File(path).nameWithoutExtension)
        }
        return when (operation) {
            MediaAction.WRITE -> MediaStore.createWriteRequest(resolver, selected)
            MediaAction.TRASH -> MediaStore.createTrashRequest(resolver, selected, true)
            MediaAction.DELETE -> MediaStore.createDeleteRequest(resolver, selected)
        }
    }

    private fun path(uri: Uri): String = resolver.query(uri, arrayOf(DATA), null, null, null)?.use {
        if (it.moveToFirst()) it.getString(0) else null
    } ?: error("Файл исчез из медиатеки")

    fun save(rows: List<JSONObject>, prepare: ((String?) -> String)?): String {
        check(!pending) { "Сначала заверши прерванную запись" }
        dir.mkdirs()
        if (copy.exists()) check(copy.delete()) { "Не удалось освободить место для копии" }
        val errors = JSONArray()
        val accepted = rows.filter { row ->
            try {
                val dest = Native.mediaTarget(row.getString("path"), row.getString("stamp"), row.getString("stem"))
                row.put("to", dest)
                true
            } catch (e: Exception) {
                if (prepare != null) throw e
                errors.put("${row.getString("path")}: ${e.reason()}")
                false
            }
        }
        val edit = prepare?.invoke(copy.path)?.let { JSONObject(it).optJSONObject("edit") }
        if (edit == null && accepted.all { it.getString("path") == it.getString("to") }) {
            return JSONObject().put("moved", JSONObject()).put("errors", errors).toString()
        }
        val plan = JSONObject().put("rows", JSONArray(accepted)).put("edit", edit)
        val out = mark.startWrite()
        try {
            out.write(plan.toString().toByteArray())
            mark.finishWrite(out)
        } catch (e: Exception) {
            mark.failWrite(out)
            throw e
        }
        check(pending) { "Не удалось сохранить данные для восстановления" }
        return apply(plan, false, errors)
    }

    fun recovery(): JSONObject {
        if (!legacy) return mark.openRead().bufferedReader().use { JSONObject(it.readText()) }
        val file = File(legacyMark.readText())
        val music = android.os.Environment.getExternalStoragePublicDirectory(android.os.Environment.DIRECTORY_MUSIC)
        check(file.isFile && file.canonicalFile.toPath().startsWith(music.canonicalFile.toPath())) {
            "Исходный файл в Music недоступен. Копия сохранена"
        }
        check(copy.length() > 0) { "Не найдена копия для восстановления" }
        val uri = if (Build.VERSION.SDK_INT < 30) Uri.fromFile(file) else {
            resolver.query(audio, arrayOf(_ID), "$DATA = ?", arrayOf(file.path), null)?.use {
                if (it.moveToFirst()) ContentUris.withAppendedId(audio, it.getLong(0)) else null
            } ?: error("Файл ещё не в медиатеке. Копия сохранена")
        }
        val row = JSONObject().put("path", file.path).put("to", file.path).put("uri", uri.toString())
        val edit = JSONObject().put("path", file.path).put("before", JSONObject(Native.stamp(file.path)))
            .put("after", Native.stamp(copy.path))
        return JSONObject().put("rows", JSONArray().put(row)).put("edit", edit)
    }

    fun finish() {
        val saved = copy
        if (legacy) check(legacyMark.delete()) { "Не удалось убрать метку восстановления" }
        else mark.delete()
        if (saved.exists()) check(saved.delete()) { "Не удалось убрать копию" }
    }

    // До обрезки проверяем версию оригинала. При повторе допустим только записанный префикс
    // нашей копии в том же файле. Чужую правку после прерывания не заменяем.
    private fun install(uri: Uri, file: String, edit: JSONObject, recovering: Boolean) {
        val before = edit.getJSONObject("before")
        check(Native.stamp(copy.path) == edit.getString("after")) { "Копия изменилась" }
        val now = JSONObject(Native.stamp(file))
        val unchanged = now.toString() == before.toString()
        check(unchanged || recovering && now.getLong("inode") == before.getLong("inode") &&
            now.getLong("device") == before.getLong("device")) { "Файл изменился" }
        val direct = Build.VERSION.SDK_INT < 30 && legacy
        if (!direct) check(path(uri) == file) { "Путь в медиатеке изменился" }
        val descriptor = if (direct) ParcelFileDescriptor.open(File(file), ParcelFileDescriptor.MODE_READ_WRITE)
            else resolver.openFileDescriptor(uri, "rw")
        val writtenFile = descriptor?.use { handle ->
            val fd = handle.fileDescriptor
            val stat = Os.fstat(fd)
            check(stat.st_size == now.getLong("size") && Native.stamp(file) == now.toString()) { "Файл изменился" }
            copy.inputStream().buffered().use { input ->
                val buffer = ByteArray(64 * 1024)
                // У 0.1.1 нет снимка до записи. Можно только дописать совпадающий префикс.
                if (unchanged && !legacy) {
                    Os.ftruncate(fd, 0)
                } else {
                    val part = ByteArray(buffer.size)
                    var left = stat.st_size
                    while (left > 0) {
                        val n = Os.read(fd, part, 0, minOf(part.size.toLong(), left).toInt())
                        check(n > 0 && input.read(buffer, 0, n) == n && (0 until n).all { part[it] == buffer[it] }) {
                            "После прерывания файл изменился. Копия сохранена"
                        }
                        left -= n
                    }
                }
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    var offset = 0
                    while (offset < n) {
                        val written = Os.write(fd, buffer, offset, n - offset)
                        check(written > 0) { "Запись прервалась" }
                        offset += written
                    }
                }
                Os.fsync(fd)
                Os.fstat(fd).also { check(it.st_size == copy.length()) { "Записана только часть файла" } }
            }
        } ?: error("Нет доступа к файлу")
        // После закрытия MediaStore кэш FUSE иногда ещё отдаёт прежний размер и дату.
        // В обычном случае хватает одного stat. Не публикуем старую версию в библиотеке.
        var wait = 10L
        while (true) {
            val visible = Os.stat(file)
            if (visible.st_size == writtenFile.st_size && visible.st_mtim == writtenFile.st_mtim) break
            check(wait <= 1280) { "Android ещё не обновил файл. Копия сохранена" }
            Thread.sleep(wait)
            wait *= 2
        }
        edit.put("after", JSONObject(Native.stamp(file)))
    }

    private fun rename(uri: Uri, from: String, to: String) {
        fun update(name: String) {
            val values = ContentValues().apply { put(DISPLAY_NAME, name) }
            check(resolver.update(uri, values, null, null) == 1) { "Система не сменила имя" }
        }
        if (!from.equals(to, ignoreCase = true)) return update(File(to).name)
        // Android 13 отвечает успехом на смену регистра, оставляя прежнее имя.
        // Меняем имя через свободное промежуточное, сохраняя тот же URI.
        val source = File(from)
        val middle = File(source.parentFile, "pereliv-${java.util.UUID.randomUUID()}.${source.extension}")
        check(!middle.exists()) { "Промежуточное имя занято" }
        update(middle.name)
        try {
            check(path(uri) == middle.path && !File(to).exists()) { "Имя занято" }
            update(File(to).name)
        } catch (e: Exception) {
            if (path(uri) == middle.path) update(source.name)
            throw e
        }
    }

    fun apply(plan: JSONObject, recovering: Boolean, errors: JSONArray = JSONArray()): String {
        val rows = plan.getJSONArray("rows")
        val edit = plan.optJSONObject("edit")
        val moved = JSONObject()
        for (i in 0 until rows.length()) {
            val row = rows.getJSONObject(i)
            val from = row.getString("path")
            val uri = Uri.parse(row.getString("uri"))
            val to = row.getString("to")
            // После закрытия дескриптора Android асинхронно индексирует прежний путь.
            // Поэтому сначала меняем имя, затем пишем теги через тот же URI.
            var actual = from
            if (from != to) {
                try {
                    if (!recovering) {
                        Native.mediaTarget(from, row.getString("stamp"), row.getString("stem"))
                        check(path(uri) == from) { "Путь в медиатеке изменился" }
                        rename(uri, from, to)
                    }
                    actual = path(uri)
                    if (actual != from) {
                        if (edit == null) check(Native.stamp(actual) == row.getString("stamp")) {
                            "Переименованный файл изменился"
                        }
                        moved.put(from, actual)
                    }
                    check(actual == to) { "Система оставила имя «${File(actual).name}»" }
                } catch (e: Exception) {
                    errors.put("$from: ${e.reason()}")
                    if (edit != null) {
                        actual = path(uri)
                        if (actual != from) moved.put(from, actual)
                    }
                }
            }
            if (edit != null) install(uri, actual, edit, recovering)
        }
        return JSONObject().put("moved", moved).put("edit", edit ?: JSONObject.NULL).put("errors", errors).toString()
    }
}
