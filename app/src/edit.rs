//! Снимок для редактора. Проверка двух копий может выполняться вне потока сессии.
use super::{Session, Track, covers::Artwork, library::{self, Stamp}};
use pereliv_engine::{cover, tags};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::io::{Error, ErrorKind, Read, Result};
use std::path::{Path, PathBuf};

#[derive(Serialize, Deserialize)]
pub struct Editor {
    path: PathBuf,
    stamp: Stamp,
    #[serde(skip_deserializing)]
    size_label: String,
    pub fields: [String; 5],
    pub embedded: bool,
}

#[derive(Serialize, Deserialize)]
pub struct TagChange {
    pub(super) path: PathBuf,
    pub(super) before: Stamp,
    pub(super) after: Stamp,
}

impl Track {
    pub fn editor(&self) -> Result<Editor> {
        // Название для показа может быть именем файла, а в тегах поле пустое.
        let info = library::read_info(&self.path)?;
        if !self.stamp.matches(&self.path) {
            return Err(Error::other(crate::i18n::tr("Файл изменился. Обнови библиотеку")));
        }
        Ok(Editor {
            path: self.path.clone(), stamp: self.stamp,
            size_label: self.stamp.size_label(),
            fields: [info.title, info.artist, info.album, info.year, info.genre].map(Option::unwrap_or_default),
            embedded: matches!(self.artwork, Artwork::Embedded),
        })
    }
}

impl Editor {
    pub fn prepare_cover(input: impl Read) -> Result<Vec<u8>> {
        let mut bytes = Vec::new();
        input.take(cover::MAX_BYTES as u64 + 1).read_to_end(&mut bytes)?;
        cover::shrink(&bytes, cover::SIDE).map_err(Error::other)
    }

    /// Обложка — JPEG из prepare_cover, пустой вектор удаляет встроенную картинку.
    pub fn write(&self, fields: [&str; 5], jpeg: Option<Vec<u8>>) -> Result<Option<TagChange>> {
        self.write_to(fields, jpeg, None)
    }

    pub(super) fn write_to(&self, fields: [&str; 5], jpeg: Option<Vec<u8>>, copy: Option<&Path>) -> Result<Option<TagChange>> {
        let [title, artist, album, year, genre] = std::array::from_fn(|i| {
            let text = fields[i].trim();
            (text != self.fields[i]).then(|| text.to_owned())
        });
        let mut edit = tags::Edit { title, artist, album, year, genre, ..Default::default() };
        if let Some(year) = &edit.year && !year.is_empty()
            && (year.len() != 4 || !year.bytes().all(|b| b.is_ascii_digit())) {
            return Err(Error::other(crate::i18n::tr("Год — четыре цифры")));
        }
        edit.cover = match jpeg {
            Some(data) if data.is_empty() => self.embedded.then_some(None),
            Some(data) => Some(Some(data)),
            None => None,
        };
        if edit.title.is_none() && edit.artist.is_none() && edit.album.is_none()
            && edit.year.is_none() && edit.genre.is_none() && edit.cover.is_none() {
            return Ok(None);
        }
        let expected = |stat: &std::fs::Metadata| Stamp::from_metadata(stat).is_ok_and(|s| s == self.stamp);
        let stat = match copy {
            Some(dest) => tags::edit_copy_if(&self.path, dest, &edit, expected),
            None => tags::edit_tags_if(&self.path, &edit, expected),
        }.map_err(|error| match error {
            tags::TagError::Busy => Error::other(crate::i18n::tr("Файл занят или изменился. Открой редактор заново")),
            other => Error::other(other.to_string()),
        })?;
        Ok(Some(TagChange {
            path: self.path.clone(), before: self.stamp, after: Stamp::from_metadata(&stat)?,
        }))
    }
}

/// Одно и то же имя для кнопки редактора и списка переименований.
pub fn name_by_tags(artist: &str, title: &str) -> String {
    let artist = artist.trim();
    let mut name = String::with_capacity(artist.len() + title.len() + 3);
    let mut chars = artist.chars().chain(if artist.is_empty() { "" } else { " - " }.chars())
        .chain(title.trim().chars()).peekable();
    while let Some(c) = chars.next() {
        let c = match c {
            ':' if chars.peek().is_some_and(|c| c.is_whitespace()) => {
                name.truncate(name.trim_end().len());
                name.push_str(" - ");
                while chars.next_if(|c| c.is_whitespace()).is_some() {}
                continue;
            }
            '"' => '\'',
            '*' | '?' => continue,
            '/' | '\\' | ':' | '<' | '>' | '|' | '\0' => '-',
            '\x01'..='\x1f' | '\x7f' => ' ',
            _ => c,
        };
        if c != ' ' || !name.ends_with(' ') { name.push(c); }
    }
    let trim = |c: char| c == '.' || c.is_whitespace();
    name.truncate(name.trim_end_matches(trim).len());
    name.drain(..name.len() - name.trim_start_matches(trim).len());
    name
}

fn garbled(name: &str) -> bool {
    let (mut letters, mut latin) = (0, 0);
    for c in name.chars() {
        if matches!(c, '\u{fffd}' | '\u{80}'..='\u{9f}') { return true; }
        if c.is_alphabetic() {
            letters += 1;
            if ('À'..='ÿ').contains(&c) { latin += 1; }
        }
    }
    latin >= 3 && latin * 2 >= letters
}

fn target(path: &Path, stem: &str) -> Result<PathBuf> {
    let stem = stem.trim();
    if stem.is_empty() || stem.starts_with('.') || stem.contains(['/', '\\']) || stem.chars().any(char::is_control) {
        return Err(Error::other(crate::i18n::tr("Недопустимое имя файла")));
    }
    let ext = path.extension().and_then(|s| s.to_str()).ok_or_else(|| Error::other(crate::i18n::tr("Нет расширения")))?;
    let name = format!("{stem}.{ext}");
    if name.len() > 255 { return Err(Error::other(crate::i18n::tr("Имя длиннее 255 байт"))); }
    let dest = path.with_file_name(name);
    if dest.as_os_str().len() >= 4096 { return Err(Error::other(crate::i18n::tr("Путь длиннее 4095 байт"))); }
    Ok(dest)
}

#[cfg(target_os = "android")]
pub(super) fn media_target(path: &Path, stamp: Stamp, stem: &str) -> Result<PathBuf> {
    if !stamp.matches(path) { return Err(Error::other(crate::i18n::tr("Файл изменился или исчез"))); }
    if path.file_stem() == Some(stem.as_ref()) { return Ok(path.to_owned()); }
    if stem.contains([':', '*', '?', '"', '<', '>', '|']) {
        return Err(Error::other(crate::i18n::tr("Недопустимое имя файла")));
    }
    let dest = target(path, stem)?;
    if dest != path { check_free(path, &dest)?; }
    Ok(dest)
}

// Менять имя только у .wv нельзя: проиграется версия без коррекции.
// И наоборот, у нового имени может уже лежать чужой .wvc.
pub(super) fn check_wavpack_pair(path: &Path) -> Result<()> {
    if path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("wv"))
        && (path.with_extension("wvc").try_exists()? || path.with_extension("WVC").try_exists()?) {
        return Err(Error::other(crate::i18n::tr("Файлы .wv и .wvc нужно перемещать вместе")));
    }
    Ok(())
}

fn check_free(path: &Path, dest: &Path) -> Result<()> {
    check_wavpack_pair(path)?;
    check_wavpack_pair(dest)?;
    match std::fs::symlink_metadata(dest) {
        // На Android два написания одного имени могут указывать на один файл.
        Ok(stat) if cfg!(target_os = "android") && stat.is_file()
            && path.to_string_lossy().to_lowercase() == dest.to_string_lossy().to_lowercase()
            && Stamp::from_metadata(&stat)?.matches(path) => Ok(()),
        Ok(_) => Err(Error::other(crate::i18n::tr("Такой файл уже есть"))),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

// Даже если между предпросмотром и записью появился файл или ссылка,
// ядро не заменит его. На неподдерживаемой ФС обычный rename небезопасен.
pub(super) fn rename_no_replace(from: &Path, dest: &Path) -> Result<()> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let old = CString::new(from.as_os_str().as_bytes())?;
    let new = CString::new(dest.as_os_str().as_bytes())?;
    // SAFETY: обе строки с завершающим нулём живы до возврата из системного вызова.
    let result = unsafe {
        libc::syscall(libc::SYS_renameat2, libc::AT_FDCWD, old.as_ptr(),
            libc::AT_FDCWD, new.as_ptr(), libc::RENAME_NOREPLACE)
    };
    if result == 0 { Ok(()) } else { Err(Error::last_os_error()) }
}

fn move_file(from: &Path, dest: &Path, stamp: Stamp) -> Result<()> {
    check_wavpack_pair(from)?;
    check_wavpack_pair(dest)?;
    if !stamp.matches(from) { return Err(Error::other(crate::i18n::tr("Файл изменился или исчез"))); }
    rename_no_replace(from, dest).map_err(|e| match e.kind() {
        ErrorKind::AlreadyExists => Error::other(crate::i18n::tr("Такой файл уже есть")),
        ErrorKind::PermissionDenied => Error::other(crate::i18n::tr("Нет доступа к папке")),
        _ => e,
    })
}

#[derive(Serialize, Deserialize)]
pub struct Rename {
    pub from: PathBuf,
    stamp: Stamp,
    pub stem: String,
    pub blocked: Option<String>,
}

impl Rename {
    pub fn plan(tracks: &[Track]) -> Vec<Self> {
        let mut rows = Self::candidates(tracks);
        Self::check(&mut rows);
        rows
    }

    pub(super) fn candidates(tracks: &[Track]) -> Vec<Self> {
        let mut rows = Vec::new();
        for t in tracks {
            if !t.tagged || t.title.trim().is_empty() { continue; }
            let stem = name_by_tags(&t.artist, &t.title);
            if stem.is_empty() || t.path.file_stem() == Some(stem.as_ref()) { continue; }
            rows.push(Self { from: t.path.clone(), stamp: t.stamp, stem, blocked: None });
        }
        rows
    }

    // В Qt проверку занятых имён на диске выполняет пул передач.
    pub(super) fn check(rows: &mut [Self]) {
        let mut taken = HashSet::new();
        for row in rows {
            row.blocked = target(&row.from, &row.stem).and_then(|dest| {
                if garbled(&row.stem) { return Err(Error::other(crate::i18n::tr("Повреждена кодировка тегов"))); }
                if !taken.insert((row.from.parent(), dest.file_name().unwrap().to_string_lossy().to_lowercase())) {
                    return Err(Error::other(crate::i18n::tr("То же имя у другого трека")));
                }
                check_free(&row.from, &dest)
            }).err().map(|e| e.to_string());
        }
    }

    pub(super) fn apply(rows: impl IntoIterator<Item = Self>) -> Changes {
        let mut result = Changes::default();
        for row in rows {
            if row.blocked.is_some() { continue; }
            let moved = target(&row.from, &row.stem).and_then(|to| {
                move_file(&row.from, &to, row.stamp)?;
                Ok(to)
            });
            match moved {
                Ok(to) => { result.moved.insert(row.from, to); }
                Err(e) => result.errors.push(format!("{}: {e}", row.from.display())),
            }
        }
        result
    }
}

#[derive(Default, Serialize, Deserialize)]
pub struct Changes {
    #[serde(skip)]
    pub(super) reread: bool,
    pub(super) edit: Option<TagChange>,
    pub(super) moved: HashMap<PathBuf, PathBuf>,
    pub errors: Vec<String>,
    pub(super) removed: Option<PathBuf>,
}

impl Changes {
    pub fn changed(&self) -> bool { self.edit.is_some() || !self.moved.is_empty() || self.removed.is_some() }
}

impl Editor {
    pub(super) fn save(&self, fields: [&str; 5], jpeg: Option<Vec<u8>>, stem: &str) -> Result<Changes> {
        let dest = if self.path.file_stem() == Some(stem.as_ref()) {
            None
        } else {
            let path = target(&self.path, stem)?;
            if path != self.path { check_free(&self.path, &path)?; Some(path) } else { None }
        };
        let mut changes = Changes { edit: self.write(fields, jpeg)?, ..Default::default() };
        if let Some(to) = dest {
            let stamp = changes.edit.as_ref().map_or(self.stamp, |edit| edit.after);
            match move_file(&self.path, &to, stamp) {
                Ok(()) => { changes.moved.insert(self.path.clone(), to); }
                Err(e) if changes.edit.is_some() => changes.errors.push(crate::i18n::tags_saved(&e)),
                Err(e) => return Err(e),
            }
        }
        Ok(changes)
    }
}

impl Session {
    // На Linux фоновая запись ReplayGain тоже меняет файл. На Android
    // она отключена, поэтому службу можно не занимать на время записи.
    fn edit_files(&mut self, write: impl FnOnce() -> Result<Changes>) -> Result<Vec<String>> {
        let running = self.sweep.is_some();
        self.stop_sweep();
        let mut changes = match write() {
            Ok(changes) if changes.changed() => changes,
            other => {
                if running { self.start_sweep(); }
                return other.map(|changes| changes.errors);
            }
        };
        let errors = std::mem::take(&mut changes.errors);
        self.refresh_files(changes)?;
        self.save()?;
        Ok(errors)
    }

    pub fn rename(&mut self, rows: Vec<Rename>) -> Result<Vec<String>> {
        if rows.iter().all(|row| row.blocked.is_some()) { return Ok(Vec::new()); }
        self.edit_files(|| Ok(Rename::apply(rows)))
    }

    pub fn save_track(&mut self, editor: &Editor, fields: [&str; 5], jpeg: Option<Vec<u8>>, stem: &str) -> Result<()> {
        let errors = self.edit_files(|| editor.save(fields, jpeg, stem))?;
        match errors.into_iter().next() {
            Some(message) => Err(Error::other(message)),
            None => Ok(()),
        }
    }
}

#[cfg(target_os = "linux")]
impl Session {
    /// Вызывать только после подтверждения выбранного способа удаления.
    pub fn remove_file(&mut self, track: &Track, permanently: bool) -> Result<()> {
        if !self.library().iter().any(|t| t.path == track.path && t.stamp == track.stamp) {
            return Err(Error::other(crate::i18n::tr("Трек исчез или изменился")));
        }
        self.edit_files(|| Changes::remove(&track.path, track.stamp, permanently)).map(drop)
    }
}

#[cfg(target_os = "linux")]
impl Changes {
    pub(super) fn remove(path: &Path, stamp: Stamp, permanently: bool) -> Result<Self> {
        if !stamp.matches(path) { return Err(Error::other(crate::i18n::tr("Файл изменился или исчез"))); }
        check_wavpack_pair(path)?;
        if permanently {
            std::fs::remove_file(path)?;
        } else {
            // Недоступная корзина никогда не превращает действие в удаление навсегда.
            let output = std::process::Command::new("timeout")
                .args(["-s", "KILL", "30", "gio", "trash", "--"]).arg(path).output()?;
            if !output.status.success() {
                let reason = String::from_utf8_lossy(&output.stderr);
                return Err(Error::other(if reason.trim().is_empty() {
                    crate::i18n::tr("Корзина недоступна или том не отвечает")
                } else { reason.trim() }.to_owned()));
            }
        }
        Ok(Self { removed: Some(path.to_owned()), ..Default::default() })
    }
}
