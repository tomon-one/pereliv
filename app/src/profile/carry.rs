// Формат 0.1.1. Ключ общий для всех установок. Подпись выявляет порчу,
// но не делает содержимое доверенным. Пути из переноса не открываем.
use super::{Index, Profile, Source, atomic, read, reorder, save};
use crate::{Session, Track};
use crate::seasons::NAMES as SEASONS;
use base64::{Engine, prelude::BASE64_URL_SAFE, write::EncoderWriter};
use hmac::{Hmac, KeyInit, Mac};
use serde::Serialize;
use serde_json::{Value, json};
use sha2::Sha256;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{Error, ErrorKind, Result, Write};
use std::path::Path;

const CARRY: &[u8] = b"pereliv-carry-1";
const VAULT: &[u8] = b"pereliv-collection-1:";
pub(super) const BUILTIN: &[&str] = &["Перелив", "янтарный", "бирюзовый", "лавандовый", "малиновый",
    "графит", "монохром", "северное", "Vice", "Cloudless"];

fn mark(body: &[u8], key: &[u8]) -> String {
    use std::fmt::Write;
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("HMAC принимает ключ любой длины");
    mac.update(body);
    let mut hex = String::with_capacity(64);
    for byte in mac.finalize().into_bytes() { write!(hex, "{byte:02x}").unwrap(); }
    hex
}

fn pack(data: &impl Serialize, key: &[u8]) -> Result<Vec<u8>> {
    let mut writer = EncoderWriter::new(Vec::new(), &BASE64_URL_SAFE);
    serde_json::to_writer(&mut writer, data)?;
    let mut body = writer.finish()?;
    let signature = mark(&body, key);
    body.push(b'.');
    body.extend(signature.as_bytes());
    Ok(body)
}

fn unpack(bytes: &[u8], key: &[u8]) -> Result<Value> {
    let bad = || Error::other(crate::i18n::tr("Файл коллекции повреждён или имеет другой формат"));
    let (body, signature) = std::str::from_utf8(bytes).map_err(|_| bad())?.trim().split_once('.').ok_or_else(bad)?;
    if signature.len() != 64 || mark(body.as_bytes(), key) != signature { return Err(bad()); }
    let decoded = BASE64_URL_SAFE.decode(body).map_err(|_| bad())?;
    serde_json::from_slice(&decoded).map_err(|_| bad())
}

pub(super) fn save_collection(dir: &Path, seasons: &[String]) -> Result<()> {
    let bytes = pack(&seasons, VAULT)?;
    atomic(dir, "collection.dat", |out| out.write_all(&bytes))
}

pub(super) fn collected(dir: &Path) -> Result<Vec<String>> {
    let bytes = match fs::read(dir.join("collection.dat")) {
        Ok(b) => b,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e),
    };
    let value = unpack(&bytes, VAULT);
    #[cfg(target_os = "linux")]
    let value = value.or_else(|error| {
        let id = fs::read_to_string("/etc/machine-id").map_err(|_| error)?;
        unpack(&bytes, &[VAULT, id.trim().as_bytes()].concat())
    });
    let names = value.map_err(|_| Error::other(crate::i18n::tr("Повреждён collection.dat")))?;
    Ok(serde_json::from_value(names)?)
}

pub(super) fn theme(item: &Value) -> Option<Value> {
    let name = item["name"].as_str()?.trim();
    if name.is_empty() { return None; }
    let colors: Vec<_> = item["colors"].as_array()?.iter().take(5)
        .filter_map(Value::as_i64).map(|c| c as u32 | 0xff000000).collect();
    if colors.is_empty() { return None; }
    if name == "закат" {
        return Some(json!({"name":"Cloudless", "colors":[0xfff58031u32,0xffcb5985u32,0xffa132d9u32], "seedAt":2}));
    }
    let name = if BUILTIN.contains(&name) || SEASONS.contains(&name) { format!("{name} (своя)") } else { name.into() };
    Some(json!({"name":name, "colors":colors, "seedAt":item["seedAt"].as_i64().unwrap_or(0)}))
}

#[derive(Serialize)]
struct Entry<'a> {
    path: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    tags: Option<&'a str>,
}

#[derive(Serialize)]
struct List<'a> {
    name: &'a str,
    tracks: Vec<Entry<'a>>,
}

#[derive(Serialize)]
struct Lists<'a> {
    favorites: Vec<Entry<'a>>,
    playlists: Vec<List<'a>>,
    own: Vec<Entry<'a>>,
}

#[derive(Serialize)]
struct Carry<'a> {
    v: u8,
    collected: Vec<String>,
    themes: Vec<Value>,
    lists: Lists<'a>,
}

fn rows(value: &Value) -> &[Value] {
    value.as_array().map_or(&[], Vec::as_slice)
}

impl Session {
    pub fn export_collection<'a>(&'a self) -> Result<Vec<u8>> {
        let data = self.profile.as_ref().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?;
        let lists = &data.lists;
        let look = read(&data.dir, "look.json", json!({}))?;
        let own: Vec<_> = rows(&lists["own"]).iter().filter_map(|row| {
            Some(Entry { path: row["path"].as_str()?, tags: Some(row["tags"].as_str()?) })
        }).collect();
        // Старые списки без tags можно перенести по тегам уже привязанных треков.
        // Слоты видимых строк отсортированы. Второй индекс библиотеки не нужен.
        let fallback = std::cell::OnceCell::new();
        let entries = |i: usize, paths: &'a [Value]| {
            let mut visible = data.playlists.get(i).into_iter()
                .flat_map(|list| list.slots.iter().zip(&list.tracks)).peekable();
            paths.iter().enumerate().filter_map(|(slot, path)| {
                let id = visible.next_if(|(at, _)| **at == slot).map(|(_, id)| *id);
                let path = path.as_str()?;
                let tags = id.and_then(|id| self.tracks[id].tags()).or_else(|| lists["tags"][path].as_str())
                    .or_else(|| fallback.get_or_init(|| own.iter().map(|t| (t.path, t.tags)).collect::<HashMap<_,_>>())
                        .get(path).copied().flatten());
                Some(Entry { path, tags })
            }).collect()
        };
        let playlists = rows(&lists["playlists"]).iter().enumerate().filter_map(|(i, list)| {
            Some(List { name: list["name"].as_str()?, tracks: entries(i + 1, rows(&list["paths"])) })
        }).collect();
        let favorites = entries(0, rows(&lists["favorites"]));
        pack(&Carry {
            v: 1,
            collected: collected(&data.dir)?,
            themes: rows(&look["themes"]).iter().take(13).filter_map(theme).collect(),
            lists: Lists { favorites, playlists, own },
        }, CARRY)
    }
}

#[derive(Default)]
struct Added {
    seasons: usize,
    themes: usize,
    lists: usize,
    tracks: usize,
    own: usize,
    skipped: usize,
}

impl Added {
    fn message(&self) -> String {
        let counts = [(crate::i18n::tr("Сезонных тем"), self.seasons), (crate::i18n::tr("Своих тем"), self.themes),
            (crate::i18n::tr("Плейлистов"), self.lists), (crate::i18n::tr("Треков в списках"), self.tracks),
            (crate::i18n::tr("Мест в своём порядке"), self.own), (crate::i18n::tr("Пропущено записей"), self.skipped)];
        let parts: Vec<_> = counts.into_iter().filter(|(_, n)| *n > 0)
            .map(|(label, n)| format!("{label} — {n}")).collect();
        if parts.is_empty() { crate::i18n::tr("Всё уже есть в коллекции").into() } else { parts.join("\n") }
    }

    fn many<'a>(&mut self, value: &'a Value) -> &'a [Value] {
        if !value.is_null() && !value.is_array() { self.skipped += 1; }
        rows(value)
    }

    fn themes(&mut self, dir: &Path, file: &Value, existing: Option<Vec<String>>) -> Result<()> {
        let repair = existing.is_none();
        let mut seasons = existing.unwrap_or_default();
        let mut look = read(dir, "look.json", json!({}))?;
        if look["themes"].is_null() { look["themes"] = json!([]); }
        let themes = look["themes"].as_array_mut().ok_or_else(|| Error::other(crate::i18n::tr("Повреждены темы в look.json")))?;
        let mut names: HashSet<_> = themes.iter().filter_map(|t| theme(t)?["name"].as_str().map(str::to_lowercase)).collect();
        for row in self.many(&file["themes"]) {
            let Some(item) = theme(row) else { self.skipped += 1; continue };
            if !names.insert(item["name"].as_str().unwrap().to_lowercase()) { continue; }
            if themes.len() >= 13 { self.skipped += 1; continue; }
            themes.push(item);
            self.themes += 1;
        }
        for item in self.many(&file["collected"]) {
            let Some(name) = item.as_str().filter(|n| SEASONS.contains(n)) else { self.skipped += 1; continue };
            if !seasons.iter().any(|s| s == name) {
                seasons.push(name.into());
                self.seasons += 1;
            }
        }
        if self.seasons > 0 || repair {
            save_collection(dir, &seasons)?;
        }
        if self.themes > 0 && let Err(e) = save(dir, "look.json", &look) {
            if self.seasons > 0 { return Err(Error::other(crate::i18n::seasons_saved(&e))); }
            return Err(e);
        }
        Ok(())
    }
}

fn collection(bytes: &[u8]) -> Result<Value> {
    let file = unpack(bytes, CARRY)?;
    match file["v"].as_u64() {
        Some(1) => (),
        Some(2..) => return Err(Error::other(crate::i18n::tr("Коллекция из более новой версии. Обновите «Перелив»"))),
        _ => return Err(Error::other(crate::i18n::tr("Неизвестная версия файла коллекции"))),
    }
    if !file["lists"].is_object() { return Err(Error::other(crate::i18n::tr("Нет списков в файле коллекции"))); }
    Ok(file)
}

fn preserve(dir: &Path, name: &str) -> Result<()> {
    let path = dir.join(name);
    if !path.symlink_metadata()?.is_file() { return Err(Error::other(crate::i18n::invalid_file(name))); }
    super::keep_broken(dir, name, &fs::read(path)?)
}

impl Profile {
    #[cfg(any(target_os = "android", test))]
    pub(crate) fn mobile(dir: &Path, android: &Path, docs: &Path) -> Result<(Self, Option<String>)> {
        let lock = Self::lock(dir)?;
        let lists = Self::read_lists(dir);
        let fresh = !dir.join("lists.json").try_exists()?;
        let mut warning = None;
        let mut copy = None;
        if fresh || lists.is_err() || collected(dir).is_err() {
            for (path, flag) in [(android, "keepAndroid"), (docs, "keepDocs")] {
                let read_copy = || -> Result<Value> {
                    let stat = fs::symlink_metadata(path)?;
                    if !stat.is_file() || stat.len() > 64 * 1024 * 1024 {
                        return Err(Error::other(crate::i18n::tr("Нужен файл коллекции до 64 МиБ")));
                    }
                    collection(&fs::read(path)?)
                };
                match read_copy() {
                    Ok(file) => {
                        let mut look = read(dir, "look.json", json!({}))?;
                        if look[flag] != true {
                            look[flag] = json!(true);
                            save(dir, "look.json", &look)?;
                        }
                        copy = Some(file);
                        break;
                    }
                    Err(e) if e.kind() == ErrorKind::NotFound => (),
                    Err(e) => warning = Some(crate::i18n::backup_failed(&e, path.display())),
                }
            }
        }
        let lists = match lists {
            Err(_) if copy.is_some() => {
                preserve(dir, "lists.json")?;
                json!({"favorites":[], "playlists":[]})
            }
            other => other?,
        };
        let mut profile = Self::from_lists(dir, lock, lists)?;
        profile.restore_copy = copy;
        Ok((profile, warning))
    }

    pub(super) fn restore_collection(&mut self, copy: Value, tracks: &[Track]) -> Result<()> {
        let mut added = Added::default();
        let seasons = match collected(&self.dir) {
            Ok(items) => Some(items),
            Err(_) => {
                preserve(&self.dir, "collection.dat")?;
                None
            }
        };
        added.themes(&self.dir, &copy, seasons)?;
        let index = Index::new(tracks, tracks.len());
        self.merge(&copy["lists"], tracks, &index, &mut added)?;
        // Даже пустая восстановленная коллекция больше не считается новой установкой.
        if added.lists + added.tracks + added.own == 0 {
            save(&self.dir, "lists.json", &self.lists)?;
        }
        Ok(())
    }

    #[cfg(any(target_os = "android", test))]
    pub(crate) fn reminders(&self, setting: i32) -> Result<i32> {
        let mut look = read(&self.dir, "look.json", json!({}))?;
        let previous = look["remindSeasons"] != false;
        let enabled = if setting < 0 { previous } else { setting != 0 };
        let mut missing = -1;
        if enabled {
            missing = 0;
            let names = collected(&self.dir)?;
            for (id, name) in SEASONS.iter().enumerate() {
                if !names.iter().any(|s| s == name) { missing |= 1 << id; }
            }
        }
        if enabled != previous {
            look["remindSeasons"] = json!(enabled);
            save(&self.dir, "look.json", &look)?;
        }
        Ok(missing)
    }

    #[cfg(any(target_os = "android", test))]
    pub(crate) fn backups(&self, flags: i32) -> Result<i32> {
        let mut look = read(&self.dir, "look.json", json!({}))?;
        if flags >= 0 {
            look["keepDocs"] = json!(flags & 1 != 0);
            look["keepAndroid"] = json!(flags & 2 != 0);
            save(&self.dir, "look.json", &look)?;
        }
        Ok(i32::from(look["keepDocs"] != false) | (i32::from(look["keepAndroid"] == true) << 1))
    }

    fn merge<'a>(&mut self, incoming: &'a Value, tracks: &'a [Track], index: &Index<'_>, added: &mut Added) -> Result<()> {
        let local = &self.lists;
        let mut own = Vec::new();
        // По пути или единственному совпадению тегов в библиотеке. Недоступные записи остаются.
        let entry = |item: &'a Value| {
            let path = item["path"].as_str().filter(|s| !s.is_empty() && !s.contains('\0'))?;
            let tags = match &item["tags"] { Value::Null => None, other => Some(other.as_str()?) };
            match index.find(&item["path"], &item["tags"]) {
                Some(id) => Some((tracks[id].path.to_str()?, tracks[id].tags().or(tags))),
                None => Some((path, tags)),
            }
        };
        if !local["own"].is_null() && !local["own"].is_array() {
            return Err(Error::other(crate::i18n::tr("Повреждён свой порядок в lists.json")));
        }
        if rows(&local["own"]).is_empty() {
            let mut seen = HashSet::new();
            for item in added.many(&incoming["own"]) {
                match entry(item) {
                    Some((path, Some(tags))) if seen.insert(path) => own.push(json!({"path":path, "tags":tags})),
                    _ => added.skipped += 1,
                }
            }
            added.own = own.len();
        }

        // Группируем одинаковые имена до обхода. У каждого списка один индекс даже
        // если файл переноса содержит много фрагментов одного плейлиста.
        let mut names = HashMap::new();
        let mut groups = vec![("Избранное", vec![added.many(&incoming["favorites"])])];
        for list in rows(&local["playlists"]) {
            let name = list["name"].as_str().ok_or_else(|| Error::other(crate::i18n::tr("Повреждены плейлисты")))?;
            names.entry(name).or_insert(groups.len());
            groups.push((name, Vec::new()));
        }
        let existing = groups.len();
        for list in added.many(&incoming["playlists"]) {
            let Some(name) = list["name"].as_str().filter(|s| !s.trim().is_empty()) else {
                added.skipped += 1;
                continue;
            };
            let id = *names.entry(name).or_insert_with(|| {
                groups.push((name, Vec::new()));
                added.lists += 1;
                groups.len() - 1
            });
            groups[id].1.push(added.many(&list["tracks"]));
        }

        let own_tags: HashMap<_, _> = rows(&local["own"]).iter().chain(&own).filter_map(|row| {
            Some((row["path"].as_str()?, row["tags"].as_str()?))
        }).collect();
        let mut extra = HashMap::new();
        let mut changes = Vec::new();
        for (i, (name, chunks)) in groups.into_iter().enumerate() {
            if chunks.is_empty() { continue; }
            let mut paths = HashSet::new();
            let mut tags = HashSet::new();
            if i < existing {
                let current = if i == 0 { &local["favorites"] } else { &local["playlists"][i-1]["paths"] };
                for path in rows(current).iter().filter_map(Value::as_str) {
                    paths.insert(path);
                    if let Some(key) = local["tags"][path].as_str().or_else(|| own_tags.get(path).copied())
                        .or_else(|| index.paths.get(Path::new(path)).and_then(|&id| tracks[id].tags())) {
                        tags.insert(key);
                    }
                }
            }
            let mut append = Vec::new();
            for item in chunks.into_iter().flatten() {
                let Some((path, key)) = entry(item) else { added.skipped += 1; continue };
                let key = local["tags"][path].as_str().or_else(|| extra.get(path).copied()).or(key);
                if paths.contains(path) || !index.paths.contains_key(Path::new(path))
                    && key.is_some_and(|k| tags.contains(k)) { continue; }
                paths.insert(path);
                if let Some(key) = key {
                    tags.insert(key);
                    if local["tags"][path].is_null() { extra.insert(path, key); }
                }
                append.push(json!(path));
                added.tracks += 1;
            }
            if !append.is_empty() || i >= existing { changes.push((i, name, append)); }
        }
        if changes.is_empty() && own.is_empty() { return Ok(()); }
        let mut lists = local.clone();
        if lists["playlists"].is_null() { lists["playlists"] = json!([]); }
        for (i, name, append) in changes {
            if i >= existing {
                let mut list = json!({"name":name});
                list["paths"] = Value::Array(append);
                lists["playlists"].as_array_mut().unwrap().push(list);
            } else {
                let dest = if i == 0 { &mut lists["favorites"] } else { &mut lists["playlists"][i-1]["paths"] };
                dest.as_array_mut().ok_or_else(|| Error::other(crate::i18n::tr("Повреждён список")))?.extend(append);
            }
        }
        for (path, key) in extra { lists["tags"][path] = json!(key); }
        if !own.is_empty() { lists["own"] = Value::Array(own); }
        save(&self.dir, "lists.json", &lists)?;
        self.lists = lists;
        self.resolve_lists(index)
    }
}

impl Session {
    /// Второй результат — прежние номера строк, только если изменился порядок библиотеки.
    pub fn import_collection(&mut self, bytes: &[u8]) -> Result<(String, Option<Vec<usize>>)> {
        let file = collection(bytes)?;
        self.poll()?;
        let data = self.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?;
        let mut added = Added::default();
        added.themes(&data.dir, &file, Some(collected(&data.dir)?))?;
        if ["favorites", "playlists", "own"].iter().all(|key| {
            let value = &file["lists"][*key];
            value.is_null() || value.as_array().is_some_and(Vec::is_empty)
        }) { return Ok((added.message(), None)); }
        let index = Index::new(&self.tracks[..self.playable], self.available);
        if let Err(e) = data.merge(&file["lists"], &self.tracks, &index, &mut added) {
            if added.seasons + added.themes > 0 {
                return Err(Error::other(crate::i18n::lists_failed(&e)));
            }
            return Err(e);
        }
        let order = if added.own > 0 && data.state["order"] == "own" {
            let mut order = index.own_order(rows(&data.lists["own"]), &HashMap::new(), self.available, 0..self.available);
            if data.state["down"] == true { order.reverse(); }
            order.extend(self.available..self.playable);
            (!order.iter().copied().eq(0..order.len())).then_some(order)
        } else { None };
        drop(index);
        drop(file);
        let message = added.message();
        if self.tracks.is_empty() { return Ok((message, None)); }
        let updated = added.tracks > 0 && matches!(self.source, Source::List(id) if data.playlists[id].tracks() != self.queue.plain());
        if order.is_none() && !updated { return Ok((message, None)); }

        self.apply_order(order.as_deref())?;
        Ok((message, order))
    }

    pub(in crate) fn apply_order(&mut self, order: Option<&[usize]>) -> Result<()> {
        let ids = if let Some(order) = order {
            self.stop_sweep();
            reorder(&mut self.tracks, order);
            let mut ids = vec![0; order.len()];
            for (new, &old) in order.iter().enumerate() { ids[old] = new; }
            for list in &mut self.profile.as_mut().unwrap().playlists {
                for id in list.tracks.iter_mut().chain(list.sorted.iter_mut().flatten()) { *id = ids[*id]; }
            }
            self.next = self.next.and_then(|(decoder, id)| ids.get(id).map(|&new| (decoder, new)));
            self.skipped = self.skipped.and_then(|id| ids.get(id).copied());
            Some(ids)
        } else { None };
        let source = match self.source {
            Source::Library => Some((0..self.available).collect()),
            Source::List(id) => Some(self.list(id)?.to_vec()),
            Source::Manual => None,
        };
        let map = |id| match &ids {
            Some(map) => map.get(id).copied(),
            None => (id < self.playable).then_some(id),
        };
        self.queue.rebind(map, source, self.playable);
        if order.is_some() { self.start_sweep(); }
        self.prepare();
        self.pending_save = true;
        Ok(())
    }
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn carry_across_devices_preserves_queue_and_local_data() -> Result<()> {
    use crate::Command::*;
    use std::os::unix::fs::MetadataExt;
    use std::path::PathBuf;
    let _device = crate::tests::fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-carry");
    let folder = dir.join("music");
    fs::create_dir(&dir)?;
    fs::create_dir(&folder)?;
    let paths = ["00.flac","01.flac","02.flac","03.flac"].map(|name| folder.join(name));
    for path in &paths { fs::copy(input.join(path.file_name().unwrap()), path)?; }
    save(&dir, "state.json", &json!({"order":"own","path":paths[0],"writeGain":false,
        "source":"Плейлист «А»","seconds":12.345,"netOn":false}))?;
    save(&dir, "lists.json", &json!({"favorites":[paths[3]],"origins":{"opaque":"private"},
        "playlists":[{"name":"А","paths":[paths[0],paths[1]],"cover":"old.jpg"}],"future":42}))?;
    save(&dir, "look.json", &json!({"themes":[{"name":"Моя","colors":[1]}], "other":7}))?;
    let open = || Session::open_profile(&folder, &dir);
    let mut s = open()?;
    let foreign = |i: usize| json!({"path":format!("/other/{i}"), "tags":s.tracks[i].tags().unwrap()});
    let file = json!({"v":1,"collected":["Пасха","unknown"],"themes":[{"name":"моя","colors":[2]},
        {"name":"Vice","colors":[3],"ignored":7}],"lists":{
        "favorites":[foreign(1),5,foreign(1)],"own":[foreign(2),foreign(0),foreign(1)],
        "playlists":[{"name":"А","tracks":[foreign(0),foreign(2)]},{"name":"Б","tracks":[foreign(1)]},
            {"name":"А","tracks":[foreign(2),{"path":"/away"}]}, {"name":7}]
    }});
    let bytes = pack(&file, CARRY)?;
    let mut damaged = bytes.clone();
    damaged[1] ^= 1;
    let before = s.export_collection()?;
    assert_eq!(unpack(&before, CARRY)?["lists"]["favorites"][0]["tags"], json!(s.tracks[3].tags().unwrap()));
    for bad in [damaged, pack(&json!({"v":2}), CARRY)?, pack(&json!({"v":0}), CARRY)?, vec![0xff]] {
        assert!(s.import_collection(&bad).is_err());
        assert_eq!(before, s.export_collection()?);
    }
    s.apply(Play)?;
    s.apply(Pause)?;
    s.apply(Seek(12345))?;
    let id = s.id;
    let prepared = s.next.unwrap().0;
    let (message, order) = s.import_collection(&bytes)?;
    assert!(message.contains("Пропущено записей — 3"), "{message}");
    assert_eq!(order.unwrap(), [2,0,1,3]);
    assert_eq!(s.queue(), [1,2,0]);
    assert_eq!(s.playlists()[0].tracks(), [3,2]);
    assert_eq!(s.playlists()[2].tracks(), [2]);
    assert_eq!((s.id,s.next), (id,Some((prepared,2))));
    assert_eq!(s.position_ms, 12345);
    let exported = s.export_collection()?;
    let body = unpack(&exported, CARRY)?;
    assert_eq!(body["collected"], json!(["Пасха"]));
    assert_eq!(body["themes"],json!([{"name":"Моя","colors":[0xff000001u32],"seedAt":0},
        {"name":"Vice (своя)","colors":[0xff000003u32],"seedAt":0}]));
    assert_eq!(body["lists"]["favorites"][1]["path"], json!(paths[1]));
    assert!(body["lists"].get("origins").is_none());
    assert!(body["lists"]["playlists"][0].get("cover").is_none());
    let inodes = || ["lists.json","look.json","collection.dat"].map(|file| fs::metadata(dir.join(file)).unwrap().ino());
    let old = inodes();
    assert_eq!(s.import_collection(&exported)?, ("Всё уже есть в коллекции".into(), None));
    let mut other = file;
    other["lists"]["own"] = json!([{"path":paths[3],"tags":"unused"}]);
    s.import_collection(&pack(&other,CARRY)?)?;
    assert_eq!(old, inodes());
    s.apply(ToggleShuffle)?;
    let mixed = s.queue().to_vec();
    let append = json!({"v":1,"lists":{"playlists":[{"name":"А","tracks":[{"path":paths[3]}]}]}});
    s.import_collection(&pack(&append,CARRY)?)?;
    assert_eq!(&s.queue()[..3], mixed);
    assert_eq!(s.queue()[3], 3);
    s.save()?;
    let mixed = s.queue().to_vec();
    drop(s);
    let mut s = open()?;
    assert_eq!(s.queue(), mixed);
    assert_eq!(s.position_ms,12345);
    assert_eq!(s.tracks[s.state().index].path, paths[0]);
    s.apply(ToggleShuffle)?;
    assert_eq!(s.queue(), [1,2,0,3]);
    let lists = &s.profile.as_ref().unwrap().lists;
    assert_eq!(lists["future"], 42);
    assert_eq!(lists["playlists"][0]["cover"], "old.jpg");
    assert_eq!(lists["playlists"][0]["paths"][3], "/away");
    assert_eq!(read(&dir, "look.json", Value::Null)?["other"],7);
    drop(s);
    // Копия Linux на телефоне с другими путями, далее с телефона в портативный профиль.
    #[cfg(target_os = "linux")]
    {
        let phone = dir.join("phone");
        let music = dir.join("Music");
        fs::create_dir(&music)?;
        for (i, path) in paths.iter().enumerate() { fs::copy(path, music.join(format!("mobile-{i}.flac")))?; }
        let backup = dir.join("android.pereliv");
        fs::write(&backup, &exported)?;
        let (data, warning) = Profile::mobile(&phone, &backup, &dir.join("absent"))?;
        assert!(warning.is_none());
        let mut mobile = Session::start(&music, Some(data), Default::default())?;
        assert_eq!(mobile.playlists()[1].tracks().len(), 3);
        let local = &mobile.profile.as_ref().unwrap().lists;
        assert_eq!(local["favorites"][1], json!(music.join("mobile-1.flac")));
        assert_eq!(local["own"][0]["path"], json!(music.join("mobile-2.flac")));
        assert_eq!(local["playlists"][0]["paths"][3], "/away");
        mobile.save_playlist("Телефон")?;
        let back = mobile.export_collection()?;
        drop(mobile);
        let beside = dir.join("app");
        fs::create_dir(&beside)?;
        let system = dir.join("system");
        fs::create_dir(&system)?;
        save(&system, "state.json", &json!({"writeGain":false}))?;
        Session::set_portable(&beside, true)?;
        let (mut pc, warning) = Session::open_desktop(&folder, &system, &beside)?;
        assert!(warning.is_none());
        pc.import_collection(&back)?;
        drop(pc);
        Session::set_portable(&beside, false)?;
        let (pc, _) = Session::open_desktop(&folder, &system, &beside)?;
        assert_eq!(pc.playlists()[3].name, "Телефон");
        assert_eq!(pc.playlists()[3].tracks().len(), 4);
        assert_eq!(pc.profile.as_ref().unwrap().lists["favorites"][1], json!(paths[1]));
        assert_eq!(collected(&system)?, ["Пасха"]);
    }
    // Два одинаковых набора тегов — путь с другого устройства оставляем до уточнения.
    fs::copy(&paths[1], folder.join("copy.flac"))?;
    let mut s = open()?;
    let ambiguous = json!({"v":1,"lists":{"playlists":[{"name":"В","tracks":[
        other["lists"]["favorites"][0], {"path":paths[3]}]}]}});
    s.import_collection(&pack(&ambiguous, CARRY)?)?;
    assert_eq!(s.playlists()[3].tracks().len(), 1);
    assert_eq!(s.tracks[s.playlists()[3].tracks()[0]].path, paths[3]);
    assert_eq!(s.profile.as_ref().unwrap().lists["playlists"][2]["paths"][0], "/other/1");
    drop(s);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
fn phone_backup_priority_repair_and_flags() -> Result<()> {
    let dir = std::env::temp_dir().join(format!("backup-{:x}", fastrand::u64(..)));
    fs::create_dir(&dir)?;
    let android = dir.join("android");
    let docs = dir.join("docs");
    let open = || -> Result<Profile> {
        let (mut data, _) = Profile::mobile(&dir, &android, &docs)?;
        if let Some(copy) = data.restore_copy.take() { data.restore_collection(copy, &[])?; }
        Ok(data)
    };
    let copy = |path| pack(&json!({"v":1, "collected":["Пасха"],
        "lists":{"favorites":[{"path":path}],"playlists":[]}}), CARRY);
    let look = dir.join("look.json");
    fs::write(&look, r#"{"other":7}"#)?;
    assert_eq!(open()?.backups(-1)?, 1);
    assert_eq!(open()?.reminders(-1)?, 511);
    assert_eq!(open()?.reminders(0)?, -1);
    assert_eq!(open()?.reminders(-1)?, -1);
    assert_eq!(open()?.reminders(1)?, 511);
    fs::write(&docs, copy("/docs")?)?;
    fs::write(&android, copy("/android")?)?;
    let data = open()?;
    assert_eq!(data.lists["favorites"], json!(["/android"]));
    assert_eq!(data.backups(-1)?, 3);
    assert_eq!(data.backups(0)?, 0);
    drop(data);
    assert_eq!(read(&dir, "look.json", Value::Null)?["other"], 7);
    fs::write(&android, copy("/new")?)?;
    fs::remove_file(look)?;
    assert_eq!(open()?.lists["favorites"], json!(["/android"]));
    assert_eq!(open()?.backups(-1)?, 1);
    assert_eq!(fs::read(&android)?, copy("/new")?);
    fs::write(dir.join("lists.json"), "{}")?;
    fs::write(dir.join("collection.dat"), "bad")?;
    fs::write(&android, "bad")?;
    assert_eq!(open()?.lists["favorites"], json!(["/docs"]));
    assert_eq!(collected(&dir)?, ["Пасха"]);
    assert_eq!(open()?.reminders(-1)?, 511 ^ (1 << 5));
    assert_eq!(fs::read_to_string(dir.join("lists.json.broken"))?, "{}");
    assert_eq!(fs::read_to_string(dir.join("collection.dat.broken"))?, "bad");
    assert_eq!(fs::read(&docs)?, copy("/docs")?);
    fs::remove_dir_all(dir)
}
