//! m4a: теги — атомы moov/udta/meta/ilst, поправка — свободный `----` (`com.apple.iTunes`, `replaygain_track_gain`).
//! Меняются только атомы тронутых полей. Если moov перед звуком вырос, рост гасится блоком `free` за moov,
//! без него — сдвигом ссылок (stco/co64). У «кусочных» m4a сдвиг ссылкам не вредит; с абсолютными (база в tfhd, mfra) файл не трогается.

use crate::i18n::tr;
use std::fs;
use std::path::Path;

use super::{Edit, Field, TagError, failed};

const MEAN: &[u8] = b"com.apple.iTunes";
const NAME: &str = "replaygain_track_gain";

#[derive(Clone, Copy)]
struct Atom {
    kind: [u8; 4],
    start: usize,
    head: usize,
    end: usize,
}

impl Atom {
    fn body(&self) -> usize {
        self.start + self.head
    }
}

fn atoms(b: &[u8], from: usize, to: usize) -> Result<Vec<Atom>, TagError> {
    let mut out = Vec::new();
    let mut at = from;
    while at + 8 <= to {
        let size32 = u32::from_be_bytes(b[at..at + 4].try_into().expect("4 байта"));
        let kind: [u8; 4] = b[at + 4..at + 8].try_into().expect("4 байта");
        let (size, head) = match size32 {
            0 => (to - at, 8),
            1 if at + 16 <= to => (u64::from_be_bytes(b[at + 8..at + 16].try_into().expect("8 байт")) as usize, 16),
            n => (n as usize, 8),
        };
        if size < head || size > to - at {
            return Err(failed(tr("испорчен атом mp4")));
        }
        out.push(Atom { kind, start: at, head, end: at + size });
        at += size;
    }
    Ok(out)
}

fn child(b: &[u8], parent: Atom, skip: usize, kind: &[u8; 4]) -> Result<Option<Atom>, TagError> {
    Ok(atoms(b, parent.body() + skip, parent.end)?.into_iter().find(|a| &a.kind == kind))
}

fn atom_of(field: Field) -> &'static [u8; 4] {
    match field {
        Field::Title => b"\xA9nam",
        Field::Artist => b"\xA9ART",
        Field::Album => b"\xA9alb",
        Field::Year => b"\xA9day",
        Field::Genre => b"\xA9gen",
        Field::Gain => b"----",
    }
}

pub(super) fn write(path: &Path, temp: &Path, edit: &Edit) -> Result<(), TagError> {
    let mut b = super::read_all(path)?;
    let top = atoms(&b, 0, b.len())?;
    let moov = *top.iter().find(|a| &a.kind == b"moov").ok_or(TagError::Unsupported)?;
    let udta = child(&b, moov, 0, b"udta")?.ok_or(TagError::Unsupported)?;
    // meta — «полный» атом: 4 байта версии и флагов перед детьми
    let meta = child(&b, udta, 0, b"meta")?.ok_or(TagError::Unsupported)?;
    let ilst = child(&b, meta, 4, b"ilst")?.ok_or(TagError::Unsupported)?;

    let fields = edit.fields();
    let mut content = Vec::with_capacity(ilst.end - ilst.start);
    // Картинки после первой (передней) при замене остаются, и из второго атома covr тоже
    let mut other_covers = Vec::new();
    let mut front_seen = false;
    for item in atoms(&b, ilst.body(), ilst.end)? {
        if &item.kind == b"covr" && matches!(edit.cover, Some(Some(_))) {
            let skip = usize::from(!front_seen);
            front_seen = true;
            for picture in atoms(&b, item.body(), item.end)?.into_iter().skip(skip) {
                other_covers.extend_from_slice(&b[picture.start..picture.end]);
            }
        }
        let touched = fields.iter().any(|(f, _)| match f {
            Field::Gain => &item.kind == b"----" && freeform_name(&b, item).is_ok_and(|n| n.eq_ignore_ascii_case(NAME)),
            Field::Genre => &item.kind == b"gnre" || &item.kind == atom_of(*f),
            f => &item.kind == atom_of(*f),
        }) || (&item.kind == b"covr" && edit.cover.is_some());
        if !touched {
            content.extend_from_slice(&b[item.start..item.end]);
        }
    }
    for (field, value) in fields {
        if value.is_empty() {
            continue;
        }
        match field {
            Field::Gain => content.extend_from_slice(&gain_atom(value)),
            f => content.extend_from_slice(&wrap(atom_of(f), &data(1, value.as_bytes()))),
        }
    }
    if let Some(Some(jpeg)) = &edit.cover {
        content.extend_from_slice(&wrap(b"covr", &[data(13, jpeg), other_covers].concat()));
    }
    let new_ilst = wrap(b"ilst", &content);
    let grow = new_ilst.len() as i64 - (ilst.end - ilst.start) as i64;

    let after: Vec<Atom> = top.iter().filter(|a| a.start >= moov.end).copied().collect();
    let media_after = after.iter().any(|a| &a.kind == b"mdat" || &a.kind == b"moof");
    let mut free = None;
    if media_after && grow != 0 {
        let next = after.first().copied();
        if let Some(f) = next.filter(|f| matches!(&f.kind, b"free" | b"skip") && (f.end - f.start) as i64 - grow >= 8) {
            free = Some(f);
        } else if top.iter().any(|a| &a.kind == b"moof") {
            if absolute_fragments(&b, &top)? {
                return Err(TagError::Unsupported);
            }
        } else {
            shift_chunks(&mut b, moov, grow)?;
        }
    }

    let mut out = super::room(b.len() + new_ilst.len())?;
    out.extend_from_slice(&b[..ilst.start]);
    out.extend_from_slice(&new_ilst);
    match free {
        Some(f) => {
            out.extend_from_slice(&b[ilst.end..f.start]);
            let size = ((f.end - f.start) as i64 - grow) as usize;
            out.extend_from_slice(&(size as u32).to_be_bytes());
            out.extend_from_slice(b"free");
            out.resize(out.len() + size - 8, 0);
            out.extend_from_slice(&b[f.end..]);
        }
        None => out.extend_from_slice(&b[ilst.end..]),
    }
    // Размеры предков ilst: стоят раньше него, места не меняли
    for parent in [moov, udta, meta] {
        grow_size(&mut out, parent, grow)?;
    }
    fs::write(temp, &out).map_err(failed)
}

fn freeform_name(b: &[u8], item: Atom) -> Result<String, TagError> {
    let name = atoms(b, item.body(), item.end)?.into_iter().find(|a| &a.kind == b"name");
    Ok(match name {
        Some(n) if n.body() + 4 <= n.end => String::from_utf8_lossy(&b[n.body() + 4..n.end]).into_owned(),
        _ => String::new(),
    })
}

fn wrap(kind: &[u8; 4], content: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(8 + content.len());
    out.extend_from_slice(&((8 + content.len()) as u32).to_be_bytes());
    out.extend_from_slice(kind);
    out.extend_from_slice(content);
    out
}

fn data(kind: u8, payload: &[u8]) -> Vec<u8> {
    wrap(b"data", &[&[0u8, 0, 0, kind][..], &[0u8; 4], payload].concat())
}

fn gain_atom(value: &str) -> Vec<u8> {
    let full = |kind: &[u8; 4], text: &[u8]| wrap(kind, &[&[0u8; 4][..], text].concat());
    wrap(b"----", &[full(b"mean", MEAN), full(b"name", NAME.as_bytes()), data(1, value.as_bytes())].concat())
}

fn grow_size(b: &mut [u8], a: Atom, grow: i64) -> Result<(), TagError> {
    if a.head == 16 {
        let size = u64::from_be_bytes(b[a.start + 8..a.start + 16].try_into().expect("8 байт")) as i64 + grow;
        b[a.start + 8..a.start + 16].copy_from_slice(&(size as u64).to_be_bytes());
    } else {
        let size = u32::from_be_bytes(b[a.start..a.start + 4].try_into().expect("4 байта")) as i64 + grow;
        let size = u32::try_from(size).map_err(|_| failed(tr("атом mp4 слишком велик")))?;
        b[a.start..a.start + 4].copy_from_slice(&size.to_be_bytes());
    }
    Ok(())
}

fn shift_chunks(b: &mut [u8], moov: Atom, grow: i64) -> Result<(), TagError> {
    let mut tables = Vec::new();
    for trak in atoms(b, moov.body(), moov.end)?.into_iter().filter(|a| &a.kind == b"trak") {
        let mut at = Some(trak);
        for kind in [b"mdia", b"minf", b"stbl"] {
            if let Some(a) = at {
                at = child(b, a, 0, kind)?;
            }
        }
        let Some(stbl) = at else { continue };
        tables.extend(atoms(b, stbl.body(), stbl.end)?.into_iter().filter(|a| matches!(&a.kind, b"stco" | b"co64")));
    }
    for t in tables {
        let wide = &t.kind == b"co64";
        let count = u32::from_be_bytes(b[t.body() + 4..t.body() + 8].try_into().expect("4 байта")) as usize;
        let step = if wide { 8 } else { 4 };
        let first = t.body() + 8;
        if first + count * step > t.end {
            return Err(failed(tr("испорчена таблица ссылок mp4")));
        }
        for i in 0..count {
            let at = first + i * step;
            if wide {
                let v = u64::from_be_bytes(b[at..at + 8].try_into().expect("8 байт"));
                if v as usize >= moov.end {
                    b[at..at + 8].copy_from_slice(&((v as i64 + grow) as u64).to_be_bytes());
                }
            } else {
                let v = u32::from_be_bytes(b[at..at + 4].try_into().expect("4 байта"));
                if v as usize >= moov.end {
                    let moved = u32::try_from(v as i64 + grow).map_err(|_| failed(tr("ссылка mp4 вне 4 ГБ")))?;
                    b[at..at + 4].copy_from_slice(&moved.to_be_bytes());
                }
            }
        }
    }
    Ok(())
}

fn absolute_fragments(b: &[u8], top: &[Atom]) -> Result<bool, TagError> {
    if top.iter().any(|a| &a.kind == b"mfra") {
        return Ok(true);
    }
    for moof in top.iter().filter(|a| &a.kind == b"moof") {
        for traf in atoms(b, moof.body(), moof.end)?.into_iter().filter(|a| &a.kind == b"traf") {
            if let Some(tfhd) = child(b, traf, 0, b"tfhd")? {
                let flags = u32::from_be_bytes(b[tfhd.body()..tfhd.body() + 4].try_into().expect("4 байта")) & 0xFF_FFFF;
                if flags & 1 != 0 {
                    return Ok(true);
                }
            }
        }
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn atom_with_a_64_bit_size_is_read_whole() {
        let mut b = 1u32.to_be_bytes().to_vec();
        b.extend_from_slice(b"free");
        b.extend_from_slice(&24u64.to_be_bytes());
        b.extend([7u8; 8]);
        b.extend_from_slice(&8u32.to_be_bytes());
        b.extend_from_slice(b"skip");
        let found = atoms(&b, 0, b.len()).unwrap();
        assert_eq!(found.len(), 2);
        assert_eq!((found[0].head, found[0].end, found[0].body()), (16, 24, 16));
        assert_eq!(&found[1].kind, b"skip");
        // Пустой атом с 64-битным размером ровно до конца — тоже атом
        let edge = [1u32.to_be_bytes().to_vec(), b"free".to_vec(), 16u64.to_be_bytes().to_vec()].concat();
        assert_eq!(atoms(&edge, 0, edge.len()).unwrap().len(), 1);
        // Размер 1 без места под 64 бита — порча, а не атом
        let cut = [1u32.to_be_bytes().to_vec(), b"free".to_vec(), vec![0; 4]].concat();
        assert!(atoms(&cut, 0, cut.len()).is_err());
    }

    #[test]
    fn second_covr_atom_survives_a_new_front_cover() {
        let ilst = wrap(b"ilst", &[wrap(b"covr", &data(13, b"PIC-ONE")), wrap(b"covr", &data(13, b"PIC-TWO"))].concat());
        let meta = wrap(b"meta", &[&[0u8; 4][..], &ilst].concat());
        let file = [wrap(b"ftyp", b"M4A "), wrap(b"moov", &wrap(b"udta", &meta))].concat();
        let dir = std::env::temp_dir().join(format!("pereliv-covr-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let (path, temp) = (dir.join("a.m4a"), dir.join("a.tmp"));
        fs::write(&path, &file).unwrap();
        write(&path, &temp, &Edit { cover: Some(Some(b"PIC-NEW".to_vec())), ..Edit::default() }).unwrap();
        let out = fs::read(&temp).unwrap();
        fs::remove_dir_all(&dir).unwrap();
        let find = |needle: &[u8]| out.windows(needle.len()).position(|w| w == needle);
        let (new, b) = (find(b"PIC-NEW").expect("новая обложка"), find(b"PIC-TWO").expect("вторая картинка цела"));
        assert!(new < b, "новая — передняя");
        assert!(find(b"PIC-ONE").is_none(), "прежняя передняя заменена");
    }

    #[test]
    fn size_that_wraps_past_zero_is_refused() {
        let mut b = wrap(b"free", b"");
        let at = b.len();
        b.extend_from_slice(&1u32.to_be_bytes());
        b.extend_from_slice(b"uuid");
        // at + size даёт ноль: обход вернулся бы к началу
        b.extend_from_slice(&(0u64.wrapping_sub(at as u64)).to_be_bytes());
        assert!(atoms(&b, 0, b.len()).is_err());
    }

    #[test]
    fn gain_atom_reads_back_by_name() {
        let atom = gain_atom("-3.25 dB");
        let parsed = atoms(&atom, 0, atom.len()).unwrap();
        assert_eq!(&parsed[0].kind, b"----");
        assert_eq!(freeform_name(&atom, parsed[0]).unwrap(), NAME);
        assert!(atom.ends_with(b"-3.25 dB"));
    }

    #[test]
    fn broken_atoms_are_refused() {
        let mut bad = wrap(b"moov", &[0; 8]);
        bad[3] = 200;
        assert!(atoms(&bad, 0, bad.len()).is_err());
    }
}
