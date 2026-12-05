package ru.pereliv.pereliv

import android.app.Application

/// Движок звука грузится здесь, раньше всего: его JNI_OnLoad берёт контекст (engine/src/android.rs).
/// С окном (MainActivity) нельзя: кнопка виджета будит службу звука без окна, и движок открылся бы без контекста.
class PerelivApp : Application() {
    override fun onCreate() {
        super.onCreate()
        System.loadLibrary("pereliv_engine")
    }
}
