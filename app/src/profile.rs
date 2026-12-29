use super::{Queue, Repeat, Track, library};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{BufWriter, Error, ErrorKind, Result, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::Instant;

mod carry;
mod lists;
mod m3u;
pub(crate) mod look;
#[cfg(target_os = "linux")]
mod portable;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Source {
    Library,
    List(usize), // Ноль — избранное, далее плейлисты в порядке lists.json.
    Manual,
}

pub struct Playlist {
    pub name: String,
    // В исходном файле остаются места треков, которых сейчас нет на диске.
    slots: Vec<usize>,
    tracks: Vec<usize>,
    sorted: Option<Vec<usize>>,
}

impl Playlist {
    pub fn tracks(&self) -> &[usize] {
        self.sorted.as_deref().unwrap_or(&self.tracks)
    }

    fn source(&self, index: usize) -> String {
        if index == 0 { self.name.clone() } else { format!("Плейлист «{}»", self.name) }
    }
}

pub(super) struct Profile {
    pub dir: PathBuf,
    _lock: File,
    lists: Value,
    restore_copy: Option<Value>,
    pub playlists: Vec<Playlist>,
    pub state: Value,
    #[cfg(target_os = "linux")]
    pub resume: bool,
    pub saved: Instant,
    saved_order: Option<(Source, u64)>,
    pub listening: super::listening::Listening,
}

pub(super) fn read(dir: &Path, name: &str, default: Value) -> Result<Value> {
    read_checked(dir, name, default, |data| {
        if !data.is_object() { return false; }
        if ORDERS.contains(&name) {
            return data["manual"].is_array() && data["shuffled"].is_array();
        }
        name != "lists.json" || data["favorites"].is_array()
            && (data["tags"].is_null() || data["tags"].is_object())
            && (data["playlists"].is_null() || data["playlists"].as_array().is_some_and(|lists|
                lists.iter().all(|list| list["name"].is_string() && list["paths"].is_array())))
    })
}

pub(super) fn read_checked<T: serde::de::DeserializeOwned>(
    dir: &Path, name: &str, default: T, valid: impl Fn(&T) -> bool,
) -> Result<T> {
    let path = dir.join(name);
    let good = format!("{name}.good");
    let parse = |bytes: &[u8]| -> Result<T> {
        let data = serde_json::from_slice(bytes)?;
        if !valid(&data) {
            return Err(Error::other(crate::i18n::tr("неверный формат")));
        }
        Ok(data)
    };
    let bytes = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == ErrorKind::NotFound => {
            if ORDERS.contains(&name) || matches!(name, "state.json" | "lists.json") && dir.join(&good).try_exists()? {
                return fs::read(dir.join(&good)).and_then(|b| parse(&b))
                    .map_err(|e| Error::other(crate::i18n::missing_backup(name, &e)));
            }
            return Ok(default);
        }
        Err(e) => return Err(e),
    };
    match parse(&bytes) {
        Ok(data) => {
            // Снимок на открытии, без дополнительной записи при каждом изменении позиции.
            if name == "state.json" || ORDERS.contains(&name) {
                backup(dir, &good, &bytes);
            }
            Ok(data)
        }
        Err(error) => {
            let backup = fs::read(dir.join(&good))
                .and_then(|copy| parse(&copy))
                .map_err(|_| Error::other(crate::i18n::corrupt(name, &error)))?;
            keep_broken(dir, name, &bytes)?;
            eprintln!("{}", crate::i18n::restored(name));
            Ok(backup)
        }
    }
}

pub(super) fn keep_broken(dir: &Path, name: &str, bytes: &[u8]) -> Result<()> {
    let mut path = dir.join(format!("{name}.broken"));
    for i in 2.. {
        if !path.try_exists()? && !path.is_symlink() { break; }
        if fs::read(&path).ok().as_deref() == Some(bytes) { return Ok(()); }
        path = dir.join(format!("{name}.broken.{i}"));
    }
    let mut broken = OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)?;
    broken.write_all(bytes)?;
    broken.sync_all()
}

fn backup(dir: &Path, name: &str, bytes: &[u8]) {
    if fs::read(dir.join(name)).ok().as_deref() != Some(bytes)
        && let Err(e) = atomic(dir, name, |out| out.write_all(bytes)) {
        eprintln!("{}", crate::i18n::backup_write(&e));
    }
}

pub(super) fn save(dir: &Path, name: &str, data: &impl serde::Serialize) -> Result<()> {
    atomic(dir, name, |writer| Ok(serde_json::to_writer(writer, data)?))?;
    if ORDERS.contains(&name) || name == "state.json" && !dir.join(format!("{name}.good")).exists() {
        if let Ok(bytes) = fs::read(dir.join(name)) { backup(dir, &format!("{name}.good"), &bytes); }
    }
    Ok(())
}

fn atomic(dir: &Path, name: &str, encode: impl FnOnce(&mut BufWriter<File>) -> Result<()>) -> Result<()> {
    let tmp = dir.join(format!(".{name}.{:x}", fastrand::u64(..)));
    let file = OpenOptions::new().create_new(true).write(true).mode(0o600).open(&tmp)?;
    let write = || -> Result<()> {
        let mut writer = BufWriter::new(file);
        encode(&mut writer)?;
        writer.flush()?;
        writer.get_ref().sync_all()?;
        fs::rename(&tmp, dir.join(name))
    };
    if let Err(error) = write() {
        let _ = fs::remove_file(tmp);
        return Err(Error::other(crate::i18n::save_failed(name, &error)));
    }
    Ok(())
}

// Сначала пишется свободная копия, затем state.json начинает ссылаться на неё.
// Пауза, перемотка и обычная смена трека не записывают тысячи путей повторно.
const ORDERS: [&str; 2] = ["queue-0.json", "queue-1.json"];

#[derive(serde::Serialize)]
struct SavedOrder<'a> {
    manual: Vec<&'a Path>,
    shuffled: Vec<&'a Path>,
}

pub(super) struct Index<'a> {
    tracks: &'a [Track],
    paths: HashMap<&'a Path, usize>,
    tags: HashMap<&'a str, Option<usize>>,
}

impl<'a> Index<'a> {
    pub fn new(tracks: &'a [Track], library_len: usize) -> Self {
        let mut paths = HashMap::with_capacity(tracks.len());
        let mut tags = HashMap::new();
        for (i, track) in tracks.iter().enumerate() {
            paths.insert(track.path.as_path(), i);
            if i < library_len && let Some(key) = track.tags() {
                tags.entry(key).and_modify(|id| *id = None).or_insert(Some(i));
            }
        }
        Self { tracks, paths, tags }
    }

    pub fn remap(&self, old: &[Track], moved: &HashMap<PathBuf, PathBuf>, folder: &Path) -> Vec<Option<usize>> {
        let mut ids: Vec<_> = old.iter().map(|t| {
            let path = moved.get(&t.path).unwrap_or(&t.path);
            self.paths.get(path.as_path()).copied()
        }).collect();
        if ids.iter().any(Option::is_none) {
            let mut used = vec![false; self.paths.len()];
            for &id in ids.iter().flatten() {
                used[id] = true;
            }
            let mut candidates = HashMap::new();
            for (i, track) in old.iter().enumerate() {
                if ids[i].is_none() && track.path.starts_with(folder) && let Some(key) = track.tags()
                    && let Some(&Some(id)) = self.tags.get(key) && !used[id] {
                    candidates.entry(id).and_modify(|slot| *slot = None).or_insert(Some(i));
                }
            }
            for (id, slot) in candidates {
                if let Some(i) = slot {
                    ids[i] = Some(id);
                }
            }
        }
        ids
    }

    // Сначала сохранённые места, остальные остаются в порядке библиотеки.
    fn own_order(&self, own: &[Value], moved: &HashMap<PathBuf, PathBuf>, available: usize, rest: impl Iterator<Item=usize>) -> Vec<usize> {
        let mut seen = vec![false; available];
        let mut order = Vec::with_capacity(seen.len());
        for item in own {
            let dest = item["path"].as_str().and_then(|path| moved.get(Path::new(path)))
                .and_then(|path| self.paths.get(path.as_path())).copied();
            if let Some(id) = dest.or_else(|| self.find(&item["path"], &item["tags"]))
                && id < available && !std::mem::replace(&mut seen[id], true) {
                order.push(id);
            }
        }
        order.extend(rest.filter(|&id| !seen[id]));
        order
    }

    fn find(&self, path: &Value, tags: &Value) -> Option<usize> {
        self.paths.get(Path::new(path.as_str()?)).copied()
            .or_else(|| self.tags.get(tags.as_str()?).copied().flatten())
    }

    fn resolve(&self, paths: &Value, tags: &Value) -> (Vec<usize>, Vec<usize>) {
        let mut seen = HashSet::new();
        paths.as_array().into_iter().flatten().enumerate().filter_map(|(slot, path)| {
            let key = path.as_str()?;
            let id = self.find(path, &tags[key])?;
            seen.insert(id).then_some((slot, id))
        }).unzip()
    }
}

// Перестановка по циклам без второго массива Track.
fn reorder(tracks: &mut [Track], order: &[usize]) {
    let mut visited = vec![false; order.len()];
    for start in 0..order.len() {
        let mut i = start;
        while !visited[i] {
            visited[i] = true;
            let next = order[i];
            if next != start { tracks.swap(i, next); }
            i = next;
        }
    }
}

fn rename_path(value: &mut Value, moved: &HashMap<PathBuf, PathBuf>) {
    if !moved.is_empty() && let Some(path) = value.as_str().and_then(|p| moved.get(Path::new(p))) {
        *value = json!(path);
    }
}

const CLOCKS: [&str; 3] = ["left", "passed", "both"];

#[repr(C)]
#[derive(Debug, PartialEq)]
pub(crate) struct Layout {
    pub row: i32,
    pub columns: i32,
    pub clock: i32,
    pub width: i32,
    pub listening: bool,
}

#[test]
fn reset_settings_preserves_backup_choices() -> Result<()> {
    let dir = std::env::temp_dir().join(format!("backup-flags-{}", fastrand::u64(..)));
    let mut profile = Profile::open(&dir)?;
    for flags in 0..=3 {
        profile.backups(flags)?;
        profile.reset_settings()?;
        assert_eq!(profile.backups(-1)?, flags);
    }
    drop(profile);
    fs::remove_dir_all(dir)
}

#[test]
fn layout_round_trip_keeps_queue_and_avoids_idle_writes() -> Result<()> {
    use std::os::unix::fs::MetadataExt;
    let dir = std::env::temp_dir().join(format!("layout-{}", std::process::id()));
    let mut profile = Profile::open(&dir)?;
    assert_eq!(profile.layout(), Layout { row: 56, columns: 0, clock: 0, width: 380, listening: false });
    profile.state = json!({"rowHeight": 36.0, "columns": 15, "clock": "unknown", "view": "listening",
        "listWidth": 431.5, "queueSlot": 1, "other": 12});
    assert_eq!(profile.layout(), Layout { row: 36, columns: 8, clock: 0, width: 432, listening: true });
    for (key, n) in [("rowHeight",60), ("columns",2), ("clock",2), ("view",0), ("listWidth",260)] {
        profile.set_layout(key, n)?;
    }
    let inode = || fs::metadata(dir.join("state.json")).unwrap().ino();
    let before = inode();
    profile.set_layout("view", 0)?;
    for (key, n) in [("columns",1), ("clock",3), ("view",-1), ("queueSlot",0), ("rowHeight",61)] {
        assert!(profile.set_layout(key, n).is_err());
    }
    assert_eq!(before, inode());
    drop(profile);
    let profile = Profile::open(&dir)?;
    assert_eq!(profile.layout(), Layout { row: 60, columns: 2, clock: 2, width: 260, listening: false });
    assert!(profile.state["clock"] == "both" && profile.state["view"] == "grid");
    assert!(profile.state["queueSlot"] == 1 && profile.state["other"] == 12);
    fs::remove_dir_all(dir)
}

impl Profile {
    pub fn layout(&self) -> Layout {
        let number = |key: &str, fallback| self.state[key].as_f64().unwrap_or(fallback);
        let columns = number("columns", 0.) as i32;
        Layout {
            row: number("rowHeight", 56.).round().clamp(36., 60.) as i32,
            columns: if columns == 0 { 0 } else { columns.clamp(2, 8) },
            clock: CLOCKS.iter().position(|&s| self.state["clock"] == s).unwrap_or(0) as i32,
            width: number("listWidth", 380.).round().clamp(260., 720.) as i32,
            listening: self.state["view"] == "listening",
        }
    }

    pub fn set_layout(&mut self, key: &str, n: i32) -> Result<()> {
        let old = self.layout();
        let (before, value) = match (key, n) {
            ("rowHeight", 36..=60) => (old.row, json!(n)),
            ("columns", 0 | 2..=8) => (old.columns, json!(n)),
            ("clock", 0..=2) => (old.clock, json!(CLOCKS[n as usize])),
            ("listWidth", 260..=720) => (old.width, json!(n)),
            ("view", 0 | 1) => (old.listening as i32, json!(if n == 1 { "listening" } else { "grid" })),
            _ => return Err(Error::other(crate::i18n::tr("Неверная настройка отображения"))),
        };
        if before == n { return Ok(()); }
        self.preferences([(key, value)])
    }

    pub fn note(&self, event: &str, detail: bool, private: Option<&str>) {
        if detail && self.state["journalFull"] != true { return; }
        let write = || -> Result<()> {
            let folder = self.dir.join("journal");
            fs::create_dir_all(&folder)?;
            if folder.is_symlink() { return Err(Error::other(crate::i18n::tr("Папка журнала заменена ссылкой"))); }
            let path = folder.join("journal.txt");
            let mut file = OpenOptions::new().append(true).create(true).mode(0o600)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(&path)?;
            let info = file.metadata()?;
            if !info.is_file() { return Err(Error::other(crate::i18n::tr("Журнал недоступен"))); }
            let now = time::OffsetDateTime::now_utc();
            let mut line = format!("{} {:02}:{:02}:{:02}.{:09} UTC {event}", now.date(),
                now.hour(), now.minute(), now.second(), now.nanosecond());
            if self.state["journalNames"] == true && let Some(name) = private {
                line.push(' ');
                line.extend(name.chars().filter(|c| !c.is_control()).take(2048));
            }
            line.push('\n');
            const MIB: u64 = 1024 * 1024;
            if info.len() + line.len() as u64 > 2 * MIB {
                use std::io::{Read, Seek, SeekFrom};
                let mut input = File::open(path)?;
                input.seek(SeekFrom::Start(info.len().saturating_sub(MIB)))?;
                let mut tail = Vec::new();
                input.take(MIB).read_to_end(&mut tail)?;
                return atomic(&folder, "journal.txt", |writer| {
                    if let Some(i) = tail.iter().position(|&b| b == b'\n') { writer.write_all(&tail[i+1..])?; }
                    writer.write_all(line.as_bytes())
                });
            }
            file.write_all(line.as_bytes())
        };
        if let Err(e) = write() { eprintln!("{}", crate::i18n::log_failed(&e)); }
    }

    pub fn reset_settings(&mut self) -> Result<()> {
        let mut look = read(&self.dir, "look.json", json!({}))?;
        let mut updates = read(&self.dir, "update.json", json!({}))?;
        let fields = look.as_object_mut().unwrap();
        for key in ["palette","shade","tint","runs","slope","veil","blur","opening","renderer","motion",
                    "tips","wheel","closeToTray","beforeSeason","remindSeasons"] {
            fields.remove(key);
        }
        // Не клонируем очередь, плейлисты и библиотеку при сбросе.
        let mut old = Vec::new();
        for key in ["rowHeight","columns","leveling","blend","direct","moveDropped","writeGain","backAfter","seekStep",
                    "showFolder","eraseNow","journalFull","journalNames","clock","netOn","proxy","askApple","showShops"] {
            if let Some(v) = self.state.as_object_mut().unwrap().remove(key) { old.push((key, v)); }
        }
        let mut write = || -> Result<()> {
            if updates["auto"] == false {
                updates["auto"] = true.into();
                save(&self.dir, "update.json", &updates)?;
            }
            #[cfg(target_os = "linux")]
            if self.dir.join("discord.json").try_exists()? { save(&self.dir, "discord.json", &json!({}))?; }
            save(&self.dir, "look.json", &look)?;
            if !old.is_empty() { save(&self.dir, "state.json", &self.state)?; }
            Ok(())
        };
        if let Err(e) = write() {
            for (key, value) in old { self.state[key] = value; }
            return Err(e);
        }
        Ok(())
    }

    pub fn journal(&mut self, flags: i32) -> Result<String> {
        let old = i32::from(self.state["journalFull"] == true) + 2 * i32::from(self.state["journalNames"] == true);
        let path = self.dir.join("journal/journal.txt");
        let size = if path.is_symlink() || path.parent().unwrap().is_symlink() {
            Err(Error::other(crate::i18n::tr("Журнал недоступен")))
        } else {
            path.metadata().and_then(|s| if s.is_file() { Ok(s.len()) } else { Err(Error::other(crate::i18n::tr("Журнал недоступен"))) })
        };
        if flags >= 0 && flags != old && (size.is_ok() || flags & !old == 0) {
            self.preferences([("journalFull", (flags & 1 != 0).into()), ("journalNames", (flags & 2 != 0).into())])?;
        }
        Ok(json!({"flags":if flags < 0 { old } else { flags }, "path":path, "size":size?}).to_string())
    }

    // Настройки не меняют очередь. При ошибке вернуть и отсутствовавшие поля.
    pub fn preferences<const N: usize>(&mut self, values: [(&str, Value); N]) -> Result<()> {
        let fields = self.state.as_object_mut().unwrap();
        let previous = values.map(|(key, value)| (key, fields.insert(key.into(), value)));
        save(&self.dir, "state.json", &self.state).inspect_err(|_| {
            let fields = self.state.as_object_mut().unwrap();
            for (key, old) in previous {
                if let Some(value) = old { fields.insert(key.into(), value); }
                else { fields.remove(key); }
            }
        })
    }

    fn lock(dir: &Path) -> Result<File> {
        fs::create_dir_all(dir)?;
        let lock = OpenOptions::new().create(true).truncate(false).write(true).mode(0o600)
            .custom_flags(libc::O_NOFOLLOW).open(dir.join(".pereliv.lock"))?;
        lock.try_lock().map_err(|e| Error::other(crate::i18n::lock_failed(&e)))?;
        #[cfg(target_os = "linux")]
        {
            // 0.1.1 пользуется fcntl. OFD-замок держится до закрытия именно этого дескриптора.
            use std::os::fd::AsRawFd;
            let mut range: libc::flock = unsafe { std::mem::zeroed() };
            range.l_type = libc::F_WRLCK as _;
            range.l_whence = libc::SEEK_SET as _;
            if unsafe { libc::fcntl(lock.as_raw_fd(), libc::F_OFD_SETLK, &range) } < 0 {
                return Err(Error::other(crate::i18n::locked(Error::last_os_error())));
            }
        }
        Ok(lock)
    }

    pub fn open(dir: &Path) -> Result<Self> {
        Self::locked(dir, Self::lock(dir)?)
    }

    fn locked(dir: &Path, lock: File) -> Result<Self> {
        let lists = Self::read_lists(dir)?;
        // На телефоне приоритет копий задаёт mobile() и файл переноса коллекции.
        if dir.join("lists.json").is_file() {
            backup(dir, "lists.json.good", &serde_json::to_vec(&lists)?);
        }
        Self::from_lists(dir, lock, lists)
    }

    fn read_lists(dir: &Path) -> Result<Value> {
        read(dir, "lists.json", json!({"favorites": [], "playlists": []}))
    }

    fn from_lists(dir: &Path, lock: File, lists: Value) -> Result<Self> {
        let state = read(dir, "state.json", json!({}))?;
        Ok(Self {
            restore_copy: None, listening: Default::default(),
            #[cfg(target_os = "linux")]
            resume: false,
            dir: dir.to_owned(), _lock: lock, state, lists, playlists: Vec::new(), saved: Instant::now(), saved_order: None,
        })
    }

    pub fn load_tracks(&mut self, scan: &mut library::Scan) -> Result<Vec<Track>> {
        let order = self.state["order"].as_str().unwrap_or("artist");
        let mut tracks = library::load(scan, Some(&self.dir), order, self.state["down"] == true)?;
        let own_order = order == "own";
        if let Some(copy) = self.restore_copy.take() {
            self.restore_collection(copy, &tracks)?;
        }
        if own_order && let Some(own) = self.lists["own"].as_array().filter(|v| !v.is_empty()) {
            let index = Index::new(&tracks, tracks.len());
            let order = index.own_order(own, &scan.moved, tracks.len(), 0..tracks.len());
            reorder(&mut tracks, &order);
        }
        if own_order && self.state["down"] == true { tracks.reverse(); }
        Ok(tracks)
    }

    pub fn relink(&mut self, moved: &HashMap<PathBuf, PathBuf>, edited: Option<&Track>, removed: Option<&Path>) -> Result<()> {
        if moved.is_empty() && edited.is_none() && removed.is_none() {
            return Ok(());
        }
        let mut lists = self.lists.clone();
        let edited_path = edited.and_then(|track| track.path.to_str());
        let mut listed = false;
        let removed = removed.and_then(Path::to_str);
        let keep = |value: &Value| removed.is_none() || value.as_str() != removed;
        let mut update = |paths: &mut Value| {
            if let Some(paths) = paths.as_array_mut() {
                paths.retain_mut(|path| {
                    if !keep(path) { return false; }
                    rename_path(path, moved);
                    listed |= edited_path.is_some_and(|p| path == p);
                    true
                });
            }
        };
        update(&mut lists["favorites"]);
        for list in lists["playlists"].as_array_mut().into_iter().flatten() {
            update(&mut list["paths"]);
        }
        if let Some(own) = lists.get_mut("own").and_then(Value::as_array_mut) {
            own.retain_mut(|item| {
                if let Some(path) = item.get_mut("path") {
                    if !keep(path) { return false; }
                    rename_path(path, moved);
                    if edited_path.is_some_and(|p| path == p) {
                        item["tags"] = json!(edited.and_then(Track::tags));
                    }
                }
                true
            });
        }
        for field in ["tags", "origins"] {
            if let Some(data) = lists.get_mut(field).and_then(Value::as_object_mut) {
                if let Some(path) = removed { data.remove(path); }
                for (old, new) in moved {
                    if let Some(value) = data.remove(old.to_str().unwrap()) {
                        data.insert(new.to_str().unwrap().into(), value);
                    }
                }
            }
        }
        if let Some(path) = edited_path && (listed || lists["tags"].get(path).is_some()) {
            if let Some(key) = edited.and_then(Track::tags) {
                lists["tags"][path] = json!(key);
            } else if let Some(tags) = lists["tags"].as_object_mut() {
                tags.remove(path);
            }
        }
        if lists != self.lists {
            save(&self.dir, "lists.json", &lists)?;
            self.lists = lists;
        }
        Ok(())
    }

    // Процесс остановили после смены имени, до сохранения позиции и ручной очереди.
    pub fn recover_paths(&mut self, moved: &HashMap<PathBuf, PathBuf>) -> Result<()> {
        if moved.is_empty() { return Ok(()); }
        if let Some(path) = self.state.get_mut("path") { rename_path(path, moved); }
        for path in self.state["heard"].as_array_mut().into_iter().flatten() { rename_path(path, moved); }
        if let Some(name) = self.state["queueSlot"].as_u64().and_then(|i| ORDERS.get(i as usize)) {
            let mut snapshot = read(&self.dir, name, Value::Null)?;
            for field in ["manual", "shuffled"] {
                for path in snapshot[field].as_array_mut().into_iter().flatten() { rename_path(path, moved); }
            }
            save(&self.dir, name, &snapshot)?;
        }
        save(&self.dir, "state.json", &self.state)
    }

    pub fn resolve_lists(&mut self, index: &Index<'_>) -> Result<()> {
        let lists = &self.lists;
        let mut playlists = Vec::new();
        let mut add = |name: &str, paths: &Value| {
            let (slots, tracks) = index.resolve(paths, &lists["tags"]);
            let mut list = Playlist { name: name.to_owned(), slots, tracks, sorted: None };
            list.sort(index.tracks, &self.state);
            playlists.push(list);
        };
        add("Избранное", &lists["favorites"]);
        for list in lists["playlists"].as_array().into_iter().flatten() {
            let name = list["name"].as_str().ok_or_else(|| Error::other(crate::i18n::tr("Нет имени плейлиста")))?;
            if !list["paths"].is_array() {
                return Err(Error::other(crate::i18n::invalid_list(name)));
            }
            add(name, &list["paths"]);
        }
        self.playlists = playlists;
        Ok(())
    }

    pub fn restore(&mut self, folder: &Path, tracks: &mut Vec<Track>, queue: &mut Queue) -> Result<(Source, i64)> {
        let snapshot = match self.state["queueSlot"].as_u64().and_then(|i| ORDERS.get(i as usize)) {
            Some(name) => read(&self.dir, name, Value::Null)?,
            None => Value::Null,
        };
        // Внешний файл остаётся в очереди. В библиотеку и фоновую запись тегов он не входит.
        let available = tracks.len();
        let mut seen = HashSet::new();
        let manual = snapshot["manual"].as_array().filter(|_| self.state["source"] == "Очередь");
        for value in std::iter::once(&self.state["path"]).chain(manual.into_iter().flatten()) {
            let Some(path) = value.as_str().map(Path::new) else { continue };
            if path.is_absolute() && !path.starts_with(folder) && seen.insert(path)
                && let Ok(track) = library::restore_outside(path, manual.is_some()) {
                tracks.push(track);
            }
        }
        let index = Index::new(tracks, available);
        self.resolve_lists(&index)?;
        if tracks.is_empty() { return Ok((Source::Library, 0)); }
        let state = &self.state;
        let saved = index.find(&state["path"], &state["tags"]);
        #[cfg(target_os = "linux")]
        { self.resume = saved.is_some_and(|id| tracks[id].stamp != library::Stamp::MISSING) && state["playing"] == true; }
        let list = self.playlists.iter().enumerate()
            .find(|(i, list)| state["source"] == list.source(*i));
        let mut source = Source::Library;
        let resolve = |paths: &Value| index.resolve(paths, &self.lists["tags"]).1;
        let mut order = Vec::new();
        if let Some((id, list)) = list {
            source = Source::List(id);
            order = list.tracks().to_vec();
        } else if state["source"] == "Очередь" {
            order = resolve(&snapshot["manual"]);
            if !order.is_empty() {
                source = Source::Manual;
            }
        }
        let current = saved.or_else(|| order.first().copied()).unwrap_or(0);
        if source == Source::Library && current >= available {
            // У 0.1.1 нет отдельного снимка ручной очереди.
            order.extend(0..available);
            order.push(current);
            source = Source::Manual;
        }
        if source == Source::Library {
            queue.select_in_source(current);
        } else {
            queue.start_list(order, current);
        }
        for path in state["heard"].as_array().into_iter().flatten() {
            if let Some(id) = index.find(path, &Value::Null) {
                queue.remember(id);
            }
        }
        if state["shuffle"] == true {
            queue.restore_shuffle(resolve(&snapshot["shuffled"]));
        }
        queue.repeat = match state["repeat"].as_str() {
            Some("one") => Repeat::One,
            Some("all") => Repeat::All,
            _ => Repeat::Off,
        };
        let seconds = state["seconds"].as_f64().filter(|_| saved.is_some()).unwrap_or_default();
        let position = (seconds * 1000.).round() as i64;
        Ok((source, tracks[current].clamp(position)))
    }

    pub fn create(&mut self, name: &str, tracks: &[Track], order: &[usize]) -> Result<()> {
        if name.is_empty() || self.playlists.iter().any(|list| list.name == name) {
            return Err(Error::other(crate::i18n::tr("Введи новое название плейлиста")));
        }
        let lists = &mut self.lists;
        if lists["playlists"].is_null() { lists["playlists"] = json!([]); }
        let paths = order.iter().map(|&id| serde_json::to_value(&tracks[id].path)).collect::<serde_json::Result<Vec<_>>>()?;
        let mut item = json!({"name": name});
        item["paths"] = Value::Array(paths);
        lists["playlists"].as_array_mut().ok_or_else(|| Error::other(crate::i18n::tr("Повреждены плейлисты")))?.push(item);
        let mut changed = Vec::new();
        for &id in order {
            let track = &tracks[id];
            if let Some(tags) = track.tags() && let Some(path) = track.path.to_str()
                && lists["tags"][path] != tags {
                changed.push((path, std::mem::replace(&mut lists["tags"][path], json!(tags))));
            }
        }
        if let Err(e) = save(&self.dir, "lists.json", lists) {
            lists["playlists"].as_array_mut().unwrap().pop();
            for (path, old) in changed {
                if old.is_null() { lists["tags"].as_object_mut().unwrap().remove(path); }
                else { lists["tags"][path] = old; }
            }
            return Err(e);
        }
        let mut list = Playlist {
            name: name.into(), slots: (0..order.len()).collect(), tracks: order.to_vec(), sorted: None,
        };
        list.sort(tracks, &self.state);
        self.playlists.push(list);
        Ok(())
    }

    pub fn move_track(&mut self, list: usize, from: usize, to: usize, tracks: &[Track]) -> Result<bool> {
        let item = self.playlists.get_mut(list).ok_or_else(|| Error::other(crate::i18n::tr("Нет такого списка")))?;
        if from >= item.tracks.len() || to >= item.tracks.len() {
            return Err(Error::other(crate::i18n::tr("Нет такой позиции в списке")));
        }
        if from == to { return Ok(false); }
        if item.sorted.is_some() {
            return self.move_sorted(list, from, to, tracks).map(|_| true);
        }
        // Двигаем только видимые строки. Недоступные записи остаются в своих ячейках.
        let shift = |lists: &mut Value, start: usize, end: usize| {
            let paths = if list == 0 { &mut lists["favorites"] }
                else { &mut lists["playlists"][list - 1]["paths"] };
            let paths = paths.as_array_mut().expect("список проверен при открытии");
            let mut pos = start;
            while pos != end {
                let next = if pos < end { pos + 1 } else { pos - 1 };
                paths.swap(item.slots[pos], item.slots[next]);
                pos = next;
            }
        };
        shift(&mut self.lists, from, to);
        if let Err(error) = save(&self.dir, "lists.json", &self.lists) {
            shift(&mut self.lists, to, from);
            return Err(error);
        }
        super::queue::move_item(&mut item.tracks, from, to);
        Ok(false)
    }

    pub fn save_listening(&mut self) -> Result<()> {
        self.listening.save(&self.dir)
    }

    pub fn save_state(&mut self, tracks: &[Track], queue: &Queue, source: Source, ms: i64, playing: bool) -> Result<()> {
        let state = &mut self.state;
        if tracks.is_empty() {
            for field in ["path", "tags", "seconds", "playing", "source", "queueSlot", "heard"] {
                state.as_object_mut().unwrap().remove(field);
            }
            self.saved_order = None;
            return save(&self.dir, "state.json", state);
        }
        let track = &tracks[queue.current()];
        if state["format"].is_null() { state["format"] = json!(1); }
        state["path"] = json!(track.path);
        state["tags"] = json!(track.tags());
        state["seconds"] = json!(ms as f64 / 1000.);
        state["playing"] = json!(playing);
        state["source"] = match source {
            Source::Library => Value::Null,
            Source::List(i) => json!(self.playlists[i].source(i)),
            Source::Manual => json!("Очередь"),
        };
        state["repeat"] = json!(match queue.repeat {
            Repeat::All => "all", Repeat::One => "one", Repeat::Off => "off",
        });
        state["shuffle"] = json!(queue.shuffled());
        state["heard"] = queue.heard().map(|id| json!(tracks[id].path)).collect();
        let old_slot = state["queueSlot"].as_u64().filter(|&n| n <= 1);
        let mut slot = old_slot;
        if source != Source::Manual && !queue.shuffled() {
            slot = None;
        } else if self.saved_order != Some((source, queue.revision)) {
            let paths = |order: &[usize]| -> Vec<&Path> {
                order.iter().map(|&id| tracks[id].path.as_path()).collect()
            };
            let snapshot = SavedOrder {
                manual: if source == Source::Manual { paths(queue.plain()) } else { Vec::new() },
                shuffled: if queue.shuffled() { paths(queue.tracks()) } else { Vec::new() },
            };
            let next = 1 - old_slot.unwrap_or(1);
            save(&self.dir, ORDERS[next as usize], &snapshot)?;
            slot = Some(next);
        }
        state["queueSlot"] = json!(slot);
        if let Err(error) = save(&self.dir, "state.json", state) {
            state["queueSlot"] = json!(old_slot);
            return Err(error);
        }
        self.saved_order = Some((source, queue.revision));
        self.saved = Instant::now();
        Ok(())
    }
}
