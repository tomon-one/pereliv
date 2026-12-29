//! Язык сообщений выбирает приложение до открытия звуковой сессии.
//! Пути, теги и текст ошибок сторонних библиотек остаются как есть.
use std::sync::atomic::{AtomicU8, Ordering};

static LANGUAGE: AtomicU8 = AtomicU8::new(0);

pub fn set_language(code: &str) {
    let code = code.split(['-', '_']).next().unwrap_or_default();
    LANGUAGE.store(u8::from(code.eq_ignore_ascii_case("en")), Ordering::Relaxed);
}

pub fn language() -> &'static str {
    match LANGUAGE.load(Ordering::Relaxed) {
        1 => "en",
        _ => "ru",
    }
}

pub fn tr(source: &'static str) -> &'static str {
    if language() != "en" { return source; }
    match source {
        "картинка больше 32 МБ" => "image exceeds 32 MB",
        "годятся jpg, png и webp" => "use a JPEG, PNG or WebP image",
        "картинка не читается" => "could not read the image",
        "файл не открылся" => "could not open the file",
        "формат не поддерживается" => "unsupported format",
        "файл испорчен" => "corrupt file",
        "неизвестны параметры FLAC в CAF" => "missing FLAC parameters in the CAF file",
        "в файле нет звука" => "the file contains no audio",
        "частота не указана" => "missing sample rate",
        "нет кадров FLAC в CAF" => "no FLAC frames in the CAF file",
        "место перемотки вне файла" => "seek position is outside the file",
        "главы в теге ID3 вложены друг в друга слишком глубоко" => "ID3 chapters are nested too deeply",
        "в теге ID3 слишком много кадров" => "too many frames in the ID3 tag",
        "сбой чтения" => "read error",
        "оборвался" => "playback interrupted",
        "сбой в движке" => "audio engine failure",
        "нет заголовка Opus" => "missing Opus header",
        "libopus не открылся" => "could not initialize libopus",
        "нет устройства вывода звука" => "no audio output device",
        "устройство звука" => "audio device",
        "звук" => "audio",
        "звук: трек" => "audio: track",
        "звук: сбой в потоке звука, треки начаты заново" => "audio: stream failed, tracks restarted",
        "частота" => "sample rate",
        "Гц" => "Hz",
        "смена частоты" => "resampling",
        "не читается заголовок ZVLG v6" => "could not read the ZVLG v6 header",
        "параметры ZVLG" => "ZVLG stream parameters",
        "вариант кодека не поддерживается" => "unsupported codec variant",
        "ошибка чтения APE или WMA" => "APE or WMA decoding error",
        "не удалось открыть поток APE или WMA" => "could not open APE or WMA stream",
        "повреждён поток WavPack" => "invalid WavPack stream",
        "ошибка перемотки WavPack" => "WavPack seek failed",
        "не читается блок ZVLG" => "could not read a ZVLG block",
        "не удалось перемотать ZVLG" => "could not seek in the ZVLG stream",
        "неверный блок метаданных ZVLG" => "invalid ZVLG metadata block",
        "в такой файл теги не пишутся" => "tag editing is unavailable for this format",
        "файл заменён, но сохранение на диск не подтверждено" => "file replaced, but writing to disk could not be confirmed",
        "файл защищён от записи" => "the file is read-only",
        "файл только что менялся — запись позже" => "the file just changed, try saving again later",
        "теги не записались (файл не тронут)" => "could not save tags (file unchanged)",
        "путь к файлу слишком длинный: копии рядом не поместиться, сократите имена папок" =>
            "the path is too long for a temporary copy in the same folder. Shorten the folder names",
        "у файла есть вторая жёсткая ссылка" => "the file has multiple hard links",
        "не удалось сохранить группу файла" => "could not preserve the file group",
        "не удалось сохранить атрибуты файла" => "could not preserve file attributes",
        "файл убрали во время записи" => "the file was removed while saving",
        "файл слишком велик для записи тега: не хватит памяти" => "not enough memory to edit tags in a file this large",
        "не хватило памяти" => "out of memory",
        "не FLAC" => "not a FLAC file",
        "блок метаданных слишком велик" => "metadata block is too large",
        "испорчен блок комментариев" => "corrupt comment block",
        "блок комментариев" => "invalid comment block",
        "повреждены метаданные ZVLG v6" => "corrupt ZVLG v6 metadata",
        "слишком много метаданных для ZVELL" => "metadata exceeds the ZVELL limit",
        "обложка не читается" => "could not read cover art",
        "читается не то, что записано" => "the saved value does not match the requested value",
        "обложка не записалась" => "could not save cover art",
        "после записи звук не совпал с оригиналом" => "the saved audio differs from the original",
        "тег ID3 длиннее файла" => "ID3 tag is longer than the file",
        "это не mp3" => "not an MP3 file",
        "кадры ID3 не разобрать" => "could not parse ID3 frames",
        "испорчен атом mp4" => "corrupt MP4 atom",
        "атом mp4 слишком велик" => "MP4 atom is too large",
        "испорчена таблица ссылок mp4" => "corrupt MP4 chunk offset table",
        "ссылка mp4 вне 4 ГБ" => "MP4 chunk offset exceeds the 4 GB limit",
        "страница Ogg испорчена" => "corrupt Ogg page",
        "звук начинается посреди страницы заголовков" => "audio starts within a header page",
        "первая страница Ogg не отдельная" => "the first Ogg header must have its own page",
        "второй пакет — не комментарии" => "the second packet is missing the comment header",
        "испорчены комментарии" => "corrupt comments",
        "файл обрывается посреди блока" => "the file ends in the middle of a block",
        "файл больше 4 ГБ" => "the file exceeds 4 GB",
        _ => source,
    }
}

// Именованные подстановки проверяются компилятором для обеих версий.
macro_rules! phrase {
    ($name:ident($value:ident), $ru:literal, $en:literal) => {
        pub(crate) fn $name($value: impl std::fmt::Display) -> String {
            match language() {
                "en" => format!($en, $value = $value),
                _ => format!($ru, $value = $value),
            }
        }
    };
}

phrase!(picture_limit(side), "картинка больше {side} точек по стороне", "image exceeds {side} pixels on one side");
phrase!(read_timeout(seconds), "нет ответа {seconds} с (том завис?)", "no response from the drive for {seconds} s");
phrase!(underruns(count), "чтение не успело {count} раз", "read underruns: {count}");
phrase!(opus_channels(count), "Opus на {count} каналов не поддерживается", "unsupported Opus channel count: {count}");
phrase!(device_format(format), "формат {format} не поддерживается", "unsupported sample format: {format}");
phrase!(device_timeout(seconds), "звук: выход не открылся за {seconds} с, окно — без него",
    "audio: output did not open within {seconds} s, continuing without audio");
phrase!(device_reopened(rate), "звук: выход открыт заново, {rate} Гц", "audio: output reopened at {rate} Hz");
