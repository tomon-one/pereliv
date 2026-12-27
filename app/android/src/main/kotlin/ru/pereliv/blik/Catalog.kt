package ru.pereliv.blik

import android.app.Activity
import android.app.AlertDialog
import android.content.ActivityNotFoundException
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.drawable.GradientDrawable
import android.view.Gravity
import android.widget.ImageView
import android.widget.LinearLayout
import android.net.Uri
import android.view.View
import android.view.ViewGroup
import android.widget.ArrayAdapter
import android.widget.EditText
import android.widget.TextView
import android.widget.Toast
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.URL
import java.util.concurrent.ForkJoinPool
import javax.net.ssl.HttpsURLConnection

// Один открытый диалог. Фоновые ответы не должны открывать страницу после отмены.
internal class Catalog(private val host: Activity, private val player: Playback, private val theme:Look?) {
    @Volatile private var dialog: AlertDialog? = null
    private val canceled get() = http.canceled
    private val http = HttpsRequests()

    fun cancel() {
        http.canceled = true
        dialog?.dismiss()
        dialog = null
        http.disconnect()
    }

    private fun show(builder: AlertDialog.Builder) {
        dialog?.dismiss()
        dialog = builder.setOnCancelListener { cancel() }.setOnDismissListener {
            if (dialog === it) dialog = null
        }.show()
    }

    private fun progress(message: String) {
        show(panelDialog(host,theme).setMessage(message).setNegativeButton(ui(R.string.p_cancel)) { _, _ -> cancel() })
    }

    private fun fail(message: String) {
        cancel()
        Toast.makeText(host, message, Toast.LENGTH_LONG).show()
    }

    private fun session(call: () -> String, ready: (String) -> Unit) {
        player.catalog(call) { result ->
            if (!canceled) result.fold(ready) { fail(it.message?.removePrefix("Rust error: ") ?: ui(R.string.p_search_failed)) }
        }
    }

    private fun fetch(request: JSONObject, image: Boolean = false, ready: (ByteArray) -> Unit) {
        ForkJoinPool.commonPool().execute {
            if (canceled) return@execute
            val data = try {
                if (image) {
                    val bytes = http.read(request, 32 shl 20)
                    if (bytes.isEmpty()) throw java.io.EOFException()
                    Native.catalogCover(bytes)
                } else http.read(request, 512 shl 10)
            } catch (e: Exception) {
                if (image) {
                    host.runOnUiThread {
                        if (!canceled) fail(ui(R.string.p_couldnt_download_the_cover, coverFailure(e)))
                    }
                    return@execute
                }
                ByteArray(0)
            }
            host.runOnUiThread { if (!canceled) ready(data) }
        }
    }

    private fun open(url: String) {
        cancel()
        try {
            host.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
        } catch (_: SecurityException) {
            fail(ui(R.string.p_the_system_blocked_the_link))
        } catch (_: ActivityNotFoundException) {
            fail(ui(R.string.p_no_app_can_open_this_link))
        }
    }

    fun search(artist: String, title: String, fields: List<EditText>? = null, picture: ((ByteArray) -> Unit)? = null) {
        progress(ui(R.string.p_searching_catalogs))
        val shop = fields == null
        session({ Native.catalogSearch(artist, title, shop) }) { raw ->
            val requests = JSONArray(raw)
            val replies = Array(2) { ByteArray(0) }
            var pending = if (requests.isNull(0)) 1 else 2
            for (i in replies.indices) {
                val request = requests.optJSONObject(i) ?: continue
                fetch(request) { bytes ->
                    replies[i] = bytes
                    if (--pending == 0) session({ Native.catalogResults(artist, title, shop, replies[0], replies[1]) }) { result ->
                        if (fields == null) open(result)
                        else choose(JSONObject(result), fields, checkNotNull(picture))
                    }
                }
            }
        }
    }

    private fun choose(result: JSONObject, fields: List<EditText>, picture: (ByteArray) -> Unit) {
        val rows = result.getJSONArray("rows")
        if (rows.length() == 0) return fail(ui(R.string.p_no_matching_tracks_in_the_catalogs))
        val urls = Array(rows.length()) { rows.getJSONObject(it).opt("thumb") as? String ?: "" }
        val pictures = mutableMapOf<String, Bitmap>()
        val dp=host.resources.displayMetrics.density
        fun px(n:Int)=(n*dp).toInt()
        class ResultRow : LinearLayout(host) {
            val art=ImageView(host).apply {
                scaleType=ImageView.ScaleType.CENTER_CROP
                background=GradientDrawable().apply { cornerRadius=6*dp; setColor(theme?.divider ?: 0) }
                clipToOutline=true
            }
            val title=TextView(host).apply {
                textSize=14f
                typeface=android.graphics.Typeface.DEFAULT_BOLD
                maxLines=2
                ellipsize=android.text.TextUtils.TruncateAt.END
            }
            val artist=TextView(host).apply {
                textSize=13f
                maxLines=1
                ellipsize=android.text.TextUtils.TruncateAt.END
            }
            val album=TextView(host).apply {
                textSize=12f
                alpha=.74f
                maxLines=1
                ellipsize=android.text.TextUtils.TruncateAt.END
            }
            val source=TextView(host).apply { textSize=12f; alpha=.74f }
            init {
                gravity=Gravity.CENTER_VERTICAL
                setPadding(px(16),px(8),px(16),px(8))
                addView(art,px(48),px(48))
                val lines=LinearLayout(host).apply { orientation=VERTICAL }
                lines.addView(title)
                lines.addView(artist)
                lines.addView(album)
                lines.addView(source)
                addView(lines,LayoutParams(0,-2,1f).apply { marginStart=px(12) })
            }
        }
        val adapter = object : ArrayAdapter<String>(host, 0, urls) {
            override fun getView(position: Int, recycled: View?, parent: ViewGroup): View {
                val view=recycled as? ResultRow ?: ResultRow()
                val row=rows.getJSONObject(position)
                val title=row.getString("title")
                view.title.text=title
                view.artist.text=row.getString("artist")
                val album=row.opt("album") as? String
                view.album.text=album
                view.album.visibility=if (album==null) View.GONE else View.VISIBLE
                view.source.text=listOfNotNull(row.getString("source"),row.opt("year") as? String).joinToString(" · ")
                val bitmap=pictures[urls[position]]
                if (bitmap==null) view.art.setImageDrawable(NoCover(title,theme?.dark ?: true))
                else view.art.setImageBitmap(bitmap)
                return view
            }
        }
        val hint = if (result.getBoolean("remixes")) ui(R.string.p_only_remixes_and_covers_found) else ui(R.string.p_catalog_matches)
        show(panelDialog(host,theme).setTitle(hint).setAdapter(adapter) { _, i ->
            dialog = null
            http.disconnect()
            val row = rows.getJSONObject(i)
            val album = row.optLong("album_id")
            if (album > 0) {
                progress(ui(R.string.p_loading_release_year))
                session({ Native.catalogDetail(album, "") }) { request ->
                    fetch(JSONObject(request)) { data ->
                        Native.albumYear(data)?.let { row.put("year", it) }
                        apply(row, fields, picture)
                    }
                }
            } else apply(row, fields, picture)
        })
        val list = checkNotNull(dialog)
        for (url in urls.toSet()) {
            if (url.isEmpty()) continue
            player.catalog({ Native.catalogDetail(0, url) }) { reply ->
                if (dialog !== list) return@catalog
                val request = JSONObject(reply.getOrNull() ?: return@catalog)
                ForkJoinPool.commonPool().execute {
                    if (canceled) return@execute
                    val data = try { http.read(request, 512 shl 10) { dialog !== list } } catch (_: IOException) { return@execute }
                    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    BitmapFactory.decodeByteArray(data, 0, data.size, bounds)
                    if (bounds.outWidth !in 1..512 || bounds.outHeight !in 1..512) return@execute
                    val bitmap = BitmapFactory.decodeByteArray(data, 0, data.size) ?: return@execute
                    host.runOnUiThread {
                        if (dialog === list) {
                            pictures[url] = bitmap
                            adapter.notifyDataSetChanged()
                        }
                    }
                }
            }
        }
    }

    private fun apply(row: JSONObject, fields: List<EditText>, picture: (ByteArray) -> Unit) {
        val keys = listOf("title", "artist", "album", "year")
        val changes = keys.indices.filter { !row.isNull(keys[it]) && fields[it].text.toString().trim() != row.getString(keys[it]) }
        val hasCover = !row.isNull("cover")
        val labels = Array(changes.size + if (hasCover) 1 else 0) { i ->
            if (i == changes.size) ui(R.string.p_use_cover)
            else {
                val at = changes[i]
                "${fields[at].contentDescription} — ${row.getString(keys[at])}"
            }
        }
        val selected = BooleanArray(labels.size) { it < changes.size }
        val options = panelDialog(host,theme).setTitle(row.getString("source"))
            .setNegativeButton(ui(R.string.p_cancel), null)
        if (labels.isEmpty()) options.setMessage(ui(R.string.p_tags_already_match))
        else options.setMultiChoiceItems(labels, selected) { _, i, on -> selected[i] = on }
            .setPositiveButton(ui(R.string.p_apply)) { _, _ ->
                fun applyTags() {
                    changes.forEachIndexed { i, at -> if (selected[i]) fields[at].setText(row.getString(keys[at])) }
                    cancel()
                }
                if (hasCover && selected.last()) {
                    progress(ui(R.string.p_loading_cover))
                    session({ Native.catalogDetail(0, row.getString("cover")) }) { request ->
                        fetch(JSONObject(request), image = true) { jpeg ->
                            picture(jpeg)
                            applyTags()
                        }
                    }
                } else applyTags()
            }
        if (!row.isNull("page") && player.showShops) options.setNeutralButton(ui(R.string.p_where_to_buy)) { _, _ -> open(row.getString("page")) }
        show(options)
    }
}

// Тексты сетевых исключений могут включать адреса и параметры запроса.
private class ResponseFailure(val reason: String) : IOException(reason)

private fun coverFailure(error: Exception): String = when (error) {
    is ResponseFailure -> error.reason
    is java.net.SocketTimeoutException -> ui(R.string.cover_timeout)
    is java.net.UnknownHostException -> ui(R.string.cover_dns)
    is javax.net.ssl.SSLException -> ui(R.string.cover_tls)
    is java.io.EOFException, is java.net.ProtocolException -> ui(R.string.cover_incomplete)
    is RuntimeException -> error.reason()
    else -> ui(R.string.cover_connection)
}

internal class MissingRelease : IOException()

internal class HttpsRequests {
    @Volatile var canceled = false
    private val connections = mutableSetOf<HttpsURLConnection>()

    fun disconnect() {
        val active = synchronized(connections) { connections.toList() }
        if (active.isNotEmpty()) ForkJoinPool.commonPool().execute { active.forEach { it.disconnect() } }
    }

    fun read(request: JSONObject, limit: Int, hops: Int = -1, stale: () -> Boolean = { false }): ByteArray {
        val proxy = request.optJSONObject("proxy")?.let {
            Proxy(Proxy.Type.HTTP, InetSocketAddress(it.getString("host"), it.getInt("port")))
        } ?: Proxy.NO_PROXY
        val client = URL(request.getString("url")).openConnection(proxy) as HttpsURLConnection
        synchronized(connections) {
            if (canceled || stale()) throw IOException()
            connections.add(client)
        }
        try {
            client.instanceFollowRedirects = false
            client.connectTimeout = 8000
            client.readTimeout = 15000
            client.useCaches = false
            val status = client.responseCode
            if (hops > 0 && status in listOf(301, 302, 303, 307, 308)) {
                val url = URL(client.url, client.getHeaderField("Location") ?: throw IOException()).toString()
                if (!Native.releaseRedirect(url)) throw IOException(ui(R.string.p_invalid_update_url))
                client.disconnect()
                return read(request.put("url", url), limit, hops - 1, stale)
            }
            if (status == 404 && hops >= 0) throw MissingRelease()
            if (status < 0) throw java.net.ProtocolException()
            if (status != 200) throw ResponseFailure(ui(R.string.p_http_error, status))
            fun tooLarge(): Nothing = throw ResponseFailure(ui(R.string.cover_limit))
            val length = client.contentLengthLong
            if (length > limit) tooLarge()
            client.inputStream.use { input ->
                // При известном размере не накапливать вторую копию картинки.
                if (length >= 0) {
                    val bytes = ByteArray(length.toInt())
                    java.io.DataInputStream(input).readFully(bytes)
                    if (input.read() != -1) throw java.net.ProtocolException()
                    return bytes
                }
                val out = ByteArrayOutputStream()
                val buffer = ByteArray(8192)
                while (!canceled) {
                    val size = input.read(buffer)
                    if (size < 0) return out.toByteArray()
                    if (size > limit - out.size()) tooLarge()
                    out.write(buffer, 0, size)
                }
                throw IOException()
            }
        } finally {
            synchronized(connections) { connections.remove(client) }
            client.disconnect()
        }
    }
}
