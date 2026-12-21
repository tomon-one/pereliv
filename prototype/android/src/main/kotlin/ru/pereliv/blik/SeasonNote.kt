package ru.pereliv.blik

import android.app.*
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.AsyncTask
import android.util.Log
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZonedDateTime

class SeasonNote : BroadcastReceiver() {
    @Suppress("DEPRECATION")
    override fun onReceive(context: Context, intent: Intent) {
        val result = goAsync()
        AsyncTask.SERIAL_EXECUTOR.execute {
            try { schedule(context.applicationContext) }
            catch (e: Exception) { Log.e("SeasonNote", "Не удалось обновить напоминание", e) }
            finally { result.finish() }
        }
    }

    companion object {
        private const val CHANNEL = "seasons"
        private const val NOTE = 7
        private var scheduled = 0

        fun allowed(context: Context): Boolean {
            val notes = context.getSystemService(NotificationManager::class.java)
            return notes.areNotificationsEnabled() &&
                notes.getNotificationChannel(CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE
        }

        // При закрытом плеере достаточно маски несобранных тем и даты одного будильника.
        // Часы, перезагрузка и импорт могут прийти одновременно.
        @Synchronized
        fun schedule(context: Context, missing: Int? = null) {
            val prefs = context.getSharedPreferences(CHANNEL, Context.MODE_PRIVATE)
            val previous = prefs.getInt("missing", 0)
            val requested = missing ?: previous
            val mask = if (requested > 0 && allowed(context)) requested else 0
            // После остановки процесса будильник мог исчезнуть. В живом процессе
            // повторный вход в окно не меняет его, системные события пересчитывают всегда.
            if (missing != null && mask == scheduled && previous == mask) return
            if ((previous == 0) != (mask == 0)) {
                context.packageManager.setComponentEnabledSetting(ComponentName(context, SeasonNote::class.java),
                    if (mask == 0) PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
                    else PackageManager.COMPONENT_ENABLED_STATE_ENABLED, PackageManager.DONT_KILL_APP)
            }
            val alarms = context.getSystemService(AlarmManager::class.java)
            val intent = Intent(context, SeasonNote::class.java)
            val fire = PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
            val notes = context.getSystemService(NotificationManager::class.java)
            val now = ZonedDateTime.now()
            val today = now.toLocalDate()
            val pending = prefs.getLong("day", 0)
            if (previous != mask) notes.cancel(NOTE)
            if (mask == 0 || today < LocalDate.of(2026, 10, 1)) {
                alarms.cancel(fire)
                prefs.edit().putInt("missing", mask).remove("day").apply()
                scheduled = 0
                return
            }
            val edit = prefs.edit()
            // Если телефон был выключен в полдень, напомнить до конца праздника.
            if (pending > 0 && pending <= today.toEpochDay()) {
                val start = LocalDate.ofEpochDay(pending)
                if (now >= start.atTime(LocalTime.NOON).atZone(now.zone)) {
                    val (_, _, days, id) = Native.nextSeason(previous, start.year, start.dayOfYear)
                    if (mask and (1 shl id) != 0 && today < start.plusDays(days.toLong())) {
                        show(context, notes, id)
                        edit.putLong("shown", pending)
                    }
                }
            }
            val from = if (now.toLocalTime() >= LocalTime.NOON ||
                prefs.getLong("shown", 0) == today.toEpochDay()) today.plusDays(1) else today
            val (year, ordinal) = Native.nextSeason(mask, from.year, from.dayOfYear)
            val next = LocalDate.ofYearDay(year, ordinal)
            val noon = next.atTime(LocalTime.NOON).atZone(now.zone).toInstant().toEpochMilli()
            alarms.set(AlarmManager.RTC, noon, fire)
            edit.putInt("missing", mask).putLong("day", next.toEpochDay()).apply()
            scheduled = mask
        }

        private fun show(context: Context, notes: NotificationManager, id: Int) {
            val (title, text) = when (id) {
                0 -> "🎅 Хо-хо-хо" to "Новый год на носу, не время ли получить подарки?"
                1 -> "💌 Кому-то пришла открытка" to "Загляни в Перелив, там что-то с сердечками"
                2 -> "🥞 Блины готовы" to "Масленица пришла, в Переливе тепло и солнечно"
                3 -> "🌷 С 8 Марта!" to "Мимоза уже распустилась. Загляни в Перелив"
                4 -> "🎉 Это не шутка" to "Ну, почти. Загляни в Перелив и проверь сам"
                5 -> "🥚 Кто-то спрятал яйца" to "Одно из них ждёт тебя в Переливе"
                6 -> "☕ 256-й день года" to "Кофе налит, тема скомпилирована. Осталось запустить"
                7 -> "🎃 Кошелёк или жизнь?" to "Тыквы уже ждут тебя. Сладостей не надо, хватит заглянуть"
                8 -> "👔 С Мужским днём!" to "Два праздника в один день. Один из них в Переливе"
                else -> error("Неизвестный сезон")
            }
            notes.createNotificationChannel(NotificationChannel(CHANNEL, "Сезонные темы", NotificationManager.IMPORTANCE_LOW))
            val open = PendingIntent.getActivity(context, NOTE, context.playerIntent(),
                PendingIntent.FLAG_IMMUTABLE)
            notes.notify(NOTE, Notification.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_stat_pereliv)
                .setContentTitle(title).setContentText(text)
                .setStyle(Notification.BigTextStyle().bigText(text))
                .setContentIntent(open).setAutoCancel(true).build())
        }
    }
}
