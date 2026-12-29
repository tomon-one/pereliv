
use std::path::Path;

use symphonia::core::meta::{MetadataRevision, RawValue, StandardTag, StandardVisualKey, Visual};
use symphonia::core::meta::well_known::{METADATA_ID_ID3V1, METADATA_ID_ID3V2};

use crate::decode::{ReadError, Reader};

/// Теги трека. Пустое — `None`, не пустая строка.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct TrackInfo {
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    pub album_artist: Option<String>,
    pub year: Option<String>,
    pub genre: Option<String>,
    /// Длина по заголовку файла; бывает неточной (точную знает игра).
    pub seconds: Option<f64>,
    pub gain_db: Option<f64>,
    pub has_cover: bool,
}

pub fn read_info(path: &Path) -> Result<TrackInfo, ReadError> {
    let reader = Reader::open_metadata(path)?;
    let mut info = TrackInfo {
        seconds: reader.frames.map(|f| f as f64 / reader.rate as f64),
        gain_db: reader.tag_gain_db,
        ..TrackInfo::default()
    };
    if let Some(revision) = reader.metadata() {
        fill(&mut info, revision);
        info.has_cover = cover_of(revision).is_some();
    }
    // Родные поля WAV и AIFF дополняют отсутствующие теги.
    if [&info.title, &info.artist, &info.album, &info.year, &info.genre].iter().any(|v| v.is_none()) {
        fill_riff_info(&mut info, path);
    }
    // ID3v1 в хвосте mp3 тоже лишь дополняет: symphonia его не видит, длина mp3 от неё скрыта (см. NoLength)
    if [&info.title, &info.artist, &info.album, &info.year].iter().any(|v| v.is_none())
        && let Some(tag) = id3v1_of(path)
    {
        let [title, artist, album, year] = crate::tags::id3::id3v1_fields(&tag);
        for (slot, value) in [(&mut info.title, title), (&mut info.artist, artist), (&mut info.album, album), (&mut info.year, year)] {
            if slot.is_none() {
                *slot = value;
            }
        }
    }
    Ok(info)
}

/// Пробелы и метка порядка байт (U+FEFF) по краям: метку в начале UTF-8 оставляют иные программы, Rust её пробелом не считает.
/// Поле ID3v1 и ID3v2 с кодировкой 0 symphonia читает как Latin-1, а в старых русских сборниках там cp1251 или UTF-8.
/// Байты возвращаются как были и читаются заново: верный UTF-8 — как UTF-8; одна кириллица cp1251 словами
/// без латиницы впритык — как cp1251. «Björk» и «Café» (буква внутри латинского слова) остаются Latin-1. KOI8-R не угадывается.
fn id3v1_of(path: &Path) -> Option<[u8; 128]> {
    use std::io::{Read, Seek, SeekFrom};
    if !path.extension().and_then(|e| e.to_str()).is_some_and(|e| {
        ["mp1", "mp2", "mp3", "aac", "adts"].iter().any(|ext| e.eq_ignore_ascii_case(ext))
    }) {
        return None;
    }
    let mut file = std::fs::File::open(path).ok()?;
    file.seek(SeekFrom::End(-128)).ok()?;
    let mut tag = [0u8; 128];
    file.read_exact(&mut tag).ok()?;
    tag.starts_with(b"TAG").then_some(tag)
}

pub(crate) fn mend(v: &str) -> std::borrow::Cow<'_, str> {
    use std::borrow::Cow;
    if v.is_ascii() || v.chars().any(|c| c as u32 > 0xff) {
        return Cow::Borrowed(v);
    }
    let bytes: Vec<u8> = v.chars().map(|c| c as u8).collect();
    if let Ok(text) = std::str::from_utf8(&bytes) {
        return Cow::Owned(text.to_string());
    }
    let cyrillic = |b: u8| b >= 0xc0 || b == 0xa8 || b == 0xb8;
    let only_cyrillic = bytes.iter().all(|&b| b < 0x80 || cyrillic(b));
    let glued = bytes.windows(2).any(|w| (w[0] >= 0x80) != (w[1] >= 0x80) && (w[0].is_ascii_alphabetic() || w[1].is_ascii_alphabetic()));
    let word = bytes.windows(3).any(|w| w.iter().all(|&b| cyrillic(b)));
    if !only_cyrillic || glued || !word {
        return Cow::Borrowed(v);
    }
    Cow::Owned(
        bytes
            .iter()
            .map(|&b| match b {
                0xa8 => 'Ё',
                0xb8 => 'ё',
                0xc0.. => char::from_u32(0x410 + (b - 0xc0) as u32).unwrap_or('\u{fffd}'),
                _ => b as char,
            })
            .collect(),
    )
}

fn tidy(v: &str) -> &str {
    v.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}

fn fill_riff_info(info: &mut TrackInfo, path: &Path) {
    for (id, value) in crate::tags::riff_info(path) {
        if value.is_empty() {
            continue;
        }
        let (slot, value) = match &id {
            b"INAM" | b"NAME" => (&mut info.title, value),
            b"IART" | b"AUTH" => (&mut info.artist, value),
            b"IPRD" => (&mut info.album, value),
            b"IGNR" => (&mut info.genre, value),
            b"ICRD" => match year_of(&value) {
                Some(year) => (&mut info.year, year),
                None => continue,
            },
            _ => continue,
        };
        slot.get_or_insert(value);
    }
}

pub fn read_cover(path: &Path) -> Result<Option<(Vec<u8>, String)>, ReadError> {
    let reader = Reader::open_metadata(path)?;
    Ok(reader.metadata().and_then(cover_of).map(|v| {
        let kind = v.media_type.clone().unwrap_or_else(|| sniff(&v.data).into());
        (v.data.to_vec(), kind)
    }))
}

fn fill(info: &mut TrackInfo, revision: &MetadataRevision) {
    // В комментариях Vorbis и FLAC текст уже декодирован из UTF-8.
    let id3 = matches!(revision.info.metadata, METADATA_ID_ID3V1 | METADATA_ID_ID3V2);
    let tags = revision
        .media
        .tags
        .iter()
        .chain(revision.per_track.iter().flat_map(|t| t.metadata.tags.iter()));
    // Поле «год» надёжнее даты: в mp3 «дата» бывает днём и месяцем (TDAT)
    let mut date_year = None;
    for tag in tags {
        let Some(std) = &tag.std else {
            // ID3v2.4 с несколькими значениями (TPE1 = «A\0B»): symphonia не даёт стандартного поля — первое значение,
            // как у ffprobe; иначе исполнитель пуст, а название — имя файла
            if let RawValue::StringList(values) = &tag.raw.value {
                let first = values.iter().map(|v| mend(v)).map(|v| tidy(&v).to_string()).find(|v| !v.is_empty());
                let slot = match tag.raw.key.as_str() {
                    "TIT2" => Some(&mut info.title),
                    "TPE1" => Some(&mut info.artist),
                    "TALB" => Some(&mut info.album),
                    "TPE2" => Some(&mut info.album_artist),
                    "TCON" => Some(&mut info.genre),
                    _ => None,
                };
                if let (Some(slot), Some(first)) = (slot, first) {
                    slot.get_or_insert_with(|| first.to_string());
                }
            }
            continue;
        };
        let (slot, value) = match std {
            StandardTag::TrackTitle(v) => (&mut info.title, v.to_string()),
            StandardTag::Artist(v) => (&mut info.artist, v.to_string()),
            StandardTag::Album(v) => (&mut info.album, v.to_string()),
            StandardTag::AlbumArtist(v) => (&mut info.album_artist, v.to_string()),
            StandardTag::Genre(v) => (&mut info.genre, v.to_string()),
            StandardTag::ReleaseDate(v) | StandardTag::RecordingDate(v) => match year_of(v) {
                Some(year) => (&mut date_year, year),
                None => continue,
            },
            StandardTag::ReleaseYear(v) | StandardTag::RecordingYear(v) => (&mut info.year, v.to_string()),
            _ => continue,
        };
        let value = if id3 { mend(&value) } else { std::borrow::Cow::Borrowed(value.as_str()) };
        let value = tidy(&value);
        // Первое непустое значение: повторы тегов (ID3v1 после ID3v2) не перебивают
        if slot.is_none() && !value.is_empty() {
            *slot = Some(value.to_string());
        }
    }
    if info.year.is_none() {
        info.year = date_year;
    }
}

/// «2102» (день и месяц) годом не считается без месяца и дня; решает поле «год».
fn year_of(date: &str) -> Option<String> {
    let date = date.trim();
    let year: String = date.chars().take(4).collect();
    let digits = year.len() == 4 && year.chars().all(|c| c.is_ascii_digit());
    digits.then_some(year)
}

fn cover_of(revision: &MetadataRevision) -> Option<&Visual> {
    let visuals = &revision.media.visuals;
    visuals
        .iter()
        .find(|v| v.usage == Some(StandardVisualKey::FrontCover))
        .or_else(|| visuals.first())
        .filter(|v| !v.data.is_empty())
}

fn sniff(data: &[u8]) -> &'static str {
    match data {
        [0xFF, 0xD8, ..] => "image/jpeg",
        [0x89, b'P', b'N', b'G', ..] => "image/png",
        [b'R', b'I', b'F', b'F', _, _, _, _, b'W', b'E', b'B', b'P', ..] => "image/webp",
        _ => "application/octet-stream",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn latin1_fields_with_cp1251_or_utf8_bytes_are_read_again() {
        let latin1 = |b: &[u8]| b.iter().map(|&c| c as char).collect::<String>();
        let cp1251 = [0xcf, 0xf0, 0xe8, 0xe2, 0xe5, 0xf2, 0x20, 0xec, 0xe8, 0xf0];
        assert_eq!(mend(&latin1(&cp1251)), "Привет мир");
        assert_eq!(mend(&latin1(&[0xb8, 0xeb, 0xea, 0xe0])), "ёлка");
        assert_eq!(mend(&latin1("Привет".as_bytes())), "Привет");
        // Слово из одних заглавных с акцентом без латиницы («ÀÉÎ») по байтам не отличить от cp1251 — станет кириллицей
        for kept in ["Björk", "Café del Mar", "Motörhead", "à la", "Привет", "ABBA"] {
            assert_eq!(mend(kept), kept);
        }
    }

    #[test]
    fn id3v1_only_mp3_gives_its_fields() {
        let dir = std::env::temp_dir().join(format!("pereliv-v1-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("старый.mp3");
        let ok = std::process::Command::new("ffmpeg")
            .args(["-v", "error", "-y", "-f", "lavfi", "-i", "sine=d=1", "-c:a", "libmp3lame", "-write_id3v2", "0"])
            .arg(&path)
            .status()
            .is_ok_and(|s| s.success());
        if !ok {
            return crate::no_ffmpeg("id3v1");
        }
        let mut tag = b"TAG".to_vec();
        for field in [&[0xcf, 0xf0, 0xe8, 0xe2, 0xe5, 0xf2][..], "Кино".as_bytes(), b"Album"] {
            tag.extend(field.iter().copied().chain(std::iter::repeat(0)).take(30));
        }
        tag.extend_from_slice(b"1988");
        tag.extend([0; 30]);
        tag.push(255);
        let mut file = std::fs::read(&path).unwrap();
        file.extend(tag);
        std::fs::write(&path, file).unwrap();
        let info = read_info(&path).unwrap();
        assert_eq!(
            (info.title.as_deref(), info.artist.as_deref(), info.album.as_deref(), info.year.as_deref()),
            (Some("Привет"), Some("Кино"), Some("Album"), Some("1988"))
        );
    }

    #[test]
    fn length_album_artist_and_genre_come_from_the_file() {
        let dir = std::env::temp_dir().join(format!("pereliv-info-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("поля.flac");
        let ok = std::process::Command::new("ffmpeg")
            .args(["-v", "error", "-y", "-f", "lavfi", "-i", "sine=d=2.5", "-ar", "44100"])
            .args(["-metadata", "album_artist=Сборник", "-metadata", "genre=Синти-поп"])
            .args(["-metadata", "title=ÅÄÖ", "-metadata", "artist=ÁÉÍÓÚ"])
            .arg(&path)
            .status()
            .is_ok_and(|s| s.success());
        if !ok {
            return crate::no_ffmpeg("поля");
        }
        let info = read_info(&path).unwrap();
        assert!(info.seconds.is_some_and(|s| (s - 2.5).abs() < 0.01), "{:?}", info.seconds);
        assert_eq!(info.album_artist.as_deref(), Some("Сборник"));
        assert_eq!(info.title.as_deref(), Some("ÅÄÖ"));
        assert_eq!(info.artist.as_deref(), Some("ÁÉÍÓÚ"));
        assert_eq!(info.genre.as_deref(), Some("Синти-поп"));
    }

    #[test]
    fn year_comes_from_a_full_date() {
        assert_eq!(year_of("2019-05-03").as_deref(), Some("2019"));
        assert_eq!(year_of(" 1999 ").as_deref(), Some("1999"));
        assert_eq!(year_of("май"), None);
    }

    #[test]
    fn picture_type_is_guessed_from_its_bytes() {
        assert_eq!(sniff(&[0xFF, 0xD8, 0xFF]), "image/jpeg");
        assert_eq!(sniff(b"\x89PNG\r\n"), "image/png");
        assert_eq!(sniff(b"RIFF\0\0\0\0WEBPVP8"), "image/webp");
        assert_eq!(sniff(b"??"), "application/octet-stream");
    }
}

#[cfg(test)]
mod multi_value_tests {
    use super::*;

    #[test]
    fn id3v24_several_values_give_the_first() {
        let frame = |id: &[u8], text: &[u8]| {
            let mut f = id.to_vec();
            let len = text.len() + 1;
            f.extend((0..4).rev().map(|i| ((len >> (7 * i)) & 0x7F) as u8));
            f.extend_from_slice(&[0, 0, 3]);
            f.extend_from_slice(text);
            f
        };
        let body = [frame(b"TPE1", b"Alpha\0Beta"), frame(b"TIT2", b"Song\0Other"), frame(b"TCON", b"Pop\0Rock")].concat();
        let len = body.len();
        let mut file = b"ID3\x04\x00\x00".to_vec();
        file.extend((0..4).rev().map(|i| ((len >> (7 * i)) & 0x7F) as u8));
        file.extend_from_slice(&body);
        for _ in 0..20 {
            file.extend_from_slice(&[0xFF, 0xFB, 0x90, 0x64]);
            file.extend(std::iter::repeat_n(0u8, 413));
        }
        let path = std::env::temp_dir().join(format!("pereliv-multi-{}.mp3", std::process::id()));
        std::fs::write(&path, &file).unwrap();
        let info = read_info(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        assert_eq!(info.artist.as_deref(), Some("Alpha"));
        assert_eq!(info.title.as_deref(), Some("Song"));
        assert_eq!(info.genre.as_deref(), Some("Pop"));
    }

    #[test]
    fn byte_order_mark_is_not_part_of_a_title() {
        assert_eq!(super::tidy("\u{feff}Песня "), "Песня");
        assert_eq!(super::tidy(" \u{feff} "), "");
    }
}
