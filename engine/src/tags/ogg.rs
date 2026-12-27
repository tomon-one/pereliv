//! FLAC в Ogg хранит теги и картинки в отдельных блоках FLAC.
//! Ogg (Vorbis и Opus): теги — комментарии во втором пакете потока, обложка — METADATA_BLOCK_PICTURE (PICTURE FLAC в base64).
//! Страницы заголовков (кроме первой) собираются заново; звуковые переносятся байт в байт,
//! у них меняются только номер и сумма, если число страниц заголовков изменилось.

use crate::i18n::tr;
use std::fs;
use std::path::Path;

use super::{Edit, TagError, failed, flac_picture, vorbis_key, with_comments};
use crate::loudness::parse_replay_gain;

struct Page {
    end: usize,
    serial: u32,
    sequence: u32,
    lacing: Vec<u8>,
    data_start: usize,
}

fn page_at(b: &[u8], at: usize) -> Option<Page> {
    let head = b.get(at..at + 27)?;
    if &head[..4] != b"OggS" || head[4] != 0 {
        return None;
    }
    let count = head[26] as usize;
    let lacing = b.get(at + 27..at + 27 + count)?.to_vec();
    let data_start = at + 27 + count;
    let end = data_start + lacing.iter().map(|&l| l as usize).sum::<usize>();
    if end > b.len() {
        return None;
    }
    Some(Page {
        end,
        serial: u32::from_le_bytes(head[14..18].try_into().ok()?),
        sequence: u32::from_le_bytes(head[18..22].try_into().ok()?),
        lacing,
        data_start,
    })
}

pub(super) fn write(path: &Path, temp: &Path, edit: &Edit) -> Result<(), TagError> {
    let b = super::read_all(path)?;
    let first = page_at(&b, 0).ok_or(TagError::Unsupported)?;
    let serial = first.serial;

    // Пакеты заголовков (Vorbis — три, Opus — два) кончаются на границе страницы
    let mut packets: Vec<Vec<u8>> = Vec::new();
    let mut packet = Vec::new();
    let mut wanted = None;
    let mut flac = false;
    let mut at = 0;
    let mut header_pages = 0u32;
    while wanted.is_none_or(|n| packets.len() < n) {
        let page = page_at(&b, at).ok_or_else(|| failed(tr("страница Ogg испорчена")))?;
        if page.serial != serial {
            return Err(TagError::Unsupported);
        }
        let mut from = page.data_start;
        for (i, &len) in page.lacing.iter().enumerate() {
            packet.extend_from_slice(&b[from..from + len as usize]);
            from += len as usize;
            if len < 255 {
                packets.push(std::mem::take(&mut packet));
                if wanted.is_none() {
                    wanted = Some(match &packets[0] {
                        p if p.starts_with(b"\x01vorbis") => 3,
                        p if p.starts_with(b"OpusHead") => 2,
                        p if first.end == 79 && first.lacing == [51] && p.starts_with(b"\x7fFLAC\x01")
                            && p.get(9..13) == Some(b"fLaC") => {
                            flac = true;
                            // При нулевом счётчике ориентируемся на флаг последнего блока.
                            usize::MAX
                        }
                        _ => return Err(TagError::Unsupported),
                    });
                }
                if flac && packets.len() > 1 {
                    let p = packets.last().unwrap();
                    let header = p.first_chunk().copied().map(u32::from_be_bytes).ok_or(TagError::Unsupported)?;
                    if p[0] == 0xff || (header & 0x00ff_ffff) as usize != p.len() - 4
                        || packets.len() == 2 && p[0] & 127 != 4 || packets.len() > 65536 {
                        return Err(TagError::Unsupported);
                    }
                    if p[0] & 128 != 0 { wanted = Some(packets.len()); }
                }
                if wanted.is_some_and(|n| packets.len() == n) && i + 1 != page.lacing.len() {
                    return Err(failed(tr("звук начинается посреди страницы заголовков")));
                }
            }
        }
        header_pages += 1;
        at = page.end;
    }
    if header_pages < 2 || page_at(&b, first.end).is_none() {
        return Err(failed(tr("первая страница Ogg не отдельная")));
    }

    if flac {
        let mut blocks = packets.drain(1..).map(|p| (p[0] & 127, p[4..].to_vec())).collect::<Vec<_>>();
        super::edit_blocks(&mut blocks, edit)?;
        let count = u16::try_from(blocks.len()).map_err(failed)?;
        packets[0][7..9].copy_from_slice(&count.to_be_bytes());
        for (i, (kind, body)) in blocks.into_iter().enumerate() {
            let header = super::block_header(kind, body.len(), i + 1 == count as usize)?;
            packets.push([header.as_slice(), &body].concat());
        }
    } else {
        edit_comments(&mut packets, edit)?;
    }
    let mut out = super::room(b.len() + packets.iter().skip(1).map(Vec::len).sum::<usize>())?;
    out.extend_from_slice(&b[..first.end]);
    if flac {
        out[first.data_start..first.end].copy_from_slice(&packets[0]);
        out[22..26].fill(0);
        let sum = crc(&out);
        out[22..26].copy_from_slice(&sum.to_le_bytes());
    }
    // Сегменты всех пакетов подряд, по 255 на страницу
    let mut segments: Vec<(u8, &[u8])> = Vec::new();
    for p in &packets[1..] {
        let mut rest = &p[..];
        loop {
            let (piece, tail) = rest.split_at(rest.len().min(255));
            segments.push((piece.len() as u8, piece));
            rest = tail;
            if piece.len() < 255 {
                break;
            }
        }
    }
    let mut sequence = 0u32;
    let mut continued = false;
    for page in segments.chunks(255) {
        sequence += 1;
        let lacing: Vec<u8> = page.iter().map(|(len, _)| *len).collect();
        let data: Vec<u8> = page.iter().flat_map(|(_, piece)| piece.iter().copied()).collect();
        push_page(&mut out, continued, serial, sequence, &lacing, &data);
        continued = lacing.last() == Some(&255);
    }
    let shift = sequence as i64 + 1 - header_pages as i64;

    // Страницы звука: номер сдвинут на разницу в страницах заголовков
    while at < b.len() {
        let Some(page) = page_at(&b, at) else {
            out.extend_from_slice(&b[at..]);
            break;
        };
        let raw = &b[at..page.end];
        if page.serial == serial && shift != 0 {
            let mut copy = raw.to_vec();
            let number = (page.sequence as i64 + shift) as u32;
            copy[18..22].copy_from_slice(&number.to_le_bytes());
            copy[22..26].copy_from_slice(&[0; 4]);
            let sum = crc(&copy);
            copy[22..26].copy_from_slice(&sum.to_le_bytes());
            out.extend_from_slice(&copy);
        } else {
            out.extend_from_slice(raw);
        }
        at = page.end;
    }
    fs::write(temp, &out).map_err(failed)
}

fn edit_comments(packets: &mut [Vec<u8>], edit: &Edit) -> Result<(), TagError> {
    let opus = packets[0].starts_with(b"OpusHead");
    let prefix: &[u8] = if opus { b"OpusTags" } else { b"\x03vorbis" };
    let comments = packets[1].strip_prefix(prefix).ok_or_else(|| failed(tr("второй пакет — не комментарии")))?;
    let mut changes: Vec<(&str, String)> =
        edit.fields().into_iter().map(|(f, v)| (vorbis_key(f), v.to_string())).collect();
    // Opus: R128_TRACK_GAIN (1/256 дБ от −23 LUFS, на 5 дБ тише нашего −18); ReplayGain рядом — для других плееров
    if let Some(gain) = &edit.gain
        && opus
    {
        let r128 = parse_replay_gain(gain).map(|db| (((db - 5.0) * 256.0).round() as i32).to_string());
        changes.push(("R128_TRACK_GAIN", r128.unwrap_or_default()));
    }
    if let Some(cover) = &edit.cover {
        let picture = match cover {
            Some(jpeg) => base64(&flac_picture(jpeg)?),
            None => String::new(),
        };
        changes.push(("METADATA_BLOCK_PICTURE", picture));
        changes.push(("COVERART", String::new()));
    }
    let changes: Vec<(&str, &str)> = changes.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let body = with_comments(comments, &changes).ok_or_else(|| failed(tr("испорчены комментарии")))?;
    packets[1] = [prefix, &body].concat();
    Ok(())
}

fn push_page(out: &mut Vec<u8>, continued: bool, serial: u32, sequence: u32, lacing: &[u8], data: &[u8]) {
    let start = out.len();
    out.extend_from_slice(b"OggS");
    out.push(0);
    out.push(if continued { 1 } else { 0 });
    out.extend_from_slice(&0u64.to_le_bytes());
    out.extend_from_slice(&serial.to_le_bytes());
    out.extend_from_slice(&sequence.to_le_bytes());
    out.extend_from_slice(&[0; 4]);
    out.push(lacing.len() as u8);
    out.extend_from_slice(lacing);
    out.extend_from_slice(data);
    let sum = crc(&out[start..]);
    out[start + 22..start + 26].copy_from_slice(&sum.to_le_bytes());
}

/// CRC-32 страницы Ogg: многочлен 0x04C11DB7, без отражения, с нуля (поле суммы при счёте — нули).
fn crc(bytes: &[u8]) -> u32 {
    let mut sum = 0u32;
    for &byte in bytes {
        sum ^= (byte as u32) << 24;
        for _ in 0..8 {
            sum = if sum & 0x8000_0000 != 0 { (sum << 1) ^ 0x04C1_1DB7 } else { sum << 1 };
        }
    }
    sum
}

fn base64(bytes: &[u8]) -> String {
    const ABC: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let n = (chunk[0] as u32) << 16 | (*chunk.get(1).unwrap_or(&0) as u32) << 8 | *chunk.get(2).unwrap_or(&0) as u32;
        for i in 0..4 {
            out.push(if i <= chunk.len() { ABC[(n >> (18 - 6 * i) & 63) as usize] as char } else { '=' });
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn page_needs_both_the_mark_and_version_zero() {
        let mut page = b"OggS".to_vec();
        page.extend([0u8; 22]);
        page.push(0);
        assert!(page_at(&page, 0).is_some());
        let mut newer = page.clone();
        newer[4] = 1;
        assert!(page_at(&newer, 0).is_none(), "версия не 0 — не страница Ogg");
        let mut other = page.clone();
        other[3] = b'X';
        assert!(page_at(&other, 0).is_none());
    }

    #[test]
    fn crc_and_base64_match_the_standards() {
        assert_eq!(base64(b"Man"), "TWFu");
        assert_eq!(base64(b"Ma"), "TWE=");
        assert_eq!(base64(b"M"), "TQ==");
        assert_eq!(crc(b"123456789"), 0x89A1_897F);
    }
}
