//! WAV и AIFF: теги — блок ID3 внутри файла («id3 » в WAV, «ID3 » в AIFF). Тег собирает `id3.rs`.
//! Блоки переносятся байт в байт, меняется только блок тега (нет — встаёт в конец) и размер в заголовке.

use crate::i18n::tr;
use std::fs;
use std::path::Path;

use super::{Edit, TagError, failed, id3};

#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Kind {
    Wav,
    Aiff,
}

/// None — не WAV и не AIFF; RF64 тоже None: размеры устроены иначе.
pub(crate) fn kind_of(bytes: &[u8]) -> Option<Kind> {
    match (bytes.get(..4)?, bytes.get(8..12)?) {
        (b"RIFF", b"WAVE") => Some(Kind::Wav),
        (b"FORM", b"AIFF" | b"AIFC") => Some(Kind::Aiff),
        _ => None,
    }
}

/// None — файл обрывается посреди блока.
pub(crate) fn chunks(bytes: &[u8], kind: Kind) -> Option<Vec<([u8; 4], usize, usize)>> {
    let mut out = Vec::new();
    let mut at = 12;
    while at + 8 <= bytes.len() {
        let id: [u8; 4] = bytes[at..at + 4].try_into().ok()?;
        let size: [u8; 4] = bytes[at + 4..at + 8].try_into().ok()?;
        let len = match kind {
            Kind::Wav => u32::from_le_bytes(size),
            Kind::Aiff => u32::from_be_bytes(size),
        } as usize;
        let start = at + 8;
        // Последний блок звука бывает короче заявленного (недописанный файл) — не трогаем
        if start + len > bytes.len() {
            return None;
        }
        out.push((id, start, len));
        at = start + len + len % 2;
    }
    Some(out)
}

/// Правка, дополненная нетронутыми полями из родных блоков (WAV — INFO, AIFF — NAME/AUTH), текст UTF-8.
fn carried(bytes: &[u8], kind: Kind, chunks: &[([u8; 4], usize, usize)], edit: &Edit) -> Edit {
    let mut found: Vec<([u8; 4], String)> = Vec::new();
    for &(id, start, len) in chunks {
        let body = &bytes[start..start + len];
        match (kind, &id) {
            (Kind::Aiff, b"NAME" | b"AUTH") => found.push((id, text(body))),
            (Kind::Wav, b"LIST") if body.starts_with(b"INFO") => found.extend(info_list(body)),
            _ => {}
        }
    }
    let pick = |ids: &[&[u8; 4]]| found.iter().find(|(id, v)| ids.contains(&id) && !v.is_empty()).map(|(_, v)| v.clone());
    let mut out = edit.clone();
    out.title = out.title.or_else(|| pick(&[b"INAM", b"NAME"]));
    out.artist = out.artist.or_else(|| pick(&[b"IART", b"AUTH"]));
    out.album = out.album.or_else(|| pick(&[b"IPRD"]));
    out.year = out.year.or_else(|| pick(&[b"ICRD"]));
    out.genre = out.genre.or_else(|| pick(&[b"IGNR"]));
    out
}

/// Поля INFO, что переходят в ID3 ([carried]): после записи им место только там.
const OURS: [&[u8; 4]; 5] = [b"INAM", b"IART", b"IPRD", b"ICRD", b"IGNR"];

/// Тело LIST INFO без [OURS]; остальное (ICMT, ICOP, ISFT…) — как было.
fn info_without_ours(body: &[u8]) -> Vec<u8> {
    let mut out = body[..4].to_vec();
    let mut at = 4;
    while at + 8 <= body.len() {
        let sub: [u8; 4] = body[at..at + 4].try_into().unwrap_or_default();
        let n = u32::from_le_bytes(body[at + 4..at + 8].try_into().unwrap_or_default()) as usize;
        let end = (at + 8 + n + n % 2).min(body.len());
        if at + 8 + n > body.len() {
            break;
        }
        if !OURS.contains(&&sub) {
            out.extend_from_slice(&body[at..end]);
            if (end - at) % 2 == 1 {
                out.push(0);
            }
        }
        at = end;
    }
    out
}

fn text(raw: &[u8]) -> String {
    let end = raw.iter().position(|&c| c == 0).unwrap_or(raw.len());
    String::from_utf8_lossy(&raw[..end]).trim().to_string()
}

fn info_list(body: &[u8]) -> Vec<([u8; 4], String)> {
    let mut out = Vec::new();
    let mut at = 4;
    while at + 8 <= body.len() {
        let sub: [u8; 4] = body[at..at + 4].try_into().unwrap_or_default();
        let n = u32::from_le_bytes(body[at + 4..at + 8].try_into().unwrap_or_default()) as usize;
        let Some(value) = body.get(at + 8..at + 8 + n) else { break };
        out.push((sub, text(value)));
        at += 8 + n + n % 2;
    }
    out
}

/// Родные метаданные WAV и AIFF, которых нет в ревизии декодера.
/// Есть блок ID3 — пусто: при первой записи INFO переносится в ID3 ([carried]), стёртое там поле не должно вернуться.
pub(crate) fn riff_info(path: &Path) -> Vec<([u8; 4], String)> {
    use std::io::{Read, Seek, SeekFrom};
    let Ok(mut file) = fs::File::open(path) else { return Vec::new() };
    let mut head = [0u8; 12];
    if file.read_exact(&mut head).is_err() { return Vec::new(); }
    let Some(kind) = kind_of(&head) else { return Vec::new() };
    let mut found = Vec::new();
    let mut chunk = [0u8; 8];
    while file.read_exact(&mut chunk).is_ok() {
        let id: [u8; 4] = chunk[..4].try_into().unwrap_or_default();
        let size = chunk[4..].try_into().unwrap_or_default();
        let len = match kind {
            Kind::Wav => u32::from_le_bytes(size),
            Kind::Aiff => u32::from_be_bytes(size),
        } as usize;
        if is_tag(&id) {
            return Vec::new();
        }
        // Список больше мегабайта — не теги, а порча или чужие данные
        let list = kind == Kind::Wav && &id == b"LIST" && len >= 4;
        let field = kind == Kind::Aiff && matches!(&id, b"NAME" | b"AUTH");
        if (list || field) && len <= 1 << 20 {
            let mut body = vec![0u8; len + len % 2];
            if file.read_exact(&mut body).is_err() {
                break;
            }
            if field {
                if !found.iter().any(|(key, _)| *key == id) {
                    found.push((id, text(&body[..len])));
                }
            } else if body.starts_with(b"INFO") {
                found = info_list(&body[..len]);
            }
            continue;
        }
        if file.seek(SeekFrom::Current((len + len % 2) as i64)).is_err() {
            break;
        }
    }
    found
}

pub(crate) fn is_tag(id: &[u8; 4]) -> bool {
    id.eq_ignore_ascii_case(b"id3 ")
}

pub(super) fn write(path: &Path, temp: &Path, edit: &Edit) -> Result<(), TagError> {
    let bytes = super::read_all(path)?;
    let kind = kind_of(&bytes).ok_or(TagError::Unsupported)?;
    let chunks = chunks(&bytes, kind).ok_or_else(|| failed(tr("файл обрывается посреди блока")))?;
    let old = chunks.iter().find(|(id, ..)| is_tag(id));
    // Блока ID3 ещё нет: прежние теги из INFO, NAME/AUTH переходят в него
    let edit = match old {
        Some(_) => edit.clone(),
        None => carried(&bytes, kind, &chunks, edit),
    };
    let tag = id3::retag(old.map_or(&[][..], |&(_, start, len)| &bytes[start..start + len]), &edit)?;

    let size = |n: usize| match kind {
        Kind::Wav => (n as u32).to_le_bytes(),
        Kind::Aiff => (n as u32).to_be_bytes(),
    };
    let name = if kind == Kind::Wav { *b"id3 " } else { *b"ID3 " };
    let mut block = Vec::with_capacity(tag.len() + 9);
    block.extend_from_slice(&old.map_or(name, |&(id, ..)| id));
    block.extend_from_slice(&size(tag.len()));
    block.extend_from_slice(&tag);
    if tag.len() % 2 == 1 {
        block.push(0);
    }
    // Поля, что ведёт ID3, из родных блоков убираются: иначе ffprobe и другие программы видели прежнее название
    let mut out = super::room(bytes.len() + block.len())?;
    out.extend_from_slice(&bytes[..12]);
    let mut placed = false;
    for &(id, start, len) in &chunks {
        let body = &bytes[start..start + len];
        let own = match (kind, &id) {
            _ if is_tag(&id) => {
                if !placed {
                    out.extend_from_slice(&block);
                    placed = true;
                }
                continue;
            }
            (Kind::Aiff, b"NAME" | b"AUTH") => continue,
            (Kind::Wav, b"LIST") if body.starts_with(b"INFO") => Some(info_without_ours(body)),
            _ => None,
        };
        match own {
            // От INFO ничего не осталось — блок не нужен
            Some(kept) if kept.len() <= 4 => {}
            Some(kept) => {
                out.extend_from_slice(b"LIST");
                out.extend_from_slice(&size(kept.len()));
                out.extend_from_slice(&kept);
                if kept.len() % 2 == 1 {
                    out.push(0);
                }
            }
            None => {
                out.extend_from_slice(&bytes[start - 8..(start + len + len % 2).min(bytes.len())]);
                // Последний блок мог быть нечётным без добивки
                if out.len() % 2 == 1 {
                    out.push(0);
                }
            }
        }
    }
    if !placed {
        out.extend_from_slice(&block);
    }
    if out.len() - 8 > u32::MAX as usize {
        return Err(failed(tr("файл больше 4 ГБ")));
    }
    let total = size(out.len() - 8);
    out[4..8].copy_from_slice(&total);
    fs::write(temp, &out).map_err(failed)
}
