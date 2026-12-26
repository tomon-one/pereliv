// Сопоставляем только с открытой библиотекой. Пути из плейлиста не читаем с диска.
use super::{Error, HashMap, HashSet, Path, PathBuf, Result};
use crate::Session;
use std::path::Component;

const LIMIT: usize = 64 << 20;

fn local_path(line: &str) -> Option<PathBuf> {
    if let Some(uri) = line.strip_prefix("file://") {
        let path = uri.strip_prefix("localhost/").or_else(|| uri.strip_prefix('/'))?;
        if path.starts_with('/') { return None; }
        let mut bytes = Vec::with_capacity(path.len() + 1);
        bytes.push(b'/');
        let mut it = path.bytes();
        while let Some(b) = it.next() {
            bytes.push(if b == b'%' {
                let hi = (it.next()? as char).to_digit(16)?;
                let lo = (it.next()? as char).to_digit(16)?;
                (hi * 16 + lo) as u8
            } else { b });
        }
        if bytes.contains(&0) { return None; }
        return Some(String::from_utf8(bytes).ok()?.into());
    }
    if line.contains("://") || line.starts_with("//") || line.starts_with("\\\\") {
        return None;
    }
    Some(line.replace('\\', "/").into())
}

fn normalized(path: &Path) -> PathBuf {
    let mut result = PathBuf::new();
    for part in path.components() {
        match part {
            Component::ParentDir => { result.pop(); }
            Component::CurDir => {}
            _ => result.push(part),
        }
    }
    result
}

impl Session {
    // Пустая строка сохраняет существующий формат резервной копии .pereliv.
    pub fn export_file(&self, name: &str, destination: &str) -> Result<Vec<u8>> {
        if name.is_empty() { return self.export_collection(); }
        let list = self.playlists().iter().find(|p| p.name == name)
            .ok_or_else(|| Error::other(crate::i18n::tr("Нет такого списка")))?;
        if list.tracks().is_empty() { return Err(Error::other(crate::i18n::tr("В плейлисте нет доступных треков"))); }
        let base = Path::new(destination).parent();
        let mut out = String::from("#EXTM3U\n");
        for &id in list.tracks() {
            let path = &self.tracks[id].path;
            let relative = base.and_then(|folder| path.strip_prefix(folder).ok());
            let text = relative.unwrap_or(path).to_str()
                .ok_or_else(|| Error::other(crate::i18n::tr("Неверная кодировка пути")))?;
            if text.contains(['\n', '\r']) || text.ends_with(char::is_whitespace) {
                return Err(Error::other(crate::i18n::tr("Имя файла нельзя записать в M3U")));
            }
            if relative.is_some() { out.push_str("./"); }
            out.push_str(text);
            out.push('\n');
            if out.len() > LIMIT { return Err(Error::other(crate::i18n::tr("Файл больше 64 МиБ"))); }
        }
        Ok(out.into_bytes())
    }

    pub fn import_file(&mut self, data: &[u8], origin: &str) -> Result<(String, Option<Vec<usize>>)> {
        if origin.is_empty() { return self.import_collection(data); }
        if data.len() > LIMIT { return Err(Error::other(crate::i18n::tr("Файл больше 64 МиБ"))); }
        let file = Path::new(origin);
        let suffix = file.extension().and_then(|e| e.to_str()).unwrap_or_default();
        if !suffix.eq_ignore_ascii_case("m3u8") && !suffix.eq_ignore_ascii_case("m3u") {
            return Err(Error::other(crate::i18n::tr("Выбери файл M3U или M3U8")));
        }
        let text = std::str::from_utf8(data).ok().filter(|s| !s.contains('\0'))
            .ok_or_else(|| Error::other(crate::i18n::tr("Сохрани плейлист в UTF-8")))?;
        let index: HashMap<_,_> = self.tracks[..self.available].iter().enumerate()
            .map(|(i, t)| (t.path.as_path(), i)).collect();
        let base = file.parent().filter(|p| p.is_absolute()).unwrap_or(&self.folder);
        let mut seen = HashSet::new();
        let mut order = Vec::new();
        let (mut missing, mut duplicates) = (0, 0);
        for line in text.trim_start_matches('\u{feff}').lines().map(str::trim) {
            if line.is_empty() || line.starts_with('#') { continue; }
            // В Unix обратная косая бывает частью имени. Сначала пробуем его буквально.
            let literal = line.contains('\\').then(|| normalized(&base.join(line)));
            let id = literal.as_deref().and_then(|p| index.get(p).copied()).or_else(|| {
                let path = local_path(line)?;
                let exact = normalized(&base.join(&path));
                if let Some(&id) = index.get(exact.as_path()) { return Some(id); }
                // Перенос между ПК и телефоном. Не угадываем трек по одному имени файла.
                if path.is_relative() && let Some(&id) = index.get(normalized(&self.folder.join(&path)).as_path()) {
                    return Some(id);
                }
                let mut parts = path.components();
                parts.find(|part| matches!(part.as_os_str().to_str(), Some("Music" | "Музыка")))?;
                index.get(normalized(&self.folder.join(parts.as_path())).as_path()).copied()
            });
            match id {
                Some(i) if seen.insert(i) => order.push(i),
                Some(_) => duplicates += 1,
                None => missing += 1,
            }
        }
        if order.is_empty() { return Err(Error::other(crate::i18n::tr("В плейлисте нет треков из библиотеки"))); }
        let stem = file.file_stem().and_then(|n| n.to_str()).unwrap_or("").trim();
        if stem.is_empty() { return Err(Error::other(crate::i18n::tr("Введи новое название плейлиста"))); }
        let profile = self.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Списки не открыты")))?;
        let mut name = stem.to_owned();
        if profile.playlists.iter().any(|p| p.name == stem) {
            let names: HashSet<_> = profile.playlists.iter().map(|p| p.name.as_str()).collect();
            for n in 2.. {
                name = format!("{stem} ({n})");
                if !names.contains(name.as_str()) { break; }
            }
        }
        profile.create(&name, &self.tracks, &order)?;
        let count = order.len();
        Ok((crate::i18n::playlist_import(&name, count, missing, duplicates), None))
    }
}

#[test]
fn m3u_paths_do_not_resolve_streams_or_remote_hosts() {
    assert_eq!(local_path("file://localhost/Music/%23a%20b.flac").unwrap(), Path::new("/Music/#a b.flac"));
    assert_eq!(local_path(r"Music\album\2.flac").unwrap(), Path::new("Music/album/2.flac"));
    for path in ["https://radio/music", "file://host/a", "//host/Music/a", r"\\host\Music\a",
                 "file:///bad%", "file:///bad%xx", "file:///bad%00", "file:///bad%FF"] {
        assert!(local_path(path).is_none(), "{path}");
    }
}
