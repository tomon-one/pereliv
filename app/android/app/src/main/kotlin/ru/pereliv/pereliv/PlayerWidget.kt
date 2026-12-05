package ru.pereliv.pereliv

import android.app.PendingIntent
import com.ryanheise.audioservice.AudioServicePlugin
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.RectF
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.widget.RemoteViews
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject

// Виджет «Перелив» (п. 15 описи, вариант В). Один код на три записи в списке;
// где размер не меняют — готовый, где тянут (Nova) — вид по размеру.
open class PlayerWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        for (id in ids) draw(context, manager, id)
    }

    override fun onAppWidgetOptionsChanged(context: Context, manager: AppWidgetManager, id: Int, options: Bundle) {
        draw(context, manager, id)
    }

    companion object {
        private val kinds = listOf(WidgetSquare::class.java, WidgetBar::class.java, WidgetBig::class.java)

        fun drawAll(context: Context) {
            val manager = AppWidgetManager.getInstance(context)
            for (kind in kinds) {
                for (id in manager.getAppWidgetIds(ComponentName(context, kind))) draw(context, manager, id)
            }
        }

        fun draw(context: Context, manager: AppWidgetManager, id: Int) {
            val options = manager.getAppWidgetOptions(id)
            // В книжной ориентации: ширина — наименьшая, высота — наибольшая
            val w = options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 250)
            val h = options.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, 110)
            manager.updateAppWidget(id, views(context, w, h))
        }

        private fun views(context: Context, w: Int, h: Int): RemoteViews {
            val state = WidgetState.read(context)
            val r22 = px(context, 22f)
            val v: RemoteViews
            // Поверх обложки — значки с контуром (видны на белой), у остальных — в белом круге
            var onCover = false
            when {
                // 1×1, 2×1, 2×2 — обложка во весь виджет (клетки Nova выше, чем шире: 2×2 там 139×190 — тоже квадрат);
                // 2×1 полосой не влезал: обложка, название и круг втроём
                h >= 100 && w < 230 && h < w * 1.6 || w < 110 && h < 110 || h < 100 && w < 180 -> {
                    onCover = true
                    v = RemoteViews(context.packageName, R.layout.widget_cover)
                    cover(v, R.id.cover, state.cover, px(context, w.toFloat()), px(context, h.toFloat()), r22, r22, r22, r22)
                    v.setViewVisibility(R.id.texts, if (w < 110) View.GONE else View.VISIBLE)
                    // 2×1: буквы мельче, поля уже — иначе длинное название не помещается
                    if (w < 180) {
                        v.setTextViewTextSize(R.id.title, TypedValue.COMPLEX_UNIT_SP, 13f)
                        v.setTextViewTextSize(R.id.artist, TypedValue.COMPLEX_UNIT_SP, 11f)
                        val side = px(context, 8f).toInt()
                        v.setViewPadding(R.id.texts, side, px(context, 18f).toInt(), side, px(context, 6f).toInt())
                    }
                }
                h < 100 -> {
                    v = RemoteViews(context.packageName, R.layout.widget_bar)
                    val r = px(context, 16f)
                    val side = px(context, (h - 12).toFloat())
                    cover(v, R.id.cover, state.cover, side, side, r, r, r, r)
                    v.setViewVisibility(R.id.prev, if (w >= 250) View.VISIBLE else View.GONE)
                    v.setViewVisibility(R.id.artist, if (h >= 60) View.VISIBLE else View.GONE)
                }
                w < 230 -> {
                    v = RemoteViews(context.packageName, R.layout.widget_tall)
                    val top = (h - 104).coerceAtLeast(40)
                    cover(v, R.id.cover, state.cover, px(context, w.toFloat()), px(context, top.toFloat()), r22, r22, 0f, 0f)
                }
                else -> {
                    v = RemoteViews(context.packageName, R.layout.widget_big)
                    // Квадрат во всю высоту; до Android 12 ширину не задать — как в разметке, 140
                    val side = if (Build.VERSION.SDK_INT >= 31) minOf(h, w / 2) else 140
                    if (Build.VERSION.SDK_INT >= 31) v.setViewLayoutWidth(R.id.cover, side.toFloat(), TypedValue.COMPLEX_UNIT_DIP)
                    cover(v, R.id.cover, state.cover, px(context, side.toFloat()), px(context, h.toFloat()), r22, 0f, 0f, r22)
                    val rows = ((h - 112) / 32).coerceIn(0, 5)
                    val rowIds = listOf(R.id.q0, R.id.q1, R.id.q2, R.id.q3, R.id.q4)
                    val coverIds = listOf(R.id.q0_cover, R.id.q1_cover, R.id.q2_cover, R.id.q3_cover, R.id.q4_cover)
                    val titleIds = listOf(R.id.q0_title, R.id.q1_title, R.id.q2_title, R.id.q3_title, R.id.q4_title)
                    val small = px(context, 5f)
                    for (i in 0 until 5) {
                        val next = state.next.getOrNull(i)
                        if (i >= rows || next == null) {
                            v.setViewVisibility(rowIds[i], View.GONE)
                            continue
                        }
                        v.setViewVisibility(rowIds[i], View.VISIBLE)
                        v.setTextViewText(titleIds[i], next.title)
                        cover(v, coverIds[i], next.cover, px(context, 26f), px(context, 26f), small, small, small, small)
                        v.setOnClickPendingIntent(rowIds[i], tap(context, i))
                    }
                }
            }
            // Пустой трек — не надпись в углу: «Ничего не играет» по центру и без подписи
            val nothing = state.title.isEmpty()
            v.setTextViewText(R.id.title, if (nothing) context.getString(R.string.widget_nothing) else state.title)
            if (nothing) {
                v.setInt(R.id.title, "setGravity", Gravity.CENTER)
                v.setViewVisibility(R.id.artist, View.GONE)
            } else {
                v.setTextViewText(R.id.artist, state.artist)
            }
            // «Играет» помнится в файле; процесса плеера нет (перезагрузка, обновление) — не пауза, а ничего не играет
            val playing = state.playing && !nothing && WidgetBridge.channel != null
            if (onCover) {
                v.setImageViewResource(R.id.play, if (playing) R.drawable.widget_pause else R.drawable.widget_play)
            } else if (playing) {
                v.setImageViewResource(R.id.play, R.drawable.audio_service_pause)
                val ink = if (v.layoutId == R.layout.widget_bar) context.getColor(R.color.widget_fg) else 0xFF111111.toInt()
                v.setInt(R.id.play, "setColorFilter", ink)
            } else {
                // Ставить на паузу нечего — не белый круг: «играть» скромно, как «назад» и «дальше»
                v.setImageViewResource(R.id.play, R.drawable.audio_service_play_arrow)
                v.setInt(R.id.play, "setColorFilter", context.getColor(R.color.widget_fg))
                v.setInt(R.id.play, "setBackgroundColor", Color.TRANSPARENT)
            }
            v.setOnClickPendingIntent(R.id.play, media(context, KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE))
            v.setOnClickPendingIntent(R.id.next, media(context, KeyEvent.KEYCODE_MEDIA_NEXT))
            v.setOnClickPendingIntent(R.id.prev, media(context, KeyEvent.KEYCODE_MEDIA_PREVIOUS))
            v.setOnClickPendingIntent(R.id.cover, open(context))
            return v
        }

        private fun cover(v: RemoteViews, view: Int, path: String?, w: Float, h: Float, tl: Float, tr: Float, br: Float, bl: Float) {
            val bitmap = bitmap(path, w, h, tl, tr, br, bl)
            if (bitmap != null) v.setImageViewBitmap(view, bitmap) else v.setImageViewResource(view, R.drawable.splash_wave)
        }

        /// Обложка ровно под место: середина, без растяжения, скруглённые углы (виджет сам не обрезает); не больше 600 точек.
        private fun bitmap(path: String?, w: Float, h: Float, tl: Float, tr: Float, br: Float, bl: Float): Bitmap? {
            if (path == null || w < 1 || h < 1) return null
            val k = minOf(1f, 600f / maxOf(w, h))
            val outW = (w * k).toInt().coerceAtLeast(1)
            val outH = (h * k).toInt().coerceAtLeast(1)
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(path, bounds)
            if (bounds.outWidth <= 0) return null
            var sample = 1
            while (bounds.outWidth / (sample * 2) >= outW && bounds.outHeight / (sample * 2) >= outH) sample *= 2
            val source = BitmapFactory.decodeFile(path, BitmapFactory.Options().apply { inSampleSize = sample }) ?: return null
            val out = Bitmap.createBitmap(outW, outH, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(out)
            val paint = Paint(Paint.ANTI_ALIAS_FLAG)
            val clip = Path().apply {
                addRoundRect(
                    RectF(0f, 0f, outW.toFloat(), outH.toFloat()),
                    floatArrayOf(tl * k, tl * k, tr * k, tr * k, br * k, br * k, bl * k, bl * k),
                    Path.Direction.CW,
                )
            }
            canvas.drawPath(clip, paint)
            paint.xfermode = PorterDuffXfermode(PorterDuff.Mode.SRC_IN)
            val scale = maxOf(outW.toFloat() / source.width, outH.toFloat() / source.height)
            val cw = outW / scale
            val ch = outH / scale
            val left = (source.width - cw) / 2
            val top = (source.height - ch) / 2
            canvas.drawBitmap(
                source,
                android.graphics.Rect(left.toInt(), top.toInt(), (left + cw).toInt(), (top + ch).toInt()),
                RectF(0f, 0f, outW.toFloat(), outH.toFloat()),
                paint,
            )
            source.recycle()
            return out
        }

        private fun px(context: Context, dp: Float) = dp * context.resources.displayMetrics.density

        /// Кнопка — как кнопка гарнитуры: её разбирает служба audio_service.
        private fun media(context: Context, code: Int): PendingIntent {
            val intent = Intent(Intent.ACTION_MEDIA_BUTTON)
                .setClass(context, WidgetKeys::class.java)
                .putExtra(Intent.EXTRA_KEY_EVENT, KeyEvent(KeyEvent.ACTION_DOWN, code))
            return PendingIntent.getBroadcast(context, code, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        }

        private fun open(context: Context): PendingIntent {
            val intent = Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            return PendingIntent.getActivity(context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        }

        private fun tap(context: Context, at: Int): PendingIntent {
            val intent = Intent(context, WidgetTap::class.java).setAction(WidgetTap.PLAY_NEXT).putExtra("at", at)
            return PendingIntent.getBroadcast(context, 100 + at, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        }
    }
}

class WidgetSquare : PlayerWidget()
class WidgetBar : PlayerWidget()
class WidgetBig : PlayerWidget()

class WidgetTap : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val at = intent.getIntExtra("at", -1)
        val channel = WidgetBridge.channel
        if (channel != null && at >= 0) {
            Handler(Looper.getMainLooper()).post { channel.invokeMethod("playNext", at) }
        } else {
            context.startActivity(Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }
    }

    companion object {
        const val PLAY_NEXT = "ru.pereliv.pereliv.PLAY_NEXT"
    }
}

data class WidgetTrack(val title: String, val artist: String, val cover: String?)

class WidgetState(val title: String, val artist: String, val playing: Boolean, val cover: String?, val next: List<WidgetTrack>) {
    companion object {
        private const val FILE = "pereliv_widget"

        /// Нет — процесс новый, прежний погиб, не успев сказать: записанное «играет» устарело.
        private var told = false

        fun read(context: Context): WidgetState {
            val p = context.getSharedPreferences(FILE, Context.MODE_PRIVATE)
            val next = mutableListOf<WidgetTrack>()
            try {
                val list = JSONArray(p.getString("next", "[]"))
                for (i in 0 until list.length()) {
                    val o = list.getJSONObject(i)
                    next.add(WidgetTrack(o.optString("title"), o.optString("artist"), o.optString("cover").ifEmpty { null }))
                }
            } catch (_: Exception) {
            }
            return WidgetState(
                p.getString("title", "") ?: "",
                p.getString("artist", "") ?: "",
                told && p.getBoolean("playing", false),
                p.getString("cover", null),
                next,
            )
        }

        fun write(context: Context, map: Map<*, *>) {
            told = true
            val next = JSONArray()
            for (item in map["next"] as? List<*> ?: emptyList<Any>()) {
                val m = item as? Map<*, *> ?: continue
                next.put(JSONObject().put("title", m["title"] ?: "").put("artist", m["artist"] ?: "").put("cover", m["cover"] ?: ""))
            }
            context.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit()
                .putString("title", map["title"] as? String ?: "")
                .putString("artist", map["artist"] as? String ?: "")
                .putBoolean("playing", map["playing"] as? Boolean ?: false)
                .putString("cover", map["cover"] as? String)
                .putString("next", next.toString())
                .apply()
        }
    }
}

/// «state» — что играет, «playNext» — следующий в виджете. Кнопки могут разбудить плеер без окна:
/// канал связывается сразу, иначе виджет не узнает, что заиграло.
class WidgetKeys : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (WidgetBridge.channel == null) {
            WidgetBridge.attach(context, AudioServicePlugin.getFlutterEngine(context).dartExecutor.binaryMessenger)
        }
        // Кнопка виджета — рука человека: закрытый плеер она открывает, в отличие от гарнитуры
        MainActivity.setClosed(context, false)
        context.sendBroadcast(Intent(intent).setClassName(context, "com.ryanheise.audioservice.MediaButtonReceiver"))
    }
}

object WidgetBridge {
    var channel: MethodChannel? = null

    fun attach(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        channel = MethodChannel(messenger, "pereliv/widget").also {
            it.setMethodCallHandler { call, result ->
                if (call.method == "state") {
                    WidgetState.write(app, call.arguments as? Map<*, *> ?: emptyMap<Any, Any>())
                    PlayerWidget.drawAll(app)
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
        }
    }
}
