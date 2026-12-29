//! Общая сессия 0.2.0. Стенды воспроизводят файлы тишины с нулевой громкостью.
use std::collections::HashMap;
use std::io::{Error, Result};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use pereliv_engine::{mix::Event, player::Player};

#[cfg(target_os = "android")]
mod android;
#[cfg(target_os = "linux")]
mod desktop;
#[cfg(target_os = "linux")]
mod drop;

const NOTICES: &str = include_str!("../notices.txt");

mod i18n;
mod catalog;
mod covers;
pub use covers::Cover;
mod edit;
pub use edit::{Changes, Editor, Rename, TagChange, name_by_tags};
mod library;
mod leveling;
mod listening;
mod network;
pub use network::{Network, Proxy};
mod profile;
mod queue;
mod seasons;
mod updates;
use profile::Profile;
pub use profile::{Playlist, Source};
#[cfg(test)]
mod tests;
use queue::Queue;
pub use queue::Repeat;

#[derive(Clone)]
pub struct Track {
    path: PathBuf,
    stamp: library::Stamp,
    artwork: covers::Artwork,
    pub title: Arc<str>,
    pub artist: Arc<str>,
    added: i64,
    album_artist_genre: Option<Box<(String, String)>>,
    key: String,
    tagged: bool,
    year: Option<u16>,
    duration_ms: i64,
    gain_db: f64,
    measured: bool,
    tag_gain_db: Option<f64>,
    write_later: bool,
}

impl Track {
    #[cfg(any(target_os = "android", test))]
    fn widget_key(&self) -> i64 {
        use std::hash::{DefaultHasher, Hash, Hasher};
        let mut hash = DefaultHasher::new();
        self.path.hash(&mut hash);
        hash.finish() as i64
    }

    fn tags(&self) -> Option<&str> {
        self.tagged.then_some(self.key.as_str())
    }

    fn album(&self) -> &str {
        &self.key[self.title.len() + self.artist.len() + 2..]
    }

    fn same_tags(&self, other: &Self) -> bool {
        self.key == other.key && self.tagged == other.tagged && self.year == other.year
            && self.duration_ms == other.duration_ms && self.album_artist_genre == other.album_artist_genre
            && self.tag_gain_db == other.tag_gain_db && self.artwork == other.artwork
    }

    fn clamp(&self, ms: i64) -> i64 {
        if self.duration_ms > 0 { ms.clamp(0, self.duration_ms - 1) } else { ms.max(0) }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Focus { Full, Duck, Hold }

#[derive(Clone, Copy, Debug)]
pub enum Command {
    Select(usize),
    UseList(usize),
    #[cfg(target_os = "linux")]
    UseLibrary,
    PlayList { list: usize, at: usize },
    MoveInList { list: usize, from: usize, to: usize },
    Next,
    Previous,
    #[cfg(target_os = "linux")]
    MediaNext,
    #[cfg(target_os = "linux")]
    MediaPrevious,
    Play,
    Pause,
    #[cfg(target_os = "linux")]
    Stop,
    Focus(Focus),
    Seek(i64),
    #[cfg(target_os = "linux")]
    Nudge(i64),
    Repeat(Repeat),
    ToggleShuffle,
    ShuffleUpcoming,
    Move { from: usize, to: usize },
    Remove(usize),
    PlayNext(usize),
    AddToEnd(usize),
    PlayQueued(usize),
    #[cfg(any(target_os = "android", test))]
    PlayWidget { at: usize, key: i64 },
    Blend(u32),
    BackAfter(u32),
    Leveling(bool),
    #[cfg(target_os = "linux")]
    WriteGain(bool),
    Poll,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct State {
    pub index: usize,
    pub playing: bool,
    pub held: bool,
    pub position_ms: i64,
    pub duration_ms: i64,
    pub repeat: Repeat,
    pub shuffled: bool,
    pub output_lost: bool,
    pub skipped: Option<usize>,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Sound {
    blend_ms: u32,
    back_ms: u32,
    leveling: bool,
    #[cfg(target_os = "linux")]
    write_gain: bool,
    direct: bool,
}

impl Sound {
    fn normalizes(self) -> bool {
        self.leveling && !self.direct
    }

    fn writes_tags(self) -> bool {
        #[cfg(target_os = "linux")]
        { self.write_gain }
        #[cfg(not(target_os = "linux"))]
        { false }
    }

    fn read(profile: Option<&Profile>) -> Self {
        let state = profile.map(|p| &p.state).unwrap_or(&serde_json::Value::Null);
        let ms = |key: &str, default, max| {
            (state[key].as_f64().unwrap_or(default).clamp(0., max) * 1000.).round() as u32
        };
        Self {
            blend_ms: ms("blend", 8., 12.),
            back_ms: ms("backAfter", 3., 10.),
            leveling: state["leveling"] != false,
            direct: state["direct"] == true,
            #[cfg(target_os = "linux")]
            write_gain: profile.is_some() && state["writeGain"] != false,
        }
    }
}

/// Все обращения к движку идут последовательно вне потока интерфейса.
pub struct Session {
    folder: PathBuf,
    watch: Option<std::os::fd::OwnedFd>,
    // Сначала библиотека, затем внешние файлы, в конце может доигрывать исчезнувший трек.
    available: usize,
    playable: usize,
    issues: Vec<library::Issue>,
    failed: Vec<PathBuf>,
    pending_save: bool,
    tracks: Vec<Track>,
    profile: Option<Profile>,
    source: Source,
    player: Player,
    id: Option<u64>,
    next: Option<(u64, usize)>,
    queue: Queue,
    playing: bool,
    focus: Focus,
    volume: f32,
    position_ms: i64,
    sound: Sound,
    sweep: Option<leveling::Sweep>,
    // После замены по тому же пути открытый декодер ещё читает прежний файл.
    detached_gain: Option<f64>,
    output_lost: bool,
    skipped: Option<usize>,
    ended: bool,
}

impl Drop for Session {
    fn drop(&mut self) {
        self.sweep = None;
        self.count_played();
        if let Some(data) = &mut self.profile && let Err(error) = data.save_listening() {
            eprintln!("{error}");
        }
    }
}

#[derive(PartialEq)]
enum Startup {
    Library,
    Desktop,
    #[cfg(any(target_os = "android", test))]
    Mobile,
}

impl Session {
    pub fn open(folder: &Path) -> Result<Self> {
        Self::start(folder, None, Changes::default())
    }

    pub fn open_profile(folder: &Path, dir: &Path) -> Result<Self> {
        Self::start(folder, Some(Profile::open(dir)?), Changes::default())
    }

    fn start(folder: &Path, profile: Option<Profile>, recovery: Changes) -> Result<Self> {
        Self::start_inner(folder, profile, recovery, Startup::Library)
    }

    fn start_inner(folder: &Path, mut profile: Option<Profile>, recovery: Changes, startup: Startup) -> Result<Self> {
        // В приложении можно открыть файл до появления папки Music. Не помечать кэш
        // пропавшим из-за недоступного диска.
        let watch = (startup == Startup::Desktop).then(library::watch).transpose();
        let problem = watch.as_ref().err().map(crate::i18n::watch);
        let watch = watch.unwrap_or(None);
        let (mut scan, readable) = match library::rescan(folder, &[], &[], &recovery, watch.as_ref()) {
            Ok(scan) => (scan, true),
            Err(error) if startup != Startup::Library => {
                let mut scan = library::Scan::default();
                scan.issues.push(crate::i18n::music_folder(&error).into());
                (scan, false)
            }
            Err(error) => return Err(error),
        };
        if let Some(message) = problem { scan.issues.push(message.into()); }
        scan.moved = recovery.moved;
        scan.edited = recovery.edit;
        if let Some(edit) = &mut scan.edited && let Some(to) = scan.moved.get(&edit.path) {
            edit.path.clone_from(to);
        }
        let mut tracks = match &mut profile {
            _ if !readable => Vec::new(),
            Some(data) => data.load_tracks(&mut scan)?,
            None => library::load(&mut scan, None, "own", false)?,
        };
        let available = tracks.len();
        let mut queue = Queue::library(available);
        let mut source = Source::Library;
        let mut position_ms = 0;
        let sound = Sound::read(profile.as_ref());
        if let Some(data) = &mut profile {
            if !scan.moved.is_empty() || scan.edited.is_some() {
                let edited = scan.edited.as_ref().and_then(|e| tracks.iter().find(|t| t.path == e.path && t.stamp == e.after));
                data.relink(&scan.moved, edited, None)?;
                data.recover_paths(&scan.moved)?;
            }
            // Если XDG_MUSIC_DIR отключили, не запускать трек из прежней
            // библиотеки как внешний. Явная очередь файлов живёт независимо.
            if readable || data.state["source"] == "Очередь"
                && data.state["path"].as_str().is_some_and(|p| !Path::new(p).starts_with(folder)) {
                (source, position_ms) = data.restore(folder, &mut tracks, &mut queue)?;
            }
        }
        scan.issues.sort_unstable();
        if let Some(data) = &profile {
            data.note(&crate::i18n::startup(available, scan.issues.len()), false, None);
        }
        if tracks.is_empty() && startup == Startup::Library {
            let mut message = String::from(crate::i18n::tr("Нет доступных треков"));
            for issue in scan.issues {
                message.push('\n');
                message.push_str(&issue.to_string());
            }
            return Err(Error::other(message));
        }
        let mut player = Player::new().map_err(|e| Error::other(e.to_string()))?;
        let volume = 0.; // Беззвучный стенд.
        player.set_volume(volume);
        player.set_paused(true);
        if sound.direct { player.set_direct(true); }
        player.set_blend(sound.blend_ms as f64 / 1000.);
        let mut session = Self {
            folder: folder.to_owned(), watch,
            available, playable: tracks.len(), issues: scan.issues, failed: scan.failed,
            pending_save: false,
            queue, source, profile,
            tracks,
            player,
            id: None,
            next: None,
            playing: false,
            focus: Focus::Full, volume,
            position_ms, sound,
            sweep: None, detached_gain: None,
            output_lost: false,
            skipped: None,
            ended: false,
        };
        session.start_sweep();
        Ok(session)
    }

    pub fn tracks(&self) -> &[Track] {
        &self.tracks
    }

    pub fn library(&self) -> &[Track] {
        &self.tracks[..self.available]
    }

    fn erase_now(&self) -> bool {
        self.profile.as_ref().is_some_and(|p| p.state["eraseNow"] == true)
    }

    fn set_erase_now(&mut self, on: bool) -> Result<()> {
        if self.erase_now() == on { return Ok(()); }
        self.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?
            .preferences([("eraseNow", on.into())])
    }

    pub fn read_errors(&self) -> Vec<String> {
        self.issues.iter().map(ToString::to_string).collect()
    }

    fn scan(&self, changes: &Changes) -> Result<library::Scan> {
        let mut scan = library::rescan(&self.folder, self.library(), &self.failed, changes, self.watch.as_ref())?;
        scan.audio_changed |= self.tracks[self.available..self.playable].iter()
            .any(|t| !t.stamp.matches(&t.path));
        if let Some(t) = self.tracks.get(self.playable) && !t.path.starts_with(&self.folder) {
            scan.audio_changed |= t.path.is_file();
        }
        Ok(scan)
    }

    /// Для каждой новой строки возвращаем прежний номер, если миниатюру можно оставить.
    /// После изменения интерфейс забирает состояние через Poll, тогда же сохраняется позиция.
    pub fn refresh(&mut self) -> Result<Option<Vec<Option<usize>>>> {
        self.refresh_after(None)
    }

    pub fn refresh_after(&mut self, edit: Option<TagChange>) -> Result<Option<Vec<Option<usize>>>> {
        self.refresh_files(Changes { edit, ..Default::default() })
    }

    pub fn refresh_files(&mut self, changes: Changes) -> Result<Option<Vec<Option<usize>>>> {
        self.collect_gains();
        let mut scan = self.scan(&changes)?;
        // Пока шёл обход, поток мог заменить файл копией с тегом.
        let reload = scan.audio_changed;
        let result = (|| {
            if reload && self.stop_sweep() {
                scan = self.scan(&changes)?;
            }
            let reuse = if scan.audio_changed {
                scan.edited = changes.edit;
                if let Some(edit) = &mut scan.edited && let Some(to) = scan.moved.get(&edit.path) {
                    edit.path.clone_from(to);
                }
                self.replace_library(&mut scan, changes.reread)?
            } else {
                scan.pictures.refresh(&mut self.tracks, self.available)
            };
            scan.issues.sort_unstable();
            if let Some(data) = &self.profile && (reuse.is_some() || scan.issues != self.issues) {
                data.note(&crate::i18n::refresh(self.available, scan.issues.len()), false, None);
            }
            self.issues = scan.issues;
            self.failed = scan.failed;
            Ok(reuse)
        })();
        if reload || (self.sweep.is_none() && self.sound.writes_tags()
            && self.library().iter().any(|t| t.write_later)) {
            self.start_sweep();
        }
        result
    }

    fn replace_library(&mut self, scan: &mut library::Scan, reread: bool) -> Result<Option<Vec<Option<usize>>>> {
        let mut tracks = match &mut self.profile {
            Some(data) => data.load_tracks(scan)?,
            None => library::load(scan, None, "own", false)?,
        };
        let available = tracks.len();
        tracks.reserve_exact(self.tracks.len() - self.available);
        for old in &self.tracks[self.available..] {
            if old.path.starts_with(&self.folder) || scan.moved.contains_key(&old.path) { continue; }
            if old.stamp.matches(&old.path) || self.source == Source::Manual && !old.path.exists()
                && scan.removed.as_ref() != Some(&old.path) {
                tracks.push(old.clone());
            } else if let Ok(track) = library::outside(&old.path) {
                tracks.push(track);
            }
        }
        if scan.removed.is_none() && scan.edited.is_none() && available == self.available && tracks.len() == self.playable && tracks.iter()
            .zip(&self.tracks).all(|(a, b)| a.path == b.path && a.stamp == b.stamp && (!reread || a.same_tags(b))) {
            return Ok(scan.pictures.refresh(&mut self.tracks, available));
        }
        if self.tracks.is_empty() {
            let mut queue = Queue::library(available);
            queue.revision = self.queue.revision + 1;
            if let Some(data) = &mut self.profile {
                (self.source, self.position_ms) = data.restore(&self.folder, &mut tracks, &mut queue)?;
            }
            self.available = available;
            self.playable = tracks.len();
            self.tracks = tracks;
            self.queue = queue;
            self.pending_save = true;
            return Ok(Some(vec![None; self.playable]));
        }
        let index = profile::Index::new(&tracks, available);
        let mut ids = index.remap(&self.tracks, &scan.moved, &self.folder);
        if let Some(path) = &scan.removed && let Some(old) = self.tracks.iter().position(|t| t.path == *path) {
            ids[old] = None;
        }
        let mut reuse = vec![None; tracks.len()];
        let mut edited = None;
        let mut retagged = None;
        for (old, mapped) in ids.iter().enumerate() {
            if let Some(new) = *mapped {
                let before = &self.tracks[old];
                let after = &tracks[new];
                if before.path != after.path {
                    scan.moved.insert(before.path.clone(), after.path.clone());
                }
                if scan.edited.as_ref().is_some_and(|e| e.path == after.path
                    && e.before == before.stamp && e.after == after.stamp) {
                    edited = Some(new);
                    if before.tags() != after.tags() {
                        retagged = Some(after);
                    }
                } else if before.path == after.path && before.stamp == after.stamp && before.artwork == after.artwork
                    && before.title == after.title && before.artist == after.artist
                    && (!reread || before.same_tags(after)) {
                    reuse[new] = Some(old);
                }
            }
        }
        // Пока читались теги, движок мог начать подготовленный трек.
        self.skipped = None;
        self.poll()?;
        self.count_played();
        if let Some(data) = &mut self.profile {
            data.relink(&scan.moved, retagged, scan.removed.as_deref())?;
            data.resolve_lists(&index)?;
        }
        drop(index);
        // На стенде без профиля и при недоступном кэше замеры есть только в памяти.
        for (old, mapped) in ids.iter().enumerate() {
            if let Some(new) = *mapped && (edited == Some(new) || self.tracks[old].stamp == tracks[new].stamp)
                && !tracks[new].measured && self.tracks[old].measured {
                tracks[new].gain_db = self.tracks[old].gain_db;
                tracks[new].measured = true;
                tracks[new].write_later = self.tracks[old].write_later;
            }
        }
        let source = match self.source {
            Source::Library => Some((0..available).collect()),
            Source::List(list) => Some(self.list(list)?.to_vec()),
            Source::Manual => None,
        };
        let current = self.queue.current();
        if self.id.is_some() && let Some(new) = ids[current]
            && edited != Some(new) && self.tracks[current].stamp != tracks[new].stamp {
            self.detached_gain.get_or_insert(self.tracks[current].gain_db);
        }
        let deleted = scan.removed.as_ref() == Some(&self.tracks[current].path);
        let (playing, focus) = (self.playing, self.focus);
        if deleted {
            // До перенумерации счётчик ещё относится к удаляемому треку.
            self.stop();
        }
        self.available = available;
        self.playable = tracks.len();
        self.queue.rebind(|id| ids[id], source, self.playable);
        self.skipped = self.skipped.and_then(|id| ids[id]);
        if let Some((id, old)) = self.next {
            if let Some(new) = ids[old] && (edited == Some(new) || self.tracks[old].stamp == tracks[new].stamp) {
                self.next = Some((id, new));
            } else {
                self.clear_next();
            }
        }
        let mut resume = false;
        if deleted {
            // После rebind удалённый трек временно стоит перед прежним следующим.
            let next = self.queue.following(true, 0);
            resume = playing && next.is_some();
            if let Some(id) = next.or_else(|| self.queue().iter().copied().find(|&id| id < self.playable)) {
                self.queue.select(id);
            } else {
                // Внешние файлы из прежней очереди не становятся текущими сами по себе.
                if available == 0 && !tracks.is_empty() {
                    tracks.clear();
                    reuse.clear();
                    self.playable = 0;
                    self.skipped = None;
                    if let Some(data) = &mut self.profile {
                        data.resolve_lists(&profile::Index::new(&[], 0))?;
                    }
                }
                let revision = self.queue.revision;
                self.queue = Queue::library(available);
                self.queue.revision = revision;
                self.source = Source::Library;
            }
        } else if ids[current].is_none() {
            // Декодер ещё держит файл. Оставляем его только в очереди до перехода.
            tracks.push(self.tracks.swap_remove(current));
            reuse.push(Some(current));
        }
        self.tracks = tracks;
        self.pending_save = true;
        if !self.tracks.is_empty() {
            if resume {
                let next = self.queue.current();
                match self.open_track(next, 0, true) {
                    Ok(()) => self.set_output(true, focus),
                    Err(error) => {
                        eprintln!("{error}");
                        self.skipped = Some(next);
                    }
                }
            }
            self.retune();
            self.prepare();
        }
        Ok(Some(reuse))
    }

    pub fn queue(&self) -> &[usize] {
        self.queue.tracks()
    }

    pub fn playlists(&self) -> &[Playlist] {
        self.profile.as_ref().map_or(&[], |data| &data.playlists)
    }

    pub fn source(&self) -> Source {
        self.source
    }

    pub fn save_playlist(&mut self, name: &str) -> Result<()> {
        self.collection("save", -1, -1, name, &[]).map(|_| ())
    }

    fn list(&self, index: usize) -> Result<&[usize]> {
        self.playlists().get(index).map(Playlist::tracks)
            .ok_or_else(|| Error::other(crate::i18n::tr("Нет такого списка")))
    }

    fn count_played(&mut self) {
        if self.queue().is_empty() { return; }
        if let Some(data) = &mut self.profile {
            data.listening.tick(&self.tracks[self.queue.current()], self.playing && !self.output_lost);
        }
    }

    pub fn save(&mut self) -> Result<()> {
        self.count_played();
        if let Some(data) = &mut self.profile {
            // Как в MPRIS: без выхода воспроизведение приостановлено. В самой сессии
            // сохраняем намерение продолжить, если устройство вернётся до выхода.
            let playing = self.playing && !self.output_lost;
            let state = data.save_state(&self.tracks, &self.queue, self.source, self.position_ms, playing);
            let stats = data.save_listening();
            self.pending_save = true;
            state.and(stats)?;
        }
        self.pending_save = false;
        Ok(())
    }

    pub fn state(&self) -> State {
        let index = if self.tracks.is_empty() { 0 } else { self.queue.current() };
        State {
            index,
            playing: self.playing,
            held: self.focus == Focus::Hold,
            position_ms: self.position_ms,
            duration_ms: self.tracks.get(index).map_or(0, |t| t.duration_ms),
            repeat: self.queue.repeat,
            shuffled: self.queue.shuffled(),
            output_lost: self.output_lost,
            skipped: self.skipped,
        }
    }

    /// Применить новый порядок активного источника, не переоткрывая текущий поток.
    pub fn continue_from(&mut self, tracks: Vec<usize>) -> Result<State> {
        if self.tracks.is_empty() { return Err(Error::other(crate::i18n::tr("Нет доступных треков"))); }
        self.skipped = None;
        self.poll()?;
        self.queue.continue_from(tracks, self.available)?;
        self.source = Source::Manual;
        self.prepare();
        self.save()?;
        Ok(self.state())
    }

    fn set_sound(&mut self, sound: Sound) -> Result<State> {
        let old = self.sound;
        if sound == old { return Ok(self.state()); }
        if sound.blend_ms > 12000 || sound.back_ms > 10000 {
            return Err(Error::other(crate::i18n::tr("Перелив до 12 секунд, возврат к началу до 10 секунд")));
        }
        #[cfg(target_os = "linux")]
        if sound.write_gain && self.profile.is_none() {
            return Err(Error::other(crate::i18n::tr("Для записи тегов нужен профиль")));
        }
        // Сначала одна атомарная запись. При сбое не меняем звук и не запускаем запись тегов.
        if let Some(data) = &mut self.profile {
            data.preferences([
                ("blend", (sound.blend_ms as f64 / 1000.).into()),
                ("backAfter", (sound.back_ms as f64 / 1000.).into()),
                ("leveling", sound.leveling.into()),
                ("direct", sound.direct.into()),
                #[cfg(target_os = "linux")]
                ("writeGain", sound.write_gain.into()),
            ])?;
        }
        self.apply_sound(sound);
        Ok(self.state())
    }

    fn apply_sound(&mut self, sound: Sound) {
        let old = std::mem::replace(&mut self.sound, sound);
        if old.direct != sound.direct { self.player.set_direct(sound.direct); }
        if old.blend_ms != sound.blend_ms {
            self.player.set_blend(sound.blend_ms as f64 / 1000.);
        }
        if old.normalizes() != sound.normalizes() { self.retune(); }
        if old.writes_tags() != sound.writes_tags()
            || (old.normalizes() != sound.normalizes() && !sound.writes_tags()) {
            self.stop_sweep();
            self.start_sweep();
        }
    }

    fn reset_settings(&mut self) -> Result<()> {
        let data = self.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?;
        data.reset_settings()?;
        self.apply_sound(Sound::read(self.profile.as_ref()));
        Ok(())
    }

    fn gain(&self, index: usize) -> f64 {
        if self.sound.normalizes() { self.tracks[index].gain_db } else { 0. }
    }

    fn retune(&mut self) {
        if let Some(id) = self.id {
            let gain = self.detached_gain.unwrap_or(self.tracks[self.queue.current()].gain_db);
            self.player.set_gain(id, if self.sound.normalizes() { gain } else { 0. });
        }
        if let Some((id, index)) = self.next {
            self.player.set_gain(id, self.gain(index));
        }
    }

    fn start_sweep(&mut self) {
        let write = self.sound.writes_tags();
        if self.sound.normalizes() || write {
            self.sweep = leveling::Sweep::start(self.library(), &self.queue, self.profile.as_ref(), write);
        }
    }

    fn stop_sweep(&mut self) -> bool {
        if let Some(sweep) = &mut self.sweep {
            sweep.stop();
        }
        self.collect_gains()
    }

    fn collect_gains(&mut self) -> bool {
        let Some(sweep) = &self.sweep else { return false };
        let mut retune = false;
        let mut written = false;
        loop {
            match sweep.results.try_recv() {
                Ok((index, update)) => {
                    let track = &mut self.tracks[index];
                    track.measured = true;
                    track.write_later = update.write_later;
                    if track.stamp != update.stamp {
                        track.stamp = update.stamp;
                        track.tag_gain_db = Some(update.gain);
                        written = true;
                    }
                    if track.gain_db != update.gain {
                        track.gain_db = update.gain;
                        retune |= index == self.queue.current() || self.next.is_some_and(|(_, i)| i == index);
                    }
                }
                Err(std::sync::mpsc::TryRecvError::Empty) => break,
                Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                    self.sweep = None;
                    break;
                }
            }
        }
        if retune && self.sound.normalizes() {
            self.retune();
        }
        written
    }

    fn open_track(&mut self, index: usize, position_ms: i64, new_play: bool) -> Result<()> {
        let track = self.tracks.get(index).ok_or_else(|| Error::other(crate::i18n::tr("Нет такого трека")))?;
        let position_ms = track.clamp(position_ms);
        let gain = self.gain(index);
        let opened = if position_ms == 0 {
            self.player.play(&track.path, gain)
        } else {
            self.player.seek(&track.path, gain, position_ms as f64 / 1000.)
        };
        self.id = Some(opened.map_err(|e| Error::other(format!("{}: {e}", track.title)))?);
        self.detached_gain = None;
        self.count_played();
        if let Some(data) = &mut self.profile {
            data.listening.start(self.player.take_played(), new_play);
        }
        self.ended = false;
        self.position_ms = position_ms;
        Ok(())
    }

    fn set_playing(&mut self, playing: bool) {
        self.set_output(playing, if playing { self.focus } else { Focus::Full });
    }

    fn stop(&mut self) {
        self.set_playing(false);
        self.clear_next();
        self.player.stop();
        self.id = None;
        self.position_ms = 0;
        self.detached_gain = None;
        self.ended = false;
    }

    fn output_volume(&self) -> f32 {
        if self.focus == Focus::Duck { self.volume * 0.3 } else { self.volume }
    }

    /// Линейный уровень до временного приглушения.
    pub fn set_volume(&mut self, volume: f32) {
        let volume = if volume.is_finite() { volume.clamp(0., 1.) } else { 0. };
        if volume == self.volume { return; }
        self.volume = volume;
        self.player.set_volume(self.output_volume());
    }

    fn set_output(&mut self, playing: bool, focus: Focus) {
        let paused = !playing || focus == Focus::Hold;
        let was_paused = !self.playing || self.focus == Focus::Hold;
        let old_volume = self.output_volume();
        self.count_played();
        self.playing = playing;
        self.focus = focus;
        if paused != was_paused { self.player.set_paused(paused); }
        let volume = self.output_volume();
        if old_volume != volume { self.player.set_volume(volume); }
    }

    fn play_queued(&mut self, index: usize, play: bool) -> Result<()> {
        self.open_track(index, 0, true)?;
        self.queue.select(index);
        self.set_playing(play);
        Ok(())
    }

    fn previous(&mut self, play: bool) -> Result<()> {
        let restart = self.sound.back_ms > 0 && self.position_ms > i64::from(self.sound.back_ms);
        self.play_queued(self.queue.previous(restart), play)
    }

    fn advance(&mut self, play: bool, manual: bool) -> Result<()> {
        let mut failure = None;
        let mut skipped = 0;
        while let Some(index) = self.queue.following(manual, skipped) {
            match self.play_queued(index, play) {
                Ok(()) => return Ok(()),
                Err(error) => {
                    eprintln!("{error}");
                    self.skipped = Some(index);
                    failure = Some(error);
                    skipped += 1;
                }
            }
        }
        failure.map_or(Ok(()), Err)
    }

    fn clear_next(&mut self) {
        if self.next.take().is_some() {
            if let Some(data) = &mut self.profile {
                data.listening.next = None;
            }
            self.player.set_next(None).expect("сброс без открытия файла");
        }
    }

    fn prepare(&mut self) {
        let missing = self.queue.current() >= self.playable;
        let following = self.queue.following(missing, 0);
        if let Some(sweep) = &self.sweep {
            sweep.prioritize(self.queue.current(), following);
        }
        if self.id.is_none() {
            return;
        }
        // Если файл исчез, повтор одного недоступен. Доигрываем и идём дальше.
        if self.next.map(|(_, track)| track) == following {
            return;
        }
        // При ошибке открытия нового файла старый следующий не должен заиграть.
        self.clear_next();
        let mut skipped = 0;
        while let Some(index) = self.queue.following(missing, skipped) {
            let track = &self.tracks[index];
            match self.player.set_next(Some((&track.path, self.gain(index)))) {
                Ok(Some(id)) => {
                    self.next = Some((id, index));
                    if let Some(data) = &mut self.profile {
                        data.listening.next = self.player.take_played();
                    }
                    break;
                }
                Ok(None) => break,
                Err(error) => {
                    eprintln!("{}", crate::i18n::track_failed(&error, &track.title));
                    self.skipped = Some(index);
                    skipped += 1;
                }
            }
        }
    }

    pub fn apply(&mut self, command: Command) -> Result<State> {
        self.apply_with_results(command, &[])
    }

    fn apply_with_results(&mut self, command: Command, results: &[i32]) -> Result<State> {
        let before = (self.id, self.playing, self.output_lost);
        let result = self.run(command, results);
        if let Some(data) = &self.profile {
            if let Err(e) = &result {
                data.note(&crate::i18n::failed_action(format_args!("{command:?}"), e.kind()), false, None);
            } else if before.2 != self.output_lost {
                data.note(if self.output_lost { crate::i18n::tr("Выход звука недоступен") } else { crate::i18n::tr("Выход звука восстановлен") }, false, None);
            } else if before.0 != self.id || before.1 != self.playing {
                let name = self.tracks.get(self.queue.current()).and_then(|t| t.path.file_name()?.to_str());
                data.note(if self.playing { crate::i18n::tr("Воспроизведение") } else { crate::i18n::tr("Пауза") }, true, name);
            }
        }
        result
    }

    fn run(&mut self, command: Command, results: &[i32]) -> Result<State> {
        if self.tracks.is_empty() {
            if !matches!(command, Command::Poll | Command::Pause) { return Err(Error::other(crate::i18n::tr("Нет доступных треков"))); }
            if self.pending_save { self.save()?; }
            return Ok(self.state());
        }
        self.skipped = None;
        let before = (self.id, self.playing);
        let previous = self.queue.current();
        let revision = self.queue.revision;
        self.poll()?;
        let current = self.queue.current();
        if revision != self.queue.revision && matches!(command,
            Command::PlayQueued(_) | Command::Move { .. } | Command::Remove(_)) {
            self.pending_save = true;
            return Err(Error::other(crate::i18n::tr("Порядок треков изменился")));
        }
        // Пока команда ждала, мог начаться следующий трек. Не перематывать его.
        let command = match command {
            #[cfg(target_os = "linux")]
            Command::Nudge(step) => Command::Seek(self.position_ms.saturating_add(step)),
            other => other,
        };
        let command = if previous != current && matches!(command, Command::Seek(_)) { Command::Poll } else { command };
        let revision = self.queue.revision;
        match command {
            #[cfg(target_os = "linux")]
            Command::UseLibrary => {
                if current < self.available {
                    self.queue.play_library(self.available, current);
                    self.source = Source::Library;
                } else {
                    // Внешний файл остаётся первым до конца воспроизведения.
                    self.queue.start_list((0..self.available).collect(), current);
                    self.source = Source::Manual;
                }
            }
            Command::UseList(list) => {
                let tracks = self.list(list)?.to_vec();
                self.queue.start_list(tracks, current);
                self.source = Source::List(list);
            }
            Command::PlayList { list, at } => {
                let index = *self.list(list)?.get(at).ok_or_else(|| Error::other(crate::i18n::tr("Нет трека в списке")))?;
                self.open_track(index, 0, true)?;
                if self.source == Source::List(list) && self.queue.follows_source()
                    && self.queue().get(at) == Some(&index) {
                    self.queue.select_in_source(at);
                } else {
                    self.queue.start_list(self.list(list)?.to_vec(), index);
                    self.source = Source::List(list);
                }
                self.set_playing(true);
            }
            Command::MoveInList { list, from, to } => {
                let data = self.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?;
                let sorted = data.move_track(list, from, to, &self.tracks)?;
                if sorted {
                    self.sync_lists()?;
                } else if self.source == Source::List(list) {
                    self.queue.move_in_list(from, to);
                    self.prepare();
                }
                return Ok(self.state());
            }
            Command::Select(index) => {
                if index >= self.available {
                    return Err(Error::other(crate::i18n::tr("Нет такого трека")));
                }
                if !results.is_empty() && (results[0] < 0 || results[results.len()-1] as usize >= self.available
                    || results.windows(2).any(|p| p[0] >= p[1]) || results.binary_search(&(index as i32)).is_err()) {
                    return Err(Error::other(crate::i18n::tr("Результаты поиска изменились")));
                }
                self.open_track(index, 0, true)?;
                if !results.is_empty() {
                    self.queue.start_list(results.iter().map(|&id| id as usize).collect(), index);
                    self.source = Source::Manual;
                } else if self.source == Source::Library && self.queue.follows_source() {
                    self.queue.select_in_source(index);
                } else {
                    self.queue.play_library(self.available, index);
                    self.source = Source::Library;
                }
                self.set_playing(true);
            }
            Command::PlayQueued(at) => {
                let index = *self.queue().get(at).ok_or_else(|| Error::other(crate::i18n::tr("Нет трека в очереди")))?;
                self.play_queued(index, true)?;
            }
            #[cfg(any(target_os = "android", test))]
            Command::PlayWidget { at, key } => {
                let index = self.queue().get(at).filter(|&&id| self.tracks[id].widget_key() == key)
                    .ok_or_else(|| Error::other(crate::i18n::tr("Очередь уже изменилась")))?;
                self.play_queued(*index, true)?;
            }
            Command::Next => self.advance(true, true)?,
            Command::Previous => self.previous(true)?,
            // Системные команды MPRIS сохраняют паузу, в том числе при переливе.
            #[cfg(target_os = "linux")]
            Command::MediaNext if self.id.is_none() && self.position_ms == 0 => {
                if let Some(next) = self.queue.following(true, 0) { self.queue.select(next); }
            }
            #[cfg(target_os = "linux")]
            Command::MediaPrevious if self.id.is_none() && self.position_ms == 0 => {
                self.queue.select(self.queue.previous(false));
            }
            #[cfg(target_os = "linux")]
            Command::MediaNext if self.queue.following(true, 0).is_none() => self.stop(),
            #[cfg(target_os = "linux")]
            Command::MediaNext => self.advance(self.playing, true)?,
            #[cfg(target_os = "linux")]
            Command::MediaPrevious => self.previous(self.playing)?,
            Command::Play if self.id.is_none() => {
                self.open_track(current, self.position_ms, true)?;
                self.set_playing(true);
            }
            #[cfg(target_os = "linux")]
            Command::Nudge(_) => unreachable!(),
            Command::Seek(ms) if self.id.is_some() => self.open_track(current, ms, false)?,
            Command::Seek(ms) => self.position_ms = self.tracks[current].clamp(ms),
            Command::Play => self.set_playing(true),
            Command::Pause => self.set_playing(false),
            #[cfg(target_os = "linux")]
            Command::Stop => self.stop(),
            Command::Repeat(mode) => self.queue.repeat = mode,
            Command::ToggleShuffle => self.queue.toggle_shuffle(),
            Command::ShuffleUpcoming => self.queue.shuffle_upcoming(),
            Command::Move { from, to } => self.queue.move_track(from, to)?,
            Command::Remove(index) => self.queue.remove(index),
            Command::PlayNext(index) | Command::AddToEnd(index) => {
                if index >= self.available {
                    return Err(Error::other(crate::i18n::tr("Нет такого трека")));
                }
                self.queue.put(index, matches!(command, Command::PlayNext(_)));
            }
            Command::Blend(ms) => return self.set_sound(Sound { blend_ms: ms.min(12000), ..self.sound }),
            Command::BackAfter(ms) => return self.set_sound(Sound { back_ms: ms.min(10000), ..self.sound }),
            Command::Leveling(leveling) => return self.set_sound(Sound { leveling, ..self.sound }),
            #[cfg(target_os = "linux")]
            Command::WriteGain(write_gain) => return self.set_sound(Sound { write_gain, ..self.sound }),
            Command::Poll | Command::Focus(_) => {
                if let Command::Focus(focus) = command && self.playing && focus != self.focus
                    // Приглушение не снимает временную паузу. Ждём возврата фокуса.
                    && !(self.focus == Focus::Hold && focus == Focus::Duck) {
                    self.set_output(true, focus);
                    if focus == Focus::Hold { self.pending_save = true; }
                }
                let due = self.playing && self.focus != Focus::Hold &&
                    self.profile.as_ref().is_some_and(|p| p.saved.elapsed().as_secs() >= 10);
                if self.pending_save || due || before != (self.id, self.playing) {
                    self.save()?;
                }
                return Ok(self.state());
            }
        }
        match command {
            Command::Move { .. } | Command::PlayNext(_) | Command::AddToEnd(_) | Command::Remove(_)
                if self.queue.revision != revision => self.source = Source::Manual,
            Command::ShuffleUpcoming if !self.queue.shuffled() => self.source = Source::Manual,
            _ => {}
        }
        if !matches!(command, Command::Pause | Command::Seek(_)) {
            self.prepare();
        }
        self.save()?;
        Ok(self.state())
    }

    fn poll(&mut self) -> Result<()> {
        let mut prepare = false;
        for event in self.player.poll() {
            match event {
                // При переливе Started следующего приходит раньше Ended предыдущего.
                Event::Started(id) => {
                    if let Some((expected, index)) = self.next && id == expected {
                        if let Some(data) = &mut self.profile {
                            data.listening.advance(&self.tracks[self.queue.current()], self.playing && !self.output_lost);
                        }
                        self.next = None;
                        self.id = Some(id);
                        self.detached_gain = None;
                        self.queue.select(index);
                        self.position_ms = 0;
                        prepare = true;
                        self.ended = false;
                    }
                }
                // Ended и Drained могут попасть в разные вызовы poll.
                Event::Ended(id) if self.id == Some(id) => self.ended = true,
                Event::Drained if self.ended => {
                    self.ended = false;
                    // Движок мог опустеть, пока открывался уже переданный ему следующий трек.
                    if self.next.is_some() { continue; }
                    // Два коротких файла успели закончиться до одного опроса.
                    if prepare && self.playing {
                        self.id = None;
                        if let Err(error) = self.advance(true, false) {
                            self.set_playing(false);
                            return Err(error);
                        }
                        if self.id.is_some() { continue; }
                    }
                    self.set_playing(false);
                    self.id = None;
                    self.position_ms = 0;
                }
                Event::Reset if self.id.is_some() => {
                    self.id = None;
                    self.next = None;
                    if let Err(error) = self.open_track(self.queue.current(), self.position_ms, false) {
                        self.set_playing(false);
                        return Err(error);
                    }
                    prepare = true;
                }
                Event::NoOutput | Event::OutputBack => {
                    self.count_played();
                    self.output_lost = event == Event::NoOutput;
                    if self.playing { self.pending_save = true; }
                }
                _ => {}
            }
        }
        if self.playing && let Some((id, seconds)) = self.player.now() && self.id == Some(id) {
            self.position_ms = (seconds * 1000.) as i64;
        }
        self.collect_gains();
        if prepare {
            self.prepare();
        }
        Ok(())
    }
}

impl Session {
    fn open_files(&mut self, paths: &[&Path]) -> Result<()> {
        // Индекс только для запроса. Для внешних файлов библиотеку не обходим.
        let mut wanted: HashMap<_, _> = paths.iter().map(|p| (p.as_os_str(), None)).collect();
        let mut left = wanted.len();
        let start = if paths.iter().any(|p| p.starts_with(&self.folder)) { 0 } else { self.available };
        for (i, track) in self.tracks.iter().enumerate().take(self.playable).skip(start) {
            if let Some(slot) = wanted.get_mut(track.path.as_os_str()) {
                *slot = Some(i);
                left -= 1;
                if left == 0 { break; }
            }
        }
        let mut ids = Vec::with_capacity(wanted.len());
        let mut extra = Vec::new();
        let mut failures = Vec::new();
        for &path in paths {
            let Some(found) = wanted.remove(path.as_os_str()) else { continue };
            if let Some(id) = found {
                if pereliv_engine::media_metadata(path).is_ok_and(|s| s.is_file()) {
                    ids.push(id);
                } else {
                    failures.push(crate::i18n::unavailable(path.display()));
                }
            } else {
                match library::outside(path) {
                    Ok(track) => {
                        ids.push(self.tracks.len() + extra.len());
                        extra.push(track);
                    }
                    Err(error) => failures.push(format!("{} — {error}", path.display())),
                }
            }
        }
        if let Some(&first) = ids.first() {
            self.poll()?;
            self.skipped = None;
            let old = self.tracks.len();
            // Первая внешняя запись не должна удваивать ёмкость большой библиотеки.
            self.tracks.reserve_exact(extra.len());
            self.tracks.extend(extra);
            if let Err(error) = self.open_track(first, 0, true) {
                self.tracks.truncate(old);
                return Err(error);
            }
            if self.queue.open_files(ids, old) { self.source = Source::Manual; }
            self.playable = self.tracks.len();
            self.set_playing(true);
            self.prepare();
            self.save()?;
        }
        if failures.is_empty() { Ok(()) }
        else { Err(Error::other(crate::i18n::failed_files(failures.len(), failures.join("\n")))) }
    }
}
