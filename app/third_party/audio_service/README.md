# audio_service — копия для «Перелива» (взята из Cloudless 14 октября 2026)

Копия пакета [audio_service 0.18.19](https://github.com/ryanheise/audio_service)
(MIT, см. `LICENSE`), подключена через `dependency_overrides` в
`pubspec.yaml` «Перелива». Правки и их проверка на телефоне — из Cloudless. Нужна только на Android.

**Зачем своя копия.** Правки сидят в Java-части службы, из Dart до них
не дотянуться.

**Сборка для «Перелива» 0.1.1.** В [конфигурации модуля](android/build.gradle.kts)
используются Android Gradle Plugin 9.5.3 и `compileSdk = 37`, как в приложении.
Версии AndroidX — `media:1.8.0` и `core:1.19.1`.

**Что перенести при обновлении пакета.** Правки в Java отмечены `CLOUDLESS:`.

- Значки кнопок (PNG Material из `res/drawable-*dpi`) убраны: их не показывал никто — у плеера свои
  в `android/app/src/main/res/drawable-anydpi`, перемотку он не зовёт.

- `android/.../AudioService.java`, `onMediaButtonEvent`: клавиши
  `KEYCODE_MEDIA_PLAY` и `KEYCODE_MEDIA_PAUSE` зовут `onPlay()` и
  `onPause()`, а не общий переключатель (Android A1-1).
- `android/.../AudioService.java`, `buildNotification`: `setLocalOnly(true)` —
  карточку плеера не пересылают мосты уведомлений (KDE Connect, часы).
