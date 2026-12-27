use super::{Track, covers::{Artwork, Pictures}, leveling::Update, profile};
use pereliv_engine::{decode::ReadError, info};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{BufReader, Error, ErrorKind, Result};
use std::path::{Path, PathBuf};
use std::os::unix::fs::MetadataExt;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub(super) struct Stamp {
    device: u64,
    inode: u64,
    pub modified: SystemTime,
    size: u64,
}

fn size_label(bytes: u64) -> String {
    let value = match bytes {
        0..1024 => crate::i18n::bytes(bytes),
        1024..1_048_576 => crate::i18n::kb((bytes + 512) / 1024),
        1_048_576..1_073_741_824 => crate::i18n::mb(bytes as f64 / 1_048_576.),
        _ => crate::i18n::gb(bytes as f64 / 1_073_741_824.),
    };
    if pereliv_engine::i18n::language() == "ru" && bytes >= 1_048_576 { value.replace('.', ",") } else { value }
}

impl Stamp {
    pub(super) fn size_label(&self) -> String {
        size_label(self.size)
    }

    pub fn from_metadata(stat: &fs::Metadata) -> Result<Self> {
        Ok(Self {
            device: stat.dev(), inode: stat.ino(), size: stat.len(), modified: stat.modified()?,
        })
    }

    pub fn matches(self, path: &Path) -> bool {
        pereliv_engine::media_metadata(path).and_then(|stat| Self::from_metadata(&stat)).is_ok_and(|stamp| stamp == self)
    }

    // В формате 0.1.1 уже есть размер и время до миллисекунд.
    fn identity(self) -> [u64; 3] {
        let nanos = self.modified.duration_since(UNIX_EPOCH).unwrap_or_default().subsec_nanos();
        [self.device, self.inode, u64::from(nanos % 1_000_000)]
    }

    fn millis(self) -> i64 {
        self.modified.duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as i64
    }
}

#[derive(Default, Deserialize, Serialize)]
#[serde(default, rename_all = "camelCase")]
struct Cached {
    path: PathBuf,
    modified: i64,
    size: u64,
    added: Option<i64>,
    title: Option<String>,
    artist: Option<String>,
    album_artist: Option<String>,
    album: Option<String>,
    seconds: Option<f64>,
    gain_db: Option<f64>,
    own_gain_db: Option<f64>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    write_later: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    gain_file: Option<[u64; 3]>,
    year: Option<String>,
    genre: Option<String>,
    has_cover: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    away: bool,
    #[serde(flatten)]
    extra: serde_json::Map<String, serde_json::Value>,
}

pub(super) fn read_info(path: &Path) -> Result<info::TrackInfo> {
    info::read_info(path).map_err(|error| {
        let reason = match error {
            ReadError::Open(e) if e.kind() == ErrorKind::PermissionDenied => crate::i18n::tr("нет доступа к файлу"),
            ReadError::Open(_) => crate::i18n::tr("не удалось открыть файл"),
            ReadError::Broken(_) => crate::i18n::tr("файл повреждён"),
            ReadError::Unsupported(_) => crate::i18n::tr("формат не распознан или не поддерживается"),
        };
        Error::other(format!("{}: {reason}", path.display()))
    })
}

impl Cached {
    fn matches(&self, stamp: Stamp) -> bool {
        self.modified == stamp.millis() && self.size == stamp.size
            && self.gain_file.is_none_or(|file| file == stamp.identity())
    }

    fn update(&mut self, stamp: Stamp, replaced: bool, fresh: Option<info::TrackInfo>) -> Result<bool> {
        let modified = stamp.millis();
        // У некоторых MP3 нет длительности в заголовке. Замер всё равно действителен.
        if fresh.is_none() && !replaced && !self.away && self.matches(stamp) {
            return Ok(false);
        }
        let info = match fresh { Some(info) => info, None => read_info(&self.path)? };
        self.extra.remove("gone");
        *self = Self {
            path: std::mem::take(&mut self.path), modified, size: stamp.size, added: self.added.or(Some(modified)),
            title: info.title, artist: info.artist, album: info.album, album_artist: info.album_artist,
            seconds: info.seconds, gain_db: info.gain_db, own_gain_db: None, gain_file: None, write_later: false,
            year: info.year, genre: info.genre, has_cover: info.has_cover, away: false,
            extra: std::mem::take(&mut self.extra),
        };
        Ok(true)
    }

    fn track(self, stamp: Stamp, artwork: Artwork, previous: Option<&Track>) -> Track {
        let artist = self.artist.unwrap_or_default();
        let album = self.album.unwrap_or_default();
        let tagged = self.title.is_some();
        let year = year(self.year.as_deref());
        let title = self.title.unwrap_or_else(|| {
            self.path.file_stem().unwrap_or_default().to_string_lossy().into_owned()
        });
        let key = format!("{title}\0{artist}\0{album}");
        // Альбомы обычно идут подряд. Делим строку без отдельного словаря исполнителей.
        let artist = match previous {
            Some(t) if t.artist.as_ref() == artist => t.artist.clone(),
            _ => artist.into(),
        };
        Track {
            path: self.path, stamp, artwork, title: title.into(), artist, key, tagged, year,
            added: self.added.unwrap_or(self.modified),
            album_artist_genre: (self.album_artist.is_some() || self.genre.is_some())
                .then(|| Box::new((self.album_artist.unwrap_or_default(), self.genre.unwrap_or_default()))),
            duration_ms: duration_ms(self.seconds),
            gain_db: self.own_gain_db.unwrap_or_else(|| self.gain_db.unwrap_or_default().min(0.)),
            measured: self.own_gain_db.is_some(),
            tag_gain_db: self.gain_db,
            write_later: self.write_later,
        }
    }
}

fn read_rows(dir: &Path, writable: &mut bool) -> Result<Vec<Cached>> {
    for name in ["library.json", "library.json.good"] {
        let file = match fs::File::open(dir.join(name)) {
            Ok(file) => file,
            Err(e) if e.kind() == ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        };
        match serde_json::from_reader::<_, Vec<Cached>>(BufReader::new(file)) {
            Ok(rows) => return Ok(rows),
            Err(e) => {
                *writable = false;
                eprintln!("{name}: {e}");
            }
        }
    }
    Ok(Vec::new())
}

fn cache(rows: Vec<Cached>, writable: &mut bool) -> HashMap<PathBuf, Cached> {
    let mut by_path = HashMap::with_capacity(rows.len());
    for mut row in rows {
        let path = std::mem::take(&mut row.path);
        if path.as_os_str().is_empty() || by_path.insert(path, row).is_some() {
            *writable = false;
            eprintln!("{}", crate::i18n::tr("library.json: повреждён или повторяется путь"));
        }
    }
    by_path
}

pub(super) fn clear_gains(dir: &Path) -> Result<()> {
    let mut writable = true;
    let mut rows = read_rows(dir, &mut writable)?;
    if !writable { return Err(Error::other(crate::i18n::tr("Повреждён кэш библиотеки"))); }
    let mut dirty = false;
    for row in &mut rows {
        dirty |= row.own_gain_db.take().is_some() || row.gain_file.is_some() || row.write_later;
        row.gain_file = None;
        row.write_later = false;
    }
    if dirty { profile::save(dir, "library.json", &rows)?; }
    Ok(())
}

pub(super) fn save_gains(dir: &Path, gains: &HashMap<PathBuf, (Stamp, Update)>) -> Result<()> {
    let mut writable = true;
    let mut rows = read_rows(dir, &mut writable)?;
    if !writable || rows.is_empty() {
        return Err(Error::other(crate::i18n::tr("Не удалось прочитать library.json для записи замеров")));
    }
    let mut seen = HashSet::with_capacity(rows.len());
    if rows.iter().any(|row| row.path.as_os_str().is_empty() || !seen.insert(&row.path)) {
        return Err(Error::other(crate::i18n::tr("library.json: повреждён или повторяется путь")));
    }
    drop(seen);
    let mut dirty = false;
    for row in &mut rows {
        let Some(&(before, update)) = gains.get(&row.path) else { continue };
        if !row.away && row.matches(before) && update.stamp.matches(&row.path) {
            if before != update.stamp {
                row.gain_db = Some(update.gain);
                row.modified = update.stamp.millis();
                row.size = update.stamp.size;
            }
            row.own_gain_db = Some(update.gain);
            row.gain_file = Some(update.stamp.identity());
            row.write_later = update.write_later;
            dirty = true;
        }
    }
    if dirty {
        profile::save(dir, "library.json", &rows)?;
    }
    Ok(())
}

#[derive(Default)]
pub(super) struct Scan {
    files: HashMap<PathBuf, Stamp>,
    pub moved: HashMap<PathBuf, PathBuf>,
    replaced: HashSet<PathBuf>,
    pub audio_changed: bool,
    fresh: HashMap<PathBuf, info::TrackInfo>,
    pub edited: Option<super::TagChange>,
    pub removed: Option<PathBuf>,
    pub pictures: Pictures,
    pub issues: Vec<String>,
    pub failed: Vec<PathBuf>,
}

impl Track {
    fn matches_info(&self, info: &info::TrackInfo) -> bool {
        let (artist, genre) = self.album_artist_genre.as_deref()
            .map_or(("", ""), |(a, g)| (a.as_str(), g.as_str()));
        self.tagged.then_some(self.title.as_ref()) == info.title.as_deref()
            && self.artist.as_ref() == info.artist.as_deref().unwrap_or_default()
            && self.album() == info.album.as_deref().unwrap_or_default()
            && artist == info.album_artist.as_deref().unwrap_or_default()
            && genre == info.genre.as_deref().unwrap_or_default()
            && self.year == year(info.year.as_deref())
            && self.duration_ms == duration_ms(info.seconds)
            && self.tag_gain_db == info.gain_db
            && matches!(self.artwork, Artwork::Embedded) == info.has_cover
    }
}

fn year(value: Option<&str>) -> Option<u16> {
    value.and_then(|text| text.parse().ok()).filter(|year| (1000..=9999).contains(year))
}

fn duration_ms(seconds: Option<f64>) -> i64 {
    (seconds.unwrap_or_default() * 1000.).round() as i64
}

impl super::Session {
    // Только при открытии настроек библиотеки, без обращения к файлам.
    pub(super) fn library_summary(&self) -> String {
        let (ms, bytes) = self.library().iter().fold((0u64, 0u64), |(ms, bytes), t| {
            (ms.saturating_add(t.duration_ms.max(0) as u64), bytes.saturating_add(t.stamp.size))
        });
        summary(self.available, ms, bytes)
    }
}

fn summary(count: usize, ms: u64, bytes: u64) -> String {
    let noun = match (pereliv_engine::i18n::language(), count % 10, count % 100) {
        ("en", _, _) => if count == 1 { "track" } else { "tracks" },
        (_, _, 11..=14) => "треков",
        (_, 1, _) => "трек",
        (_, 2..=4, _) => "трека",
        _ => "треков",
    };
    let minutes = ms.saturating_add(30_000) / 60_000;
    let duration = if minutes < 60 {
        crate::i18n::minutes(minutes)
    } else {
        crate::i18n::hours(minutes / 60, minutes % 60)
    };
    format!("{count} {noun} · {duration} · {}", size_label(bytes))
}

#[test]
fn summary_matches_library_description() {
    assert_eq!(summary(0, 0, 0), "0 треков · 0 мин · 0 Б");
    assert_eq!(summary(21, 29_999, 1536), "21 трек · 0 мин · 2 КБ");
    assert_eq!(summary(102, 3_570_000, 1_572_864), "102 трека · 1 ч 0 мин · 1,5 МБ");
    assert_eq!(summary(114, 5_760_000, 1 << 30), "114 треков · 1 ч 36 мин · 1,0 ГБ");
}

use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

pub(super) fn watch() -> Result<OwnedFd> {
    let fd = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
    if fd < 0 { return Err(Error::last_os_error()); }
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn observe(fd: &OwnedFd, dir: &Path) -> Result<()> {
    use std::os::unix::ffi::OsStrExt;
    let path = std::ffi::CString::new(dir.as_os_str().as_bytes())?;
    let events = libc::IN_CREATE | libc::IN_CLOSE_WRITE | libc::IN_DELETE | libc::IN_MOVED_FROM
        | libc::IN_MOVED_TO | libc::IN_MOVE_SELF | libc::IN_DELETE_SELF | libc::IN_ONLYDIR;
    if unsafe { libc::inotify_add_watch(fd.as_raw_fd(), path.as_ptr(), events) } < 0 {
        return Err(Error::last_os_error());
    }
    Ok(())
}

#[cfg(test)]
pub(super) fn initial(folder: &Path) -> Result<Scan> {
    rescan(folder, &[], &[], &Default::default(), None)
}

pub(super) fn rescan(folder: &Path, previous: &[Track], retry: &[PathBuf], changes: &super::Changes, watch: Option<&OwnedFd>) -> Result<Scan> {
    let mut files = HashMap::with_capacity(previous.len());
    let mut pictures = Pictures::default();
    let mut issues = Vec::new();
    let mut pending = vec![folder.to_owned()];
    while let Some(dir) = pending.pop() {
        // Подписка до чтения папки, без отдельного обхода и дескрипторов на каждый трек.
        if let Some(fd) = watch && let Err(e) = observe(fd, &dir) {
            issues.push(crate::i18n::watch_failed(&e, dir.display()));
        }
        let entries = match fs::read_dir(&dir) {
            Ok(entries) => entries,
            Err(e) if dir == folder => return Err(Error::new(e.kind(), format!("{}: {e}", dir.display()))),
            Err(e) => {
                issues.push(format!("{}: {e}", dir.display()));
                continue;
            }
        };
        for entry in entries {
            let entry = match entry {
                Ok(entry) => entry,
                Err(e) => {
                    issues.push(format!("{}: {e}", dir.display()));
                    continue;
                }
            };
            let path = entry.path();
            let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
                issues.push(crate::i18n::encoding(path.display()));
                continue;
            };
            let kind = match entry.file_type() {
                Ok(kind) => kind,
                Err(e) => {
                    issues.push(format!("{}: {e}", path.display()));
                    continue;
                }
            };
            if kind.is_dir() {
                if !name.starts_with('.') && !matches!(name, "$RECYCLE.BIN" | "RECYCLER" | "System Volume Information" | "FOUND.000") {
                    pending.push(path);
                }
                continue;
            }
            if !kind.is_file() || name.starts_with(".pereliv-tmp-")
                || cfg!(target_os = "android") && (name.starts_with(".trashed-") || name.starts_with(".pending-")) {
                continue;
            }
            let ext = path.extension().unwrap_or_default().to_string_lossy().to_ascii_lowercase();
            if Pictures::supported(&ext) {
                pictures.consider(&dir, path, &entry);
                continue;
            }
            if !supported(&ext) { continue; }
            match entry.metadata().and_then(|stat| Stamp::from_metadata(&stat)) {
                Ok(stamp) => { files.insert(path, stamp); }
                Err(e) => issues.push(format!("{}: {e}", path.display())),
            }
        }
    }
    #[cfg(target_os = "android")]
    super::android::DOCUMENTS.with_borrow(|paths| {
        for path in paths {
            if !path.starts_with(folder) || files.contains_key(path) { continue; }
            let ext = path.extension().unwrap_or_default().to_string_lossy().to_ascii_lowercase();
            if !supported(&ext) { continue; }
            match pereliv_engine::media_metadata(path).and_then(|stat| Stamp::from_metadata(&stat)) {
                Ok(stamp) => { files.insert(path.clone(), stamp); }
                Err(e) => issues.push(format!("{}: {e}", path.display())),
            }
        }
    });
    // Повторная ошибка одного файла не должна останавливать LUFS и сортировать всю библиотеку.
    let mut failed = Vec::new();
    for path in retry {
        if files.contains_key(path) && let Err(error) = read_info(path) {
            files.remove(path);
            failed.push(path.clone());
            issues.push(error.to_string());
        }
    }
    // Внешний трек из очереди не входит в previous. При переносе с другого
    // тома меняется и inode, поэтому нужен точный путь из операции.
    let mut moved = HashMap::new();
    for (from, to) in &changes.moved {
        if !from.starts_with(folder) && files.contains_key(to) {
            moved.insert(from.clone(), to.clone());
        }
    }
    let mut missing = false;
    let mut replaced = HashSet::new();
    let mut fresh = HashMap::new();
    for t in previous {
        if changes.removed.as_ref() == Some(&t.path) { continue; }
        // Свои переименования уже известны. Поиск по inode нужен только для остальных.
        if !changes.moved.is_empty() && let Some(to) = changes.moved.get(&t.path) {
            let expected = changes.edit.as_ref().filter(|e| e.path == t.path && e.before == t.stamp)
                .map_or(t.stamp, |e| e.after);
            if files.get(to) == Some(&expected) {
                moved.insert(t.path.clone(), to.clone());
                continue;
            }
        }
        match files.get(&t.path) {
            None => missing = true,
            Some(stamp) if *stamp != t.stamp => {
                replaced.insert(t.path.clone());
            }
            // Редактор мог сохранить размер и mtime. Оставляем в памяти только
            // изменившиеся теги. При временной ошибке остаётся прежняя запись.
            Some(_) if changes.reread => match read_info(&t.path) {
                Ok(info) if !t.matches_info(&info) => { fresh.insert(t.path.clone(), info); }
                Ok(_) => {}
                Err(error) => issues.push(error.to_string()),
            },
            _ => {}
        }
    }
    // После замены тега той же длины размер и время могут остаться прежними.
    if let Some(edit) = &changes.edit {
        let path = changes.moved.get(&edit.path).unwrap_or(&edit.path);
        if files.get(path) == Some(&edit.after) { replaced.insert(path.clone()); }
    }
    let audio_changed = changes.removed.is_some() || !fresh.is_empty() || missing || !moved.is_empty() || !replaced.is_empty() || files.len() != previous.len();

    // Узнаём переименованный файл даже без тегов. Несколько жёстких ссылок
    // на один inode не дают однозначного соответствия.
    if missing {
        let mut missing = HashMap::new();
        for t in previous {
            missing.entry(t.stamp).and_modify(|path| *path = None).or_insert(Some(&t.path));
        }
        let mut unique = HashMap::new();
        for (path, stamp) in &files {
            if let Some(Some(old)) = missing.get(stamp) && !files.contains_key(*old) && !replaced.contains(path) {
                unique.entry(*old).and_modify(|new| *new = None).or_insert(Some(path));
            }
        }
        for (old, new) in unique {
            if let Some(new) = new && !moved.contains_key(old) {
                moved.insert(old.clone(), new.clone());
            }
        }
    }
    if let Some(path) = &changes.removed {
        moved.remove(path);
        if files.contains_key(path) { return Err(Error::other(crate::i18n::tr("Файл всё ещё в библиотеке"))); }
    }
    Ok(Scan { fresh, edited: None, removed: changes.removed.clone(), files, moved, replaced, audio_changed, pictures, issues, failed })
}

pub(super) fn supported(ext: &str) -> bool {
    matches!(ext, "flac" | "wv" | "ape" | "wma" | "mp1" | "mp2" | "mp3" | "aac" | "adts" | "m4a" | "m4b" | "mp4" | "ogg" | "oga" | "opus"
        | "wav" | "aif" | "aiff" | "aifc" | "caf") || (pereliv_engine::decode::ZVELL_ENABLED && ext == "zvell")
}

pub(super) fn outside(path: &Path) -> Result<Track> {
    let stat = pereliv_engine::media_metadata(path)?;
    let ext = path.extension().unwrap_or_default().to_string_lossy().to_ascii_lowercase();
    if !stat.is_file() || !supported(&ext) {
        return Err(Error::other(crate::i18n::tr("Нужен обычный аудиофайл")));
    }
    let stamp = Stamp::from_metadata(&stat)?;
    let mut row = Cached { path: path.to_owned(), ..Default::default() };
    row.update(stamp, true, None)?;
    let art = if row.has_cover { Artwork::Embedded } else { Artwork::Missing };
    Ok(row.track(stamp, art, None))
}

// Если каталог не изменился, оставляем записи на месте. Не строим ещё
// одну таблицу со всеми тегами и второй массив записей одновременно.
fn unchanged(scan: &Scan, rows: &[Cached]) -> Option<Vec<Stamp>> {
    if rows.len() != scan.files.len() || !scan.moved.is_empty() || scan.removed.is_some()
        || !scan.replaced.is_empty() || !scan.fresh.is_empty() || scan.edited.is_some() {
        return None;
    }
    let mut seen = HashSet::with_capacity(rows.len());
    let mut stamps = Vec::with_capacity(rows.len());
    for row in rows {
        let (path, &stamp) = scan.files.get_key_value(&row.path)?;
        if path.as_os_str() != row.path.as_os_str() || row.away || !row.matches(stamp) || !seen.insert(path) {
            return None;
        }
        stamps.push(stamp);
    }
    Some(stamps)
}

#[test]
fn unchanged_cache_requires_one_current_row_per_file() {
    let stamp = Stamp { device: 1, inode: 2, size: 3, modified: UNIX_EPOCH };
    let other = Stamp { inode: 4, ..stamp };
    let mut scan = Scan::default();
    scan.files.insert("a".into(), stamp);
    scan.files.insert("b".into(), other);
    let row = |name: &str| Cached { path: name.into(), size: 3, ..Default::default() };
    let mut rows = [row("b"), row("a")];
    assert!(unchanged(&scan, &rows).is_some_and(|s| s == [other, stamp]));
    assert!(unchanged(&scan, &[row("a"), row("a")]).is_none());
    rows[0].away = true;
    assert!(unchanged(&scan, &rows).is_none());
    rows[0].away = false;
    rows[0].gain_file = Some(stamp.identity());
    assert!(unchanged(&scan, &rows).is_none());
    rows[0].gain_file = None;
    scan.replaced.insert("a".into());
    assert!(unchanged(&scan, &rows).is_none());
}

fn load_rows(scan: &mut Scan, profile: Option<&Path>) -> Result<(Vec<Cached>, Vec<Stamp>)> {
    let mut writable = true;
    let mut dirty = false;
    let saved = profile.map(|dir| read_rows(dir, &mut writable)).transpose()?.unwrap_or_default();
    if let Some(stamps) = unchanged(scan, &saved) {
        scan.files = HashMap::new();
        return Ok((saved, stamps));
    }
    let mut cached = cache(saved, &mut writable);
    if let Some(path) = &scan.removed { dirty |= cached.remove(path).is_some(); }
    for (old, new) in &scan.moved {
        if let Some(row) = cached.remove(old) {
            cached.insert(new.clone(), row);
            dirty = true;
        }
    }
    let count = scan.files.len();
    let mut rows = Vec::with_capacity(count);
    let mut stamps = Vec::with_capacity(count);
    for (path, stamp) in std::mem::take(&mut scan.files) {
        let replaced = scan.replaced.contains(&path);
        let old = cached.remove(&path);
        let known = old.is_some();
        let mut row = old.unwrap_or_default();
        row.path = path;
        // Замер остаётся при перечитывании того же файла и правке со сверенными отсчётами.
        let fresh = scan.fresh.remove(&row.path);
        let keep = fresh.is_some() && row.matches(stamp);
        let gain = (keep || scan.edited.as_ref().is_some_and(|edit| edit.path == row.path
            && edit.after == stamp && row.matches(edit.before)))
            .then_some(row.own_gain_db).flatten().map(|gain| (gain, row.write_later));
        match row.update(stamp, replaced, fresh) {
            Ok(changed) => {
                if changed && let Some((gain, later)) = gain {
                    row.own_gain_db = Some(gain);
                    row.gain_file = Some(stamp.identity());
                    row.write_later = later;
                }
                dirty |= changed;
                rows.push(row);
                stamps.push(stamp);
            }
            Err(e) => {
                scan.issues.push(e.to_string());
                scan.failed.push(row.path.clone());
                if known {
                    cached.insert(std::mem::take(&mut row.path), row);
                }
            }
        }
    }
    if let Some(dir) = profile && writable && (dirty || cached.values().any(|row| !row.away)) {
        let visible = rows.len();
        rows.reserve_exact(cached.len());
        for (path, mut old) in cached {
            old.path = path;
            old.away = true;
            rows.push(old);
        }
        profile::save(dir, "library.json", &rows)?;
        rows.truncate(visible);
    }
    Ok((rows, stamps))
}

pub(super) fn load(scan: &mut Scan, profile: Option<&Path>, order: &str, down: bool) -> Result<Vec<Track>> {
    let (mut rows, stamps) = load_rows(scan, profile)?;
    let mut indexed: Vec<_> = (0..rows.len()).collect();
    if profile.is_some() {
        indexed.sort_by_cached_key(|&i| {
            let row = &rows[i];
            sort_key(order, row.added.unwrap_or(row.modified),
                row.title.as_deref().unwrap_or_else(|| row.path.file_stem().and_then(|s| s.to_str()).unwrap_or_default()),
                row.album_artist.as_deref().or(row.artist.as_deref()).unwrap_or_default(),
                row.album.as_deref().unwrap_or_default(), &row.path)
        });
        if down && order != "own" {
            indexed.reverse();
        }
    } else {
        indexed.sort_unstable_by_key(|&i| &rows[i].path);
    }
    let albums = album_folders(&rows);
    let mut tracks = Vec::with_capacity(indexed.len());
    for i in indexed {
        let row = std::mem::take(&mut rows[i]);
        let dir = row.path.parent().unwrap();
        let artwork = if row.has_cover {
            Artwork::Embedded
        } else if albums.contains(dir) {
            Artwork::Album(scan.pictures.get(dir).cloned())
        } else {
            Artwork::Missing
        };
        tracks.push(row.track(stamps[i], artwork, tracks.last()));
    }
    Ok(tracks)
}

// Для папки важны все треки, в том числе со встроенной обложкой.
fn album_folders(rows: &[Cached]) -> HashSet<PathBuf> {
    let mut folders: HashMap<_, _> = rows.iter().filter(|row| !row.has_cover)
        .map(|row| (row.path.parent().unwrap(), (None, false))).collect();
    if folders.is_empty() { return HashSet::new(); }
    for row in rows {
        let dir = row.path.parent().unwrap();
        let Some((name, incomplete)) = folders.get_mut(dir) else { continue };
        let album = fold(row.album.as_deref().unwrap_or_default().trim());
        if album.is_empty() {
            *incomplete = true;
        } else if name.is_none() {
            *name = Some(album);
        } else if name.as_ref() != Some(&album) {
            folders.remove(dir);
        }
    }
    folders.into_iter().filter_map(|(dir, (album, incomplete))| {
        let album = album?;
        let matches = !incomplete || fold(dir.file_name()?.to_str()?.trim()) == album;
        matches.then(|| dir.to_owned())
    }).collect()
}

// Та же свёртка, что в library.dart версии 0.1.1.
fn sort_key<'a>(by: &str, added: i64, title: &str, artist: &str, album: &str, path: &'a Path)
    -> (std::cmp::Reverse<i64>, [String; 3], &'a Path) {
    let fields = match by {
        "title" => [title, artist, album],
        "album" => [album, artist, title],
        _ => [artist, album, title],
    };
    (std::cmp::Reverse(if by == "added" { added } else { 0 }), fields.map(fold), path)
}

pub(super) fn sort(ids: &mut [usize], tracks: &[Track], by: &str, down: bool) {
    if by != "own" {
        ids.sort_by_cached_key(|&id| {
            let t = &tracks[id];
            let artist = t.album_artist_genre.as_ref().map(|pair| pair.0.as_str())
                .filter(|s| !s.is_empty()).unwrap_or(&t.artist);
            sort_key(by, t.added, &t.title, artist, t.album(), &t.path)
        });
    }
    if down { ids.reverse(); }
}

// В key уже есть все три поля через NUL. Один временный буфер на весь запрос.
impl super::Session {
    pub fn search(&self, query: &str) -> Vec<i32> {
        let query = fold(query);
        let words: Vec<_> = query.split_whitespace().collect();
        let mut text = String::new();
        self.library().iter().enumerate().filter_map(|(id, t)| {
            if !words.is_empty() {
                text.clear();
                fold_into(&t.key, &mut text);
                if !words.iter().all(|w| text.contains(w)) { return None; }
            }
            Some(id as i32)
        }).collect()
    }
}

fn fold(text: &str) -> String {
    let mut key = String::with_capacity(text.len());
    fold_into(text, &mut key);
    key
}

fn fold_into(text: &str, key: &mut String) {
    for c in text.chars() {
        match c {
            'А'..='Я' => key.push(char::from_u32(c as u32 + 32).unwrap()),
            'а'..='я' => key.push(c),
            'Ё' => key.push('е'),
            c if c.is_ascii() => key.push(c.to_ascii_lowercase()),
            c => for lower in c.to_lowercase() { fold_letter(lower, key); },
        }
    }
}

fn fold_letter(c: char, key: &mut String) {
    match c {
        'ё' => key.push('е'),
        '\u{306}' if key.ends_with('и') => { key.pop(); key.push('й'); }
        '\u{300}'..='\u{36f}' => {}
        'æ' => key.push_str("ae"),
        'œ' => key.push_str("oe"),
        'ß' => key.push_str("ss"),
        'þ' => key.push_str("th"),
        'à'..='ſ' => {
            let plain = ["aàáâãäåāăą", "cçćĉċč", "dďđð", "eèéêëēĕėęě", "gĝğġģ", "hĥħ",
                "iìíîïĩīĭįı", "jĵ", "kķ", "lĺļľŀł", "nñńņňŉ", "oòóôõöøōŏő", "rŕŗř",
                "sśŝşš", "tţťŧ", "uùúûüũūŭůűų", "wŵ", "yýÿŷ", "zźżž"]
                .into_iter().find(|letters| letters.contains(c));
            key.push(plain.and_then(|s| s.chars().next()).unwrap_or(c));
        }
        _ => key.push(c),
    }
}
