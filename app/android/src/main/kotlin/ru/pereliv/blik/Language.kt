package ru.pereliv.blik

import android.app.Application
import android.content.Context
import android.content.res.Configuration
import android.content.res.Resources
import java.util.Locale

class PerelivApp : Application() {
    override fun onCreate() {
        super.onCreate()
        Ui.start(this)
    }
}

// Виджеты и напоминания могут запуститься раньше Activity.
internal object Ui {
    private val languages = listOf("" to "", "ru" to "Русский", "en" to "English")
    @Volatile lateinit var context: Context
        private set
    val resources: Resources get() = context.resources
    val locale: Locale get() = resources.configuration.locales[0]

    private fun preferences(context:Context) = context.getSharedPreferences("language", Context.MODE_PRIVATE)

    fun options() = languages.map { (code,name) -> if (code.isEmpty()) ui(R.string.system_default) else name }

    fun selected(context:Context):Int {
        val code = preferences(context).getString("code","")
        return languages.indexOfFirst { it.first == code }.coerceAtLeast(0)
    }

    fun select(context:Context,index:Int) {
        preferences(context).edit().putString("code",languages[index].first).apply()
    }

    fun start(app:Application) {
        val system = app.resources.configuration.locales[0].language
        val code = languages[selected(app)].first.ifEmpty {
            if (system.isNotEmpty() && languages.any { it.first == system }) system else "en"
        }
        // После закрытия окна Android может сохранить процесс и Rust-сессию.
        val restarting = ::context.isInitialized
        if (restarting && locale.language == code) return
        val config = Configuration().apply { setLocale(Locale.forLanguageTag(code)) }
        context = app.createConfigurationContext(config)
        if (restarting) Native.setLanguage(code)
    }
}

internal fun ui(id:Int):String = Ui.resources.getString(id)
internal fun ui(id:Int,vararg args:Any?):String = Ui.resources.getString(id,*args)

// В профиле и переносе коллекции остаются исходные имена встроенных тем.
internal fun paletteLabel(name:String) = when (name) {
    "Перелив" -> ui(R.string.theme_pereliv)
    "янтарный" -> ui(R.string.theme_amber)
    "бирюзовый" -> ui(R.string.theme_teal)
    "лавандовый" -> ui(R.string.theme_lavender)
    "малиновый" -> ui(R.string.theme_raspberry)
    "графит" -> ui(R.string.theme_graphite)
    "монохром" -> ui(R.string.theme_monochrome)
    "северное" -> ui(R.string.theme_northern)
    "закат" -> ui(R.string.theme_sunset)
    "Новый год" -> ui(R.string.theme_new_year)
    "День влюблённых" -> ui(R.string.theme_valentines_day)
    "Масленица" -> ui(R.string.theme_maslenitsa)
    "8 Марта" -> ui(R.string.theme_march_8)
    "День смеха" -> ui(R.string.theme_april_fools_day)
    "Пасха" -> ui(R.string.theme_easter)
    "День программиста" -> ui(R.string.theme_programmers_day)
    "Хэллоуин" -> ui(R.string.theme_halloween)
    "Мужской день" -> ui(R.string.theme_mens_day)
    else -> name
}
