package ru.pereliv.blik

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.*
import android.os.AsyncTask
import android.os.Build
import android.os.Bundle
import android.text.Layout
import android.text.SpannableString
import android.text.Spanned
import android.text.style.AlignmentSpan
import android.util.Log
import android.util.TypedValue
import android.view.View
import android.widget.RemoteViews
import org.json.JSONArray
import java.io.File

class WidgetSquare : PlayerWidget()
class WidgetBar : PlayerWidget()
class WidgetBig : PlayerWidget()

open class PlayerWidget : AppWidgetProvider() {
    companion object {
        @Volatile internal var live: Playback? = null
    }

    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) = refresh(context, ids)
    override fun onDeleted(context: Context, ids: IntArray) = refresh(context, ids, true)
    override fun onAppWidgetOptionsChanged(context: Context, manager: AppWidgetManager, id: Int, options: Bundle) =
        refresh(context, intArrayOf(id))

    @Suppress("DEPRECATION")
    private fun refresh(context: Context, ids: IntArray, deleted: Boolean = false) {
        live?.let { it.widgetsChanged(ids, deleted); return }
        if (deleted) return
        // После перезагрузки показываем последний трек на паузе, не открывая аудиодвижок.
        val result = goAsync()
        val app = context.applicationContext
        AsyncTask.SERIAL_EXECUTOR.execute {
            try {
                if (live != null) return@execute
                val panel = WidgetPanel(app, ids)
                val cache = File(app.cacheDir, "thumbs").path
                val side = app.thumbnailSide
                val covers = mutableMapOf<Long, Bitmap?>()
                panel.show(panel.saved(), false) { item ->
                    covers.getOrPut(item.key) { readThumbnail(item, cache, side) }
                }
            } finally { result.finish() }
        }
    }
}

private data class Size(val w: Int, val h: Int) {
    val layout = when {
        w < 110 || h < 100 && w < 180 || w < 230 && h >= 100 && h < w * 1.6f -> R.layout.widget_cover
        h < 100 -> R.layout.widget_bar
        w < 230 -> R.layout.widget_tall
        else -> R.layout.widget_big
    }
    val count = if (layout == R.layout.widget_big) ((h - 112) / 32).coerceIn(0, 5) else 0
}

private val rowIds = intArrayOf(R.id.q0, R.id.q1, R.id.q2, R.id.q3, R.id.q4)
private val coverIds = intArrayOf(R.id.q0_cover, R.id.q1_cover, R.id.q2_cover, R.id.q3_cover, R.id.q4_cover)
private val titleIds = intArrayOf(R.id.q0_title, R.id.q1_title, R.id.q2_title, R.id.q3_title, R.id.q4_title)

internal class WidgetPanel(private val context: Context, ids: IntArray? = null) {
    private val manager = AppWidgetManager.getInstance(context)
    private val sizes = (ids?.asList() ?: buildList {
        for (kind in listOf("WidgetSquare", "WidgetBar", "WidgetBig")) {
            val component = ComponentName(context, "${context.packageName}.$kind")
            for (id in manager.getAppWidgetIds(component)) add(id)
        }
    }).associateWithTo(mutableMapOf(), ::size)
    private fun size(id: Int): Size {
        val options = manager.getAppWidgetOptions(id)
        return Size(options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 250),
            options.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, 110))
    }

    private fun groups(ids: Collection<Int>) = ids.groupBy { sizes.getValue(it) }.mapValues { it.value.toIntArray() }
    private var groups = groups(sizes.keys)
    val installed get() = sizes.isNotEmpty()

    // Размеры меняются на потоке обложек. Обновить только добавленные или растянутые экземпляры.
    fun resize(ids: IntArray, deleted: Boolean, load: (Track) -> Bitmap?) {
        for (id in ids) if (deleted) sizes.remove(id) else sizes[id] = size(id)
        groups = groups(sizes.keys)
        val json = shown ?: return
        if (!deleted) show(json, running, ids, load)
    }

    private val prefs by lazy { context.getSharedPreferences("widget", Context.MODE_PRIVATE) }
    fun saved() = prefs.getString("rows", "[]") ?: "[]"
    var rows = "[]"
    private var shown: String? = null
    private var running = false
    private val density = context.resources.displayMetrics.density

    fun show(json: String, playing: Boolean, resized: IntArray? = null, load: (Track) -> Bitmap?) {
        val full = resized != null || shown != json
        if (!installed || !full && running == playing) return
        try {
            val list = if (full) JSONArray(json) else null
            for ((size, ids) in if (resized == null) groups else groups(resized.asList())) {
                val v = RemoteViews(context.packageName, size.layout)
                v.button(size.layout, playing)
                if (list != null) {
                    v.fill(size, list, load)
                    manager.updateAppWidget(ids, v)
                } else manager.partiallyUpdateAppWidget(ids, v)
            }
            if (shown != json && saved() != json) prefs.edit().putString("rows", json).apply()
            shown = json
            running = playing
        } catch (e: Exception) {
            Log.w("Блик", "Виджеты не обновились", e)
        }
    }

    private fun control(action: String, row: JSONArray? = null): PendingIntent {
        val intent = Intent(context, Playback::class.java).setAction(action)
        if (row != null) {
            intent.putExtra("at", row.getInt(0)).putExtra("key", row.getLong(1))
            intent.data = android.net.Uri.parse("blik:queue/${row.getInt(0)}/${row.getLong(1)}")
        }
        return PendingIntent.getForegroundService(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
    }

    private fun RemoteViews.button(layout: Int, playing: Boolean) {
        setContentDescription(R.id.play, if (playing) ui(R.string.p_pause) else ui(R.string.p_play))
        if (layout == R.layout.widget_cover) {
            setImageViewResource(R.id.play, if (playing) R.drawable.widget_pause else R.drawable.widget_play)
        } else {
            val circle = playing && layout != R.layout.widget_bar
            setImageViewResource(R.id.play, if (playing) R.drawable.audio_service_pause else R.drawable.audio_service_play_arrow)
            setInt(R.id.play, "setColorFilter", if (circle) 0xff111111.toInt() else context.getColor(R.color.widget_fg))
            setInt(R.id.play, "setBackgroundResource", if (circle) R.drawable.widget_play_bg else 0)
        }
    }

    private fun RemoteViews.fill(size: Size, list: JSONArray, load: (Track) -> Bitmap?) {
        val (w, h) = size
        val current = list.optJSONArray(0)
        val title = current?.optString(2).orEmpty()
        // Заглушка по центру уже в XML. На Android 10 RemoteViews не поддерживает setGravity.
        setTextViewText(R.id.title, if (title.isEmpty()) ui(R.string.widget_nothing) else SpannableString(title).apply {
            setSpan(AlignmentSpan.Standard(Layout.Alignment.ALIGN_NORMAL), 0, length, Spanned.SPAN_PARAGRAPH)
        })
        setTextViewText(R.id.artist, current?.optString(3))
        setViewVisibility(R.id.artist, if (title.isEmpty() || h < 60) View.GONE else View.VISIBLE)
        setOnClickPendingIntent(R.id.cover, PendingIntent.getActivity(context, 0,
            context.playerIntent().addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE))
        setContentDescription(R.id.cover, ui(R.string.p_open_player))
        setOnClickPendingIntent(R.id.play, control("TOGGLE"))
        if (size.layout != R.layout.widget_cover) {
            setOnClickPendingIntent(R.id.prev, control(Action.PREVIOUS.name))
            setOnClickPendingIntent(R.id.next, control(Action.NEXT.name))
            setContentDescription(R.id.prev, ui(R.string.p_previous))
            setContentDescription(R.id.next, ui(R.string.p_widget_next))
        }

        fun art(view: Int, row: JSONArray?, width: Int, height: Int, radius: Int, corners: Int = 15) {
            val bitmap = if (row == null || row.isNull(4)) null else try {
                load(Track(row.getString(2), row.getString(3), row.getString(4), row.getBoolean(5), row.getLong(6)))
            } catch (e: Exception) {
                Log.w("Блик", "Обложка виджета недоступна", e)
                null
            }
            if (bitmap == null) setImageViewResource(view, R.drawable.splash_wave)
            else setImageViewBitmap(view, crop(bitmap, width, height, radius, corners))
        }

        when (size.layout) {
            R.layout.widget_cover -> {
                art(R.id.cover, current, w, h, 22)
                setViewVisibility(R.id.texts, if (w < 110) View.GONE else View.VISIBLE)
                val small = w < 180
                setTextViewTextSize(R.id.title, TypedValue.COMPLEX_UNIT_SP, if (small) 13f else 14f)
                setTextViewTextSize(R.id.artist, TypedValue.COMPLEX_UNIT_SP, if (small) 11f else 12f)
                val edge = ((if (small) 8 else 12) * density).toInt()
                // Низкая обложка делит строку с кнопкой в правом верхнем углу.
                val end = if (h < 88) (42 * density).toInt() else edge
                setViewPadding(R.id.texts, edge, (density * if (small) 18 else 22).toInt(),
                    end, (density * if (small) 6 else 8).toInt())
            }
            R.layout.widget_bar -> {
                // В узкой полосе оставляем место для кнопок и названия.
                val side = minOf(h - 12, w - 136)
                val inset = ((h - 12 - side) * density / 2).toInt()
                setViewPadding(R.id.cover, 0, inset, 0, inset)
                art(R.id.cover, current, side, side, 16)
                setViewVisibility(R.id.prev, if (w >= 250) View.VISIBLE else View.GONE)
            }
            R.layout.widget_tall -> art(R.id.cover, current, w, maxOf(40, h - 104), 22, 3)
            else -> {
                // До Android 12 ширина задана в widget_big.xml.
                val side = if (Build.VERSION.SDK_INT >= 31) minOf(h, w / 2, w - 136) else 110
                if (Build.VERSION.SDK_INT >= 31) setViewLayoutWidth(R.id.cover, side.toFloat(), TypedValue.COMPLEX_UNIT_DIP)
                art(R.id.cover, current, side, h, 22, 9)
                for (i in rowIds.indices) {
                    val row = if (i < size.count) list.optJSONArray(i + 1) else null
                    setViewVisibility(rowIds[i], if (row == null) View.GONE else View.VISIBLE)
                    if (row == null) continue
                    setTextViewText(titleIds[i], row.getString(2))
                    art(coverIds[i], row, 26, 26, 5)
                    setOnClickPendingIntent(rowIds[i], control(Action.PLAY_WIDGET.name, row))
                }
            }
        }
    }

    // Bitmap из общего кэша не меняем. Один проход без промежуточной маски.
    private fun crop(source: Bitmap, w: Int, h: Int, radius: Int, corners: Int): Bitmap {
        val k = minOf(density, 600f / maxOf(w, h).coerceAtLeast(1))
        val out = Bitmap.createBitmap((w * k).toInt().coerceAtLeast(1), (h * k).toInt().coerceAtLeast(1), Bitmap.Config.ARGB_8888)
        val scale = maxOf(out.width.toFloat() / source.width, out.height.toFloat() / source.height)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        paint.shader = BitmapShader(source, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP).apply {
            setLocalMatrix(Matrix().apply {
                setScale(scale, scale)
                postTranslate((out.width - source.width * scale) / 2, (out.height - source.height * scale) / 2)
            })
        }
        val radii = FloatArray(8) { if (corners and (1 shl (it / 2)) != 0) radius * k else 0f }
        Canvas(out).drawPath(Path().apply {
            addRoundRect(0f, 0f, out.width.toFloat(), out.height.toFloat(), radii, Path.Direction.CW)
        }, paint)
        return out
    }
}
