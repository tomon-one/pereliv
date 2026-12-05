package ru.pereliv.pereliv

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import org.json.JSONArray
import org.json.JSONObject

/// Напоминания о сезонных темах: в первый день праздника, пока тема не собрана, — уведомление.
/// Список присылает плеер (phone.dart startReminders), будильник системы заведён на первое: придёт и при закрытом плеере;
/// после перезагрузки телефона заводятся заново (BOOT_COMPLETED).
class SeasonNote : BroadcastReceiver() {
    companion object {
        private const val PREFS = "season_notes"
        private const val LIST = "list"
        private const val CHANNEL = "ru.pereliv.pereliv.seasons"
        private const val FIRE = "ru.pereliv.pereliv.SEASON_NOTE"

        fun keep(context: Context, json: String) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString(LIST, json).apply()
            schedule(context)
        }

        /// На первое ещё уместное; прошедшее время (телефон был выключен) — сразу.
        private fun schedule(context: Context) {
            val alarms = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
            val fire = PendingIntent.getBroadcast(
                context,
                0,
                Intent(context, SeasonNote::class.java).setAction(FIRE),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            alarms.cancel(fire)
            val next = pending(context).firstOrNull() ?: return
            // Неточный: точное время не нужно, а точному Android 12+ нужно своё разрешение
            alarms.set(AlarmManager.RTC_WAKEUP, maxOf(next.at, System.currentTimeMillis()), fire)
        }

        private class Item(val at: Long, val end: Long, val title: String, val text: String)

        private fun pending(context: Context): List<Item> {
            val json = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(LIST, null) ?: return emptyList()
            val now = System.currentTimeMillis()
            val list = JSONArray(json)
            return (0 until list.length())
                .map { list.getJSONObject(it) }
                .map { Item(it.getLong("at"), it.getLong("end"), it.getString("title"), it.getString("text")) }
                .filter { it.end > now }
                .sortedBy { it.at }
        }

        private fun fire(context: Context) {
            val now = System.currentTimeMillis()
            val all = pending(context)
            val due = all.filter { it.at <= now }
            due.lastOrNull()?.let { show(context, it) }
            val rest = JSONArray()
            for (item in all - due.toSet()) {
                rest.put(
                    JSONObject()
                        .put("at", item.at)
                        .put("end", item.end)
                        .put("title", item.title)
                        .put("text", item.text),
                )
            }
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString(LIST, rest.toString()).apply()
            schedule(context)
        }

        private fun show(context: Context, item: Item) {
            val notes = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notes.createNotificationChannel(
                NotificationChannel(CHANNEL, "Сезонные темы", NotificationManager.IMPORTANCE_DEFAULT),
            )
            val open = PendingIntent.getActivity(
                context,
                1,
                Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val note = Notification.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_stat_pereliv)
                .setContentTitle(item.title)
                .setContentText(item.text)
                .setStyle(Notification.BigTextStyle().bigText(item.text))
                .setContentIntent(open)
                .setAutoCancel(true)
                .build()
            try {
                notes.notify(7, note)
            } catch (e: SecurityException) {
                // Уведомления запрещены — молча: это только напоминание
            }
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            FIRE -> fire(context)
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED -> schedule(context)
        }
    }
}
