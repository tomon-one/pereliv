//! MPEG Audio и ADTS: теги ID3v2. Кадры переносятся байт в байт, убираются только кадры тронутых полей,
//! новые встают в конец. Есть место под тег (запас нулей) — звук не сдвигается.

use crate::i18n::tr;
use std::fs;
use std::path::Path;

use super::{Edit, Field, KEY, TagError, failed};

const PADDING: usize = 1024;

pub(super) fn write(path: &Path, temp: &Path, edit: &Edit) -> Result<(), TagError> {
    let bytes = super::read_all(path)?;
    let tag_end = if bytes.starts_with(b"ID3") && bytes.len() >= 10 { 10 + syncsafe(&bytes[6..10]) } else { 0 };
    if tag_end > bytes.len() {
        return Err(failed(tr("тег ID3 длиннее файла")));
    }
    // Под видом mp3 бывает другой формат: ID3 перед ним файл испортит
    let sound = bytes[tag_end..].iter().position(|&b| b != 0).map_or(tag_end, |n| tag_end + n);
    if bytes.get(sound) != Some(&0xFF) || bytes.get(sound + 1).is_none_or(|b| b & 0xE0 != 0xE0) {
        return Err(failed(tr("это не mp3")));
    }
    // Только ID3v1: новый ID3v2 читается первым, поля старого переходят в него, иначе название и исполнитель пропадут
    let carried = if tag_end == 0 { from_id3v1(&bytes, edit) } else { edit.clone() };
    let tag = retag(&bytes[..tag_end], &carried)?;
    // Место под весь файл сразу, с проверкой свободной памяти: рост обычным выделением ронял плеер при нехватке
    let mut out = super::room(tag.len() + bytes.len() - tag_end)?;
    out.extend_from_slice(&tag);
    out.extend_from_slice(&bytes[tag_end..]);
    id3v1(&mut out, edit);
    fs::write(temp, &out).map_err(failed)
}

/// Правка, дополненная полями ID3v1, которых она не трогает. Жанр — номером «(N)», как велит ID3v2.
fn from_id3v1(file: &[u8], edit: &Edit) -> Edit {
    let mut out = edit.clone();
    let Some(at) = file.len().checked_sub(128).filter(|&at| file[at..].starts_with(b"TAG")) else { return out };
    let tag = &file[at..];
    let [title, artist, album, year] = id3v1_fields(tag);
    out.title = out.title.or(title);
    out.artist = out.artist.or(artist);
    out.album = out.album.or(album);
    out.year = out.year.or(year);
    if out.genre.is_none() && tag[127] != 255 {
        out.genre = Some(format!("({})", tag[127]));
    }
    out
}

/// Название, исполнитель, альбом, год из 128 байт ID3v1 (начинаются с «TAG»). Кодировки в нём нет:
/// Latin-1, а в русских сборниках cp1251 или UTF-8 — читается как в [`crate::info::mend`].
pub(crate) fn id3v1_fields(tag: &[u8]) -> [Option<String>; 4] {
    let text = |start: usize, len: usize| {
        let value: String = tag[start..start + len].iter().take_while(|&&b| b != 0).map(|&b| b as char).collect();
        let value = crate::info::mend(&value).trim().to_string();
        (!value.is_empty()).then_some(value)
    };
    [text(3, 30), text(33, 30), text(63, 30), text(93, 4)]
}

/// Старый тег в последних 128 байтах: тронутое не-ASCII поле — пустым, иначе другие программы покажут прежнее.
fn id3v1(file: &mut [u8], edit: &Edit) {
    let Some(at) = file.len().checked_sub(128).filter(|&at| file[at..].starts_with(b"TAG")) else { return };
    for (field, value) in edit.fields() {
        let (start, len) = match field {
            Field::Title => (3, 30),
            Field::Artist => (33, 30),
            Field::Album => (63, 30),
            Field::Year => (93, 4),
            Field::Genre => {
                // Произвольный текст хранится в TCON. В ID3v1 не оставляем прежний номер.
                file[at + 127] = 255;
                continue;
            }
            Field::Gain => continue,
        };
        let slot = &mut file[at + start..at + start + len];
        slot.fill(0);
        if value.is_ascii() {
            let n = value.len().min(len);
            slot[..n].copy_from_slice(&value.as_bytes()[..n]);
        }
    }
}

/// Новый тег целиком из прежнего `bytes` (пусто — тега не было); влез в прежний размер — размер тот же. Годится и для WAV/AIFF (`riff.rs`).
pub(super) fn retag(bytes: &[u8], edit: &Edit) -> Result<Vec<u8>, TagError> {
    let (version, flags, frames, tag_end) = if bytes.starts_with(b"ID3") && bytes.len() >= 10 {
        let version = bytes[3];
        let flags = bytes[5];
        // Только 2.3 и 2.4 без рассинхронизации, расширенного заголовка и подвала: остальное вслепую править нельзя
        if !(version == 3 || version == 4) || flags & 0xD0 != 0 {
            return Err(TagError::Unsupported);
        }
        let end = 10 + syncsafe(&bytes[6..10]);
        if end > bytes.len() {
            return Err(failed(tr("тег ID3 длиннее файла")));
        }
        (version, flags, kept_frames(&bytes[10..end], version, edit)?, end)
    } else {
        (4, 0, Vec::new(), 0)
    };

    let mut body = frames;
    for (field, value) in edit.fields() {
        if !value.is_empty() {
            body.extend_from_slice(&text_frame(version, field, value));
        }
    }
    if let Some(Some(jpeg)) = &edit.cover {
        body.extend_from_slice(&frame(version, b"APIC", &[&[0u8][..], b"image/jpeg\0", &[3, 0], jpeg].concat()));
    }
    let old_room = tag_end.saturating_sub(10);
    let size = if body.len() <= old_room { old_room } else { body.len() + PADDING };

    let mut out = super::room(10 + size)?;
    out.extend_from_slice(b"ID3");
    out.extend_from_slice(&[version, 0, flags]);
    out.extend_from_slice(&to_syncsafe(size));
    out.extend_from_slice(&body);
    out.resize(10 + size, 0);
    Ok(out)
}

fn frames_of(field: Field) -> &'static [&'static [u8; 4]] {
    match field {
        Field::Title => &[b"TIT2"],
        Field::Artist => &[b"TPE1"],
        Field::Album => &[b"TALB"],
        // День и месяц (TDAT) без года смысла не имеют — уходят вместе с ним
        Field::Year => &[b"TYER", b"TDRC", b"TDAT"],
        Field::Genre => &[b"TCON"],
        Field::Gain => &[],
    }
}

fn kept_frames(tag: &[u8], version: u8, edit: &Edit) -> Result<Vec<u8>, TagError> {
    let fields = edit.fields();
    let gain = fields.iter().any(|(f, _)| *f == Field::Gain);
    // Иные программы пишут в 2.4 размеры обычным числом: они уходят в syncsafe
    let spans = frame_spans(tag, version == 3);
    let plain = version == 4 && spans.is_none();
    let spans = if plain { frame_spans(tag, true) } else { spans };
    let spans = spans.ok_or_else(|| failed(tr("кадры ID3 не разобрать")))?;
    let pictures: Vec<(usize, usize)> = spans.iter().copied().filter(|&(at, _)| &tag[at..at + 4] == b"APIC").collect();
    let gone: std::collections::HashSet<usize> = match &edit.cover {
        None => Default::default(),
        Some(None) => pictures.iter().map(|&(at, _)| at).collect(),
        Some(Some(_)) => {
            let kinds: Vec<Option<u32>> = pictures.iter().map(|&(at, end)| picture_kind(&tag[at + 10..end])).collect();
            pictures.iter().zip(super::replaced_pictures(&kinds)).filter(|(_, g)| *g).map(|(&(at, _), _)| at).collect()
        }
    };
    let drop = |at: usize, id: &[u8], payload: &[u8]| {
        (id == b"TXXX" && gain && is_gain(payload))
            || (id == b"APIC" && gone.contains(&at))
            || fields.iter().any(|(f, _)| frames_of(*f).iter().any(|x| &x[..] == id))
    };
    let mut kept = Vec::with_capacity(tag.len());
    for (at, end) in spans {
        if drop(at, &tag[at..at + 4], &tag[at + 10..end]) {
            continue;
        }
        kept.extend_from_slice(&tag[at..at + 4]);
        let size = end - at - 10;
        match plain {
            true => kept.extend_from_slice(&to_syncsafe(size)),
            false => kept.extend_from_slice(&tag[at + 4..at + 8]),
        }
        kept.extend_from_slice(&tag[at + 8..end]);
    }
    Ok(kept)
}

pub(crate) fn valid_frame_id(id: &[u8]) -> bool {
    id.iter().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit())
}

/// Размер в заголовке ID3v2.3 записан обычным числом, в ID3v2.4 — по 7 бит на байт.
pub(crate) fn frame_size(bytes: &[u8], plain: bool) -> usize {
    if plain {
        u32::from_be_bytes(bytes.try_into().expect("4 байта")) as usize
    } else {
        syncsafe(bytes)
    }
}

/// None — разбор не сошёлся (имя не из букв и цифр, кадр за тегом, в запасе не нули): лучше отказ, чем потерянный хвост.
fn frame_spans(tag: &[u8], plain: bool) -> Option<Vec<(usize, usize)>> {
    let mut spans = Vec::new();
    let mut at = 0;
    while at + 10 <= tag.len() && tag[at] != 0 {
        if !valid_frame_id(&tag[at..at + 4]) {
            return None;
        }
        let size = frame_size(&tag[at + 4..at + 8], plain);
        let end = (at + 10).checked_add(size)?;
        if end > tag.len() {
            return None;
        }
        spans.push((at, end));
        at = end;
    }
    tag[at..].iter().all(|&b| b == 0).then_some(spans)
}

/// Вид картинки APIC: после кодировки и MIME до нуля. None — кадр не разобрать.
fn picture_kind(payload: &[u8]) -> Option<u32> {
    payload.iter().skip(1).position(|&b| b == 0).and_then(|n| payload.get(n + 2)).map(|&k| k as u32)
}

fn is_gain(payload: &[u8]) -> bool {
    let Some((&encoding, text)) = payload.split_first() else { return false };
    let name: String = match encoding {
        // UTF-16 с меткой порядка или без (2 — big-endian)
        1 | 2 => {
            let mut units: Vec<u16> = Vec::new();
            let mut big = encoding == 2;
            let mut i = 0;
            if encoding == 1 && text.len() >= 2 {
                big = text[0] == 0xFE && text[1] == 0xFF;
                i = 2;
            }
            while i + 1 < text.len() {
                let unit = if big {
                    u16::from_be_bytes([text[i], text[i + 1]])
                } else {
                    u16::from_le_bytes([text[i], text[i + 1]])
                };
                if unit == 0 {
                    break;
                }
                units.push(unit);
                i += 2;
            }
            String::from_utf16_lossy(&units)
        }
        _ => {
            let end = text.iter().position(|&b| b == 0).unwrap_or(text.len());
            String::from_utf8_lossy(&text[..end]).into_owned()
        }
    };
    name.eq_ignore_ascii_case(KEY)
}

/// В 2.4 — UTF-8, в 2.3 — UTF-16 с меткой порядка (UTF-8 там нет).
fn text_frame(version: u8, field: Field, value: &str) -> Vec<u8> {
    let text = |s: &str| -> Vec<u8> {
        if version == 4 {
            [&[3u8][..], s.as_bytes()].concat()
        } else {
            let mut b = vec![1u8, 0xFF, 0xFE];
            b.extend(s.encode_utf16().flat_map(u16::to_le_bytes));
            b
        }
    };
    let (id, payload): (&[u8; 4], Vec<u8>) = match field {
        Field::Year if version == 4 => (b"TDRC", text(value)),
        Field::Gain => (b"TXXX", [&[0u8][..], KEY.as_bytes(), &[0], value.as_bytes()].concat()),
        field => (frames_of(field)[0], text(value)),
    };
    frame(version, id, &payload)
}

fn frame(version: u8, id: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let mut frame = id.to_vec();
    if version == 4 {
        frame.extend_from_slice(&to_syncsafe(payload.len()));
    } else {
        frame.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    }
    frame.extend_from_slice(&[0, 0]);
    frame.extend_from_slice(payload);
    frame
}

pub(crate) fn syncsafe(b: &[u8]) -> usize {
    b.iter().take(4).fold(0, |n, &x| (n << 7) | (x & 0x7F) as usize)
}

fn to_syncsafe(n: usize) -> [u8; 4] {
    [((n >> 21) & 0x7F) as u8, ((n >> 14) & 0x7F) as u8, ((n >> 7) & 0x7F) as u8, (n & 0x7F) as u8]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(id: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut f = id.to_vec();
        f.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        f.extend_from_slice(&[0, 0]);
        f.extend_from_slice(payload);
        f
    }

    #[test]
    fn only_the_gain_frame_changes_and_order_stays() {
        let title = frame(b"TIT2", b"\x00Bad Boy");
        let old_gain = frame(b"TXXX", b"\x00replaygain_track_gain\x00-10 dB");
        let artist = frame(b"TPE1", b"\x00Cascada");
        let tag = [title.clone(), old_gain, artist.clone(), vec![0; 40]].concat();
        let gain = Edit { gain: Some("-1 dB".into()), ..Edit::default() };
        let kept = kept_frames(&tag, 3, &gain).unwrap();
        assert_eq!(kept, [title.clone(), artist.clone()].concat());
        let rename = Edit { title: Some("Другое".into()), ..Edit::default() };
        let kept = kept_frames(&tag, 3, &rename).unwrap();
        assert_eq!(kept, tag[title.len()..tag.len() - 40].to_vec());
    }

    #[test]
    fn gain_names_are_found_in_any_encoding() {
        assert!(is_gain(b"\x00REPLAYGAIN_TRACK_GAIN\x00-1 dB"));
        assert!(is_gain(b"\x03replaygain_track_gain\x00-1 dB"));
        let utf16: Vec<u8> = [0xFF, 0xFE]
            .into_iter()
            .chain("replaygain_track_gain".encode_utf16().flat_map(u16::to_le_bytes))
            .chain([0, 0])
            .collect();
        assert!(is_gain(&[&[1u8][..], &utf16].concat()));
        assert!(!is_gain(b"\x00REPLAYGAIN_TRACK_PEAK\x000.9"));
    }

    fn plain_frame(id: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        [&id[..], &(payload.len() as u32).to_be_bytes(), &[0, 0], payload].concat()
    }

    #[test]
    fn plain_sizes_in_v24_keep_every_frame_and_become_syncsafe() {
        let long = vec![b'x'; 510];
        let frames = [plain_frame(b"USLT", &long), plain_frame(b"TPE1", b"\x03a"), plain_frame(b"TALB", b"\x03b")].concat();
        let edit = Edit { gain: Some("-3.00 dB".into()), ..Default::default() };
        let kept = kept_frames(&frames, 4, &edit).unwrap();
        let spans = frame_spans(&kept, false).unwrap();
        let ids: Vec<&[u8]> = spans.iter().map(|&(at, _)| &kept[at..at + 4]).collect();
        assert_eq!(ids, [b"USLT", b"TPE1", b"TALB"]);
    }

    #[test]
    fn broken_frames_are_refused_not_cut_short() {
        let mut frames = frame(b"TIT2", b"\x03a");
        frames.extend_from_slice(&[0, 0, b'j', b'u', b'n', b'k']);
        assert!(kept_frames(&frames, 4, &Edit::default()).is_err());
    }

    #[test]
    fn id3v1_fields_move_into_the_new_id3v2() {
        let mut v1 = vec![0u8; 128];
        v1[..3].copy_from_slice(b"TAG");
        v1[3..7].copy_from_slice(b"Song");
        v1[33..39].copy_from_slice(b"Singer");
        v1[93..97].copy_from_slice(b"1994");
        v1[127] = 17;
        let edit = Edit { gain: Some("-3.00 dB".into()), artist: Some("Другой".into()), ..Edit::default() };
        let carried = from_id3v1(&v1, &edit);
        assert_eq!(carried.title.as_deref(), Some("Song"));
        assert_eq!(carried.artist.as_deref(), Some("Другой"), "правка важнее старого");
        assert_eq!(carried.album, None);
        assert_eq!(carried.year.as_deref(), Some("1994"));
        assert_eq!(carried.genre.as_deref(), Some("(17)"));
        assert_eq!(carried.gain.as_deref(), Some("-3.00 dB"));
    }

    #[test]
    fn syncsafe_round_trips() {
        for n in [0, 127, 128, 112116, (1 << 28) - 1] {
            assert_eq!(syncsafe(&to_syncsafe(n)), n);
        }
    }
}
