//! Переводятся только надписи. Имена в профиле, теги и пути не зависят от языка.
use pereliv_engine::i18n::language;

pub(crate) fn tr(source: &'static str) -> &'static str {
    if language() != "en" { return source; }
    match source {
        "Плеер ещё не открыт" => "Player is not open yet",
        "Профиль не открыт" => "Profile is not open",
        "Нет такого трека" => "Track not found",
        "Список файлов изменился" => "The file list has changed",
        "Нужен обычный файл" => "Select a regular file",
        "Нет сезонных тем" => "No seasonal themes",
        "Неизвестная команда" => "Unknown command",
        "Поиск по каталогу" => "Catalog search",
        "Укажи название или исполнителя" => "Enter a title or artist",
        "Слишком длинный запрос" => "Search query is too long",
        "Интернет отключён в настройках" => "Internet access is off in settings",
        "Ссылки на покупку отключены" => "Purchase links are disabled",
        "Нет номера альбома" => "Album ID is missing",
        "Адрес обложки недоступен" => "Cover URL is unavailable",
        "Каталоги не ответили. Проверь подключение и прокси" => "No response from the catalogs. Check your connection and proxy settings",
        "В каталогах трек не нашёлся" => "No matching track found",
        "Deezer недоступен" => "Deezer is unavailable",
        "Некорректный ответ Deezer" => "Invalid response from Deezer",
        "Источник обложки изменился" => "Cover source has changed",
        "Встроенная обложка пропала" => "Embedded cover is missing",
        "Обложка изменилась или превышает 32 МиБ" => "Cover has changed or exceeds 32 MiB",
        "Обложка изменилась во время чтения" => "Cover changed while being read",
        "Недопустимый размер миниатюры" => "Invalid thumbnail size",
        "Не переданы данные" => "No data provided",
        "Некорректная палитра" => "Invalid color palette",
        "Трек недоступен" => "Track unavailable",
        "Нет списка файлов" => "File list is missing",
        "Изменился список файлов" => "The file list has changed",
        "Неизвестный режим окна" => "Unknown window mode",
        "Не задана папка плеера" => "Player folder not specified",
        "Недопустимая громкость" => "Invalid volume",
        "Не выбраны файлы" => "No files selected",
        "Нужен полный путь к файлу в UTF-8" => "Use an absolute UTF-8 file path",
        "Шаг перемотки от 1 до 30 секунд" => "Seek step must be between 1 and 30 seconds",
        "Нет папки музыки" => "Music folder not found",
        "Неизвестный режим повтора" => "Unknown repeat mode",
        "Неизвестная команда плеера" => "Unknown player command",
        "Порядок треков изменился" => "Track order has changed",
        "Не задана папка кэша" => "Cache folder not specified",
        "Нет обложки" => "No cover",
        "Нет пути обложки" => "No cover path",
        "Файл изменился" => "File has changed",
        "Файл изменился при копировании" => "File changed while being copied",
        "Файл изменился. Обнови библиотеку" => "File has changed. Refresh the library",
        "Год — четыре цифры" => "Enter a four-digit year",
        "Файл занят или изменился. Открой редактор заново" => "File is busy or has changed. Reopen the editor",
        "Недопустимое имя файла" => "Invalid filename",
        "Нет расширения" => "File extension is missing",
        "Имя длиннее 255 байт" => "Filename exceeds 255 bytes",
        "Путь длиннее 4095 байт" => "Path exceeds 4095 bytes",
        "Файл изменился или исчез" => "File has changed or is missing",
        "Такой файл уже есть" => "File already exists",
        "Нет доступа к папке" => "Cannot access the folder",
        "Повреждена кодировка тегов" => "Invalid tag encoding",
        "То же имя у другого трека" => "Another track has the same filename",
        "Трек исчез или изменился" => "Track is missing or has changed",
        "Корзина недоступна или том не отвечает" => "Trash is unavailable or the drive is not responding",
        "Прерван замер громкости" => "Loudness analysis interrupted",
        "нет доступа к файлу" => "access denied",
        "не удалось открыть файл" => "could not open file",
        "файл повреждён" => "corrupt file",
        "формат не распознан или не поддерживается" => "unknown or unsupported format",
        "library.json: повреждён или повторяется путь" => "library.json: invalid or duplicate path",
        "Повреждён кэш библиотеки" => "Library cache is corrupt",
        "Не удалось прочитать library.json для записи замеров" => "Could not read library.json to save measurements",
        "Файл всё ещё в библиотеке" => "File is still in the library",
        "Нужен обычный аудиофайл" => "Select a regular audio file",
        "Интернет отключён" => "Internet access is off",
        "Нужен адрес HTTP или HTTPS" => "Enter an HTTP or HTTPS address",
        "Поддерживается только HTTP-прокси" => "Only HTTP proxies are supported",
        "Укажи прокси в формате http://адрес:порт" => "Use the format http://host:port",
        "Укажи адрес без логина и пароля" => "Enter an address without a username or password",
        "Порт должен быть от 1 до 65535" => "Port must be between 1 and 65535",
        "Файл коллекции повреждён или имеет другой формат" => "Invalid or corrupt collection file",
        "Повреждён collection.dat" => "Corrupt collection.dat",
        "Сезонных тем" => "Seasonal themes",
        "Своих тем" => "Custom themes",
        "Плейлистов" => "Playlists",
        "Треков в списках" => "Tracks in playlists",
        "Мест в своём порядке" => "Custom positions",
        "Пропущено записей" => "Entries skipped",
        "Всё уже есть в коллекции" => "Everything is already in your collection",
        "Повреждены темы в look.json" => "Corrupt themes in look.json",
        "Коллекция из более новой версии. Обновите «Перелив»" => "This collection requires a newer version of Pereliv",
        "Неизвестная версия файла коллекции" => "Unknown collection file version",
        "Нет списков в файле коллекции" => "No playlists in the collection file",
        "Нужен файл коллекции до 64 МиБ" => "Select a collection file up to 64 MiB",
        "Повреждён свой порядок в lists.json" => "Corrupt custom order in lists.json",
        "Повреждены плейлисты" => "Corrupt playlists",
        "Повреждён список" => "Corrupt list",
        "Неверная кодировка пути" => "Invalid path encoding",
        "Папка обложек плейлистов заменена ссылкой" => "Playlist cover folder was replaced by a symbolic link",
        "Нет такой позиции в библиотеке" => "Library position not found",
        "Выбери данные для очистки" => "Choose data to clear",
        "Списки не открыты" => "Playlists are not open",
        "Неизвестный порядок" => "Unknown sort order",
        "Дождись окончания недоступного трека" => "Wait until the unavailable track ends",
        "Нет такого плейлиста" => "Playlist not found",
        "Введи новое название плейлиста" => "Enter a new playlist name",
        "Неизвестное действие со списком" => "Unknown playlist action",
        "Тема не найдена" => "Theme not found",
        "Нужен хотя бы один цвет" => "Choose at least one color",
        "Укажи другое название темы" => "Enter a different theme name",
        "Уже сохранено 13 тем. Удали одну из них" => "You already have 13 themes. Delete one to save another",
        "Тема недоступна" => "Theme unavailable",
        "Неверное значение настройки" => "Invalid setting",
        "Нет такого списка" => "List not found",
        "В плейлисте нет доступных треков" => "No available tracks in this playlist",
        "Имя файла нельзя записать в M3U" => "This filename cannot be exported to M3U",
        "Файл больше 64 МиБ" => "File exceeds 64 MiB",
        "Выбери файл M3U или M3U8" => "Select an M3U or M3U8 file",
        "Сохрани плейлист в UTF-8" => "Save the playlist as UTF-8",
        "В плейлисте нет треков из библиотеки" => "No tracks from your library in this playlist",
        "Вместо портативный.txt найдена папка" => "Found a folder instead of портативный.txt",
        "«Перелив» хранит память в папке «данные» рядом с плеером.\nУдалите этот файл, чтобы вернуть память в систему при следующем запуске." => "Pereliv stores its data in the “данные” folder next to the player.\nDelete this file to switch back to system storage on the next launch.",
        "Неверная кодировка имени в профиле" => "Invalid filename encoding in the profile",
        "Системная папка находится внутри портативной" => "The system folder is inside the portable folder",
        "Прерван возврат данных. Запусти плеер из исходной портативной папки" => "Data transfer interrupted. Start the player from its original portable folder",
        "Папка «данные» занята. Память осталась в системной папке" => "The “данные” folder is in use. Data remains in the system folder",
        "Папки профиля не должны быть вложены друг в друга" => "Profile folders cannot be nested",
        "неверный формат" => "invalid format",
        "Неверная настройка отображения" => "Invalid display setting",
        "Папка журнала заменена ссылкой" => "Log folder was replaced by a symbolic link",
        "Журнал недоступен" => "Log unavailable",
        "Нет имени плейлиста" => "Playlist name is missing",
        "Нет такой позиции в списке" => "List position not found",
        "В списке есть неизвестный или повторный трек" => "List contains an unknown or duplicate track",
        "Нет такой позиции в очереди" => "Queue position not found",
        "Неверные данные выпуска" => "Invalid release data",
        "Некорректная подпись" => "Invalid signature",
        "Подпись выпуска не совпала" => "Release signature mismatch",
        "Слишком большой файл update.json" => "update.json is too large",
        "Нет нового выпуска" => "No new release",
        "Не удалось проверить обновления" => "Could not check for updates",
        "Слишком большой ответ" => "Response is too large",
        "Не удалось прочитать данные выпуска" => "Could not read release information",
        "Неизвестная команда обновления" => "Unknown update command",
        "Нет доступных треков" => "No tracks available",
        "Перелив до 12 секунд, возврат к началу до 10 секунд" => "Maximum crossfade is 12 seconds and restart threshold is 10 seconds",
        "Для записи тегов нужен профиль" => "Writing tags requires a profile",
        "Выход звука недоступен" => "Audio output unavailable",
        "Выход звука восстановлен" => "Audio output restored",
        "Воспроизведение" => "Playback",
        "Пауза" => "Pause",
        "Нет трека в списке" => "Track not in playlist",
        "Результаты поиска изменились" => "Search results have changed",
        "Нет трека в очереди" => "Track not in queue",
        "Очередь уже изменилась" => "Queue has changed",
        _ => source,
    }
}

// Обе версии проверяются format! на этапе компиляции.
macro_rules! phrase {
    ($id:ident($($arg:ident),*), $ru:literal, $en:literal) => {
        pub(crate) fn $id($($arg: impl std::fmt::Display),*) -> String {
            match language() {
                "en" => format!($en, $($arg = $arg),*),
                _ => format!($ru, $($arg = $arg),*),
            }
        }
    };
}

phrase!(no_art(arg0),
    "Нет обложки у {arg0}",
    "No cover for {arg0}");
#[cfg(target_os = "linux")]
phrase!(read_window(error),
    "Не удалось прочитать настройки окна: {error}",
    "Could not read window settings: {error}");
#[cfg(target_os = "linux")]
phrase!(read_theme(error),
    "Не удалось прочитать тему: {error}",
    "Could not read theme: {error}");
#[cfg(target_os = "linux")]
phrase!(renamed(moved, arg0, arg1),
    "Переименовано: {moved} · Ошибок: {arg0}\n{arg1}",
    "Renamed: {moved} · Errors: {arg0}\n{arg1}");
#[cfg(target_os = "linux")]
phrase!(added(added),
    "Добавлено: {added}",
    "Added: {added}");
#[cfg(target_os = "linux")]
phrase!(skipped(skipped),
    ", пропущено: {skipped}",
    ", skipped: {skipped}");
#[cfg(target_os = "linux")]
phrase!(copied(e, arg0),
    "Копия создана, исходник сохранён — {arg0}: {e}",
    "Copy created, original kept — {arg0}: {e}");
phrase!(tags_saved(e),
    "Теги сохранены. Имя не изменено: {e}",
    "Tags saved. Could not rename file: {e}");
phrase!(update_failed(error, arg0),
    "Не удалось обновить данные {arg0}: {error}",
    "Could not update {arg0}: {error}");
phrase!(loudness(error, arg0),
    "Не удалось измерить громкость {arg0}: {error}",
    "Could not measure loudness for {arg0}: {error}");
phrase!(measure_failed(error),
    "Не удалось начать замер громкости: {error}",
    "Could not start loudness analysis: {error}");
phrase!(bytes(bytes),
    "{bytes} Б",
    "{bytes} B");
phrase!(kb(arg0),
    "{arg0} КБ",
    "{arg0} KB");
phrase!(mb(arg0),
    "{arg0:.1} МБ",
    "{arg0:.1} MB");
phrase!(gb(arg0),
    "{arg0:.1} ГБ",
    "{arg0:.1} GB");
phrase!(minutes(minutes),
    "{minutes} мин",
    "{minutes} min");
phrase!(hours(arg0, arg1),
    "{arg0} ч {arg1} мин",
    "{arg0} h {arg1} min");
phrase!(watch_failed(e, arg0),
    "Нет автообновления для {arg0}. {e}",
    "Cannot watch {arg0} for changes. {e}");
phrase!(encoding(arg0),
    "{arg0}: неверная кодировка пути",
    "{arg0}: invalid path encoding");
phrase!(unsupported(arg0, arg1),
    "{arg0}: формат {arg1} не поддерживается",
    "{arg0}: unsupported format {arg1}");
phrase!(stats(date, error),
    "Статистика за {date}: {error}",
    "Statistics for {date}: {error}");
phrase!(seasons_saved(e),
    "Сохранены только сезонные темы. {e}",
    "Only seasonal themes were saved. {e}");
phrase!(invalid_file(name),
    "Неверный файл {name}",
    "Invalid file: {name}");
#[cfg(any(target_os = "android", test))]
phrase!(backup_failed(e, arg0),
    "Не удалось прочитать копию {arg0}. {e}",
    "Could not read backup {arg0}. {e}");
phrase!(lists_failed(e),
    "Темы сохранены, списки не перенесены. {e}",
    "Themes saved, playlists could not be imported. {e}");
phrase!(cleanup_failed(e),
    "Не удалось убрать обложку списка. {e}",
    "Could not remove playlist cover. {e}");
phrase!(old_cover(e),
    "Не удалось убрать старую обложку: {e}",
    "Could not remove old cover: {e}");
phrase!(playlist_import(name, count, missing, duplicates),
    "«{name}» · добавлено {count}, пропущено {missing}, повторов {duplicates}",
    "“{name}” · Added: {count}, skipped: {missing}, duplicates: {duplicates}");
#[cfg(target_os = "linux")]
phrase!(taken(name),
    "Занято имя {name}",
    "Name already in use: {name}");
#[cfg(target_os = "linux")]
phrase!(system_folder(e),
    "Память осталась в системной папке. {e}",
    "Data remains in the system folder. {e}");
phrase!(missing_backup(name, e),
    "Нет {name}, копия недоступна: {e}",
    "Missing {name}, backup unavailable: {e}");
phrase!(corrupt(name, error),
    "Повреждён {name}: {error}. Нет исправной копии",
    "Corrupt {name}: {error}. No usable backup");
phrase!(restored(name),
    "Повреждён {name}, взята резервная копия",
    "Corrupt {name}, using backup");
phrase!(backup_write(e),
    "Не удалось обновить резервную копию: {e}",
    "Could not update backup: {e}");
phrase!(save_failed(name, error),
    "Не удалось сохранить {name}: {error}",
    "Could not save {name}: {error}");
phrase!(log_failed(e),
    "Не удалось записать журнал. {e}",
    "Could not write log. {e}");
phrase!(lock_failed(e),
    "Не удалось занять профиль: {e}",
    "Could not lock profile: {e}");
#[cfg(target_os = "linux")]
phrase!(locked(arg0),
    "Закрой другой плеер с этим профилем: {arg0}",
    "Close the other player using this profile: {arg0}");
phrase!(invalid_list(name),
    "Повреждён плейлист «{name}»",
    "Corrupt playlist “{name}”");
phrase!(watch(e),
    "Автообновление недоступно. {e}",
    "Automatic refresh unavailable. {e}");
phrase!(music_folder(error),
    "Не удалось прочитать папку музыки\n{error}",
    "Could not read the music folder\n{error}");
phrase!(startup(available, arg0),
    "Запуск · треков {available} · ошибок {arg0}",
    "Startup · {available} tracks · {arg0} errors");
phrase!(refresh(arg0, arg1),
    "Обновление · треков {arg0} · ошибок {arg1}",
    "Refresh · {arg0} tracks · {arg1} errors");
phrase!(track_failed(error, arg0),
    "Не открылся трек {arg0}: {error}",
    "Could not open track {arg0}: {error}");
phrase!(failed_action(command, arg0),
    "Ошибка · {command} · {arg0}",
    "Error · {command} · {arg0}");
phrase!(unavailable(arg0),
    "{arg0} — файл недоступен",
    "{arg0} — file unavailable");
phrase!(failed_files(arg0, arg1),
    "Не открылись файлы ({arg0})\n{arg1}",
    "Could not open files ({arg0})\n{arg1}");
