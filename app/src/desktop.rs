//! C API для linux/session.h. Qt последовательно вызывает сессию на одном потоке.
use super::{Changes, Command, Editor, Rename, Repeat, Session, Source, drop::Import, library, profile};
use pereliv_engine::ffi::{attempt, give_bytes, path_from};
use std::ffi::{CString, c_char, c_void};
use std::io::{Error, Result};
use std::path::Path;
use std::ptr::null_mut;

#[repr(C)]
#[derive(Default)]
pub struct Status {
    count: usize,
    index: usize,
    position: i64,
    duration: i64,
    repeat: i32,
    playing: bool,
    lost: bool,
    shuffled: bool,
    stopped: bool,
    revision: u64,
    level: f32,
    source: i32,
}

impl Status {
    fn new(session: &Session, state: super::State) -> Self {
        Self {
            count: session.available, index: state.index,
            position: state.position_ms, duration: state.duration_ms,
            repeat: state.repeat as i32, shuffled: state.shuffled,
            playing: state.playing, lost: state.output_lost,
            stopped: session.id.is_none() && state.position_ms == 0,
            revision: session.queue.revision,
            level: if state.playing { session.player.level() } else { 0. },
            source: match session.source() {
                Source::Library => -1,
                Source::Manual => -2,
                Source::List(i) => i as i32,
            },
        }
    }
}

#[repr(C)]
struct Text {
    data: *const u8,
    len: usize,
}

#[unsafe(no_mangle)]
extern "C" fn blik_user_agent() -> *const c_char {
    concat!("Pereliv/", env!("CARGO_PKG_VERSION"), " (https://github.com/tomon-one/pereliv)\0").as_ptr().cast()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_set_language(code: Text) {
    if let Ok(code) = unsafe { code.utf8() } { pereliv_engine::i18n::set_language(code); }
}

impl Text {
    fn new(bytes: &[u8]) -> Self { Self { data: bytes.as_ptr(), len: bytes.len() } }

    unsafe fn bytes(&self) -> Result<&[u8]> {
        if self.len == 0 { return Ok(&[]); }
        if self.data.is_null() { return Err(Error::other(crate::i18n::tr("Не переданы данные"))); }
        Ok(unsafe { std::slice::from_raw_parts(self.data, self.len) })
    }

    unsafe fn utf8(&self) -> Result<&str> {
        std::str::from_utf8(unsafe { self.bytes()? }).map_err(Error::other)
    }
}

#[repr(C)]
pub struct Network {
    proxy: Text,
    online: bool,
    apple: bool,
    shops: bool,
}

#[unsafe(no_mangle)]
extern "C" fn blik_network(session: &Session, out: &mut Network) -> bool {
    attempt(|| session.network()).is_some_and(|net| {
        *out = Network {
            proxy: Text::new(net.proxy.as_bytes()), online: net.online, apple: net.apple, shops: net.shops,
        };
        true
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_set_network(session: &mut Session, net: Network) -> bool {
    attempt(|| {
        let proxy = unsafe { net.proxy.utf8()? };
        session.set_network(super::Network { proxy, online: net.online, apple: net.apple, shops: net.shops })
    }).is_some()
}

fn string_result(call: impl FnOnce() -> Result<String>) -> *mut c_char {
    attempt(|| CString::new(call()?).map_err(Error::other)).map_or(null_mut(), CString::into_raw)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_look(session: &Session, patch: Text, year: i32, day: i32) -> *mut c_char {
    string_result(|| session.look(unsafe { patch.utf8()? }, year, day))
}

// Предпросмотр не затрагивает сессию и файлы профиля.
#[unsafe(no_mangle)]
unsafe extern "C" fn blik_preview(colors: Text, dark: bool, tint: usize, runs: bool) -> *mut c_char {
    string_result(|| {
        let line: Vec<u32> = serde_json::from_str(unsafe { colors.utf8()? })?;
        if !(1..=5).contains(&line.len()) || tint > 3 {
            return Err(Error::other(crate::i18n::tr("Некорректная палитра")));
        }
        let palette = serde_json::json!({"colors":line});
        Ok(profile::look::scheme(&palette, dark, tint, runs, 100).to_string())
    })
}

#[unsafe(no_mangle)]
extern "C" fn blik_scene(index: i32) -> Text {
    Text::new(super::seasons::scene(index))
}

#[unsafe(no_mangle)]
extern "C" fn blik_profile_dir(session: &Session) -> Text {
    Text::new(session.profile.as_ref().map_or(&[], |data| data.dir.as_os_str().as_encoded_bytes()))
}

#[unsafe(no_mangle)]
extern "C" fn blik_favorite(session: &Session, row: usize) -> bool {
    session.playlists().first().is_some_and(|list| list.tracks().contains(&row))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_https_proxy(session: &Session, host: Text) -> *mut c_char {
    string_result(|| {
        let proxy = session.network()?.proxy_for("https", unsafe { host.utf8()? })?;
        Ok(serde_json::to_string(&proxy)?)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_discord_search(session: &Session, artist: Text, title: Text) -> *mut c_char {
    string_result(|| {
        let query = session.network()?.discord_search(unsafe { artist.utf8()? }, unsafe { title.utf8()? })?;
        Ok(serde_json::to_string(&query)?)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_discord_cover(artist: Text, title: Text, album: Text, data: Text) -> *mut c_char {
    string_result(|| unsafe {
        super::catalog::discord_cover(artist.utf8()?, title.utf8()?, album.utf8()?, data.bytes()?)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_catalog_search(session: &Session, artist: Text, title: Text, shop: bool) -> *mut c_char {
    string_result(|| {
        let requests = session.catalog_requests(unsafe { artist.utf8()? }, unsafe { title.utf8()? }, shop)?;
        Ok(serde_json::to_string(&requests)?)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_catalog_results(
    session: &Session, artist: Text, title: Text, shop: bool, apple: Text, deezer: Text,
) -> *mut c_char {
    string_result(|| unsafe {
        session.network()?.results(artist.utf8()?, title.utf8()?, shop, apple.bytes()?, deezer.bytes()?)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_catalog_detail(session: &Session, album: u64, image: Text) -> *mut c_char {
    string_result(|| {
        let net = session.network()?;
        let request = if album > 0 { net.album(album)? } else { net.image(unsafe { image.utf8()? })? };
        Ok(serde_json::to_string(&request)?)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_album_year(data: Text) -> *mut c_char {
    string_result(|| Ok(super::catalog::album_year(unsafe { data.bytes()? }).unwrap_or_default()))
}

#[unsafe(no_mangle)]
extern "C" fn blik_editor(session: &Session, row: usize) -> *mut c_char {
    string_result(|| {
        let t = session.library().get(row).ok_or_else(|| Error::other(crate::i18n::tr("Трек недоступен")))?;
        Ok(serde_json::to_string(&t.editor()?)?)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_name_by_tags(artist: Text, title: Text) -> *mut c_char {
    string_result(|| Ok(super::name_by_tags(unsafe { artist.utf8()? }, unsafe { title.utf8()? })))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_prepare_cover(data: Text, len: &mut usize) -> *mut u8 {
    attempt(|| {
        let raw = unsafe { data.bytes()? };
        pereliv_engine::cover::shrink(raw, pereliv_engine::cover::SIDE).map_err(Error::other)
    }).map_or(null_mut(), |bytes| unsafe { give_bytes(bytes, len) })
}

#[unsafe(no_mangle)]
extern "C" fn blik_pause_sweep(session: &mut Session) -> bool {
    let running = session.sweep.is_some();
    if running { session.stop_sweep(); }
    running
}

// Снимок и поля принадлежат окну. Сессия остаётся доступной во время проверки записи.
#[unsafe(no_mangle)]
unsafe extern "C" fn blik_write_track(snapshot: Text, fields: Text, cover: Text) -> *mut Changes {
    attempt(|| {
        let editor: Editor = serde_json::from_slice(unsafe { snapshot.bytes()? })?;
        let [title, artist, album, year, genre, stem]: [String; 6] = serde_json::from_slice(unsafe { fields.bytes()? })?;
        let jpeg = if cover.data.is_null() { None } else { Some(unsafe { cover.bytes()? }.to_vec()) };
        editor.save([&title, &artist, &album, &year, &genre], jpeg, &stem)
    }).map_or(null_mut(), |changes| Box::into_raw(Box::new(changes)))
}

#[unsafe(no_mangle)]
extern "C" fn blik_rename_plan(session: &Session, len: &mut usize) -> *mut Vec<Rename> {
    attempt(|| Ok::<_, Error>(Rename::candidates(session.library()))).map_or(null_mut(), |rows| {
        *len = rows.len();
        Box::into_raw(Box::new(rows))
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_free_plan(plan: *mut Vec<Rename>) {
    if !plan.is_null() { drop(unsafe { Box::from_raw(plan) }); }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_check_plan(plan: &mut Vec<Rename>, selected: *mut u8, len: usize) -> bool {
    attempt(|| {
        if len != plan.len() || selected.is_null() { return Err(Error::other(crate::i18n::tr("Нет списка файлов"))); }
        Rename::check(plan);
        for (flag, row) in unsafe { std::slice::from_raw_parts_mut(selected, len) }.iter_mut().zip(plan) {
            *flag = if row.blocked.is_some() { 2 } else { 1 };
        }
        Ok(())
    }).is_some()
}

#[repr(C)]
struct FileName { path: Text, stem: Text, error: Text }

#[unsafe(no_mangle)]
extern "C" fn blik_plan_row(plan: &Vec<Rename>, index: usize) -> FileName {
    let empty = || Text::new(&[]);
    let Some(row) = plan.get(index) else { return FileName { path: empty(), stem: empty(), error: empty() } };
    FileName {
        path: Text::new(row.from.as_os_str().as_encoded_bytes()),
        stem: Text::new(row.stem.as_bytes()),
        error: Text::new(row.blocked.as_deref().unwrap_or("").as_bytes()),
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_rename(plan: &mut Vec<Rename>, selected: Text) -> *mut Changes {
    attempt(|| {
        let flags = unsafe { selected.bytes()? };
        if flags.len() != plan.len() { return Err(Error::other(crate::i18n::tr("Изменился список файлов"))); }
        let rows = std::mem::take(plan).into_iter().zip(flags)
            .filter_map(|(row, &on)| (on == 1).then_some(row));
        Ok(Rename::apply(rows))
    }).map_or(null_mut(), |changes| Box::into_raw(Box::new(changes)))
}

#[unsafe(no_mangle)]
extern "C" fn blik_file_stamp(session: &Session, row: usize) -> *mut c_char {
    string_result(|| {
        let t = session.library().get(row).ok_or_else(|| Error::other(crate::i18n::tr("Трек недоступен")))?;
        Ok(serde_json::to_string(&(&t.path, t.stamp))?)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_remove_file(snapshot: Text, permanently: bool) -> *mut Changes {
    attempt(|| {
        let (path, stamp): (std::path::PathBuf, _) = serde_json::from_slice(unsafe { snapshot.bytes()? })?;
        Changes::remove(&path, stamp, permanently)
    }).map_or(null_mut(), |changes| Box::into_raw(Box::new(changes)))
}

#[repr(C)]
pub struct Row {
    title: Text,
    artist: Text,
    album: Text,
    album_artist: Text,
    genre: Text,
    path: Text,
    cover_key: u64,
    cover: bool,
    cover_path: Text,
    embedded: bool,
    seconds: i32,
}

const OPENING: [&str; 3] = ["left", "maximized", "normal"];

#[repr(C)]
#[derive(Default, Debug, PartialEq, Copy, Clone)]
struct Window {
    width: i32,
    height: i32,
    opening: i32,
    maximized: bool,
}

impl Window {
    fn load(dir: &Path) -> Result<Self> {
        let look = profile::read(dir, "look.json", serde_json::json!({}))?;
        let mut size = Self {
            opening: OPENING.iter().position(|&mode| look["opening"] == mode).unwrap_or(0) as i32,
            maximized: look["maximized"] == true,
            ..Self::default()
        };
        if let (Some(w), Some(h)) = (look["width"].as_f64(), look["height"].as_f64())
            && (240.0..=20000.0).contains(&w) && (150.0..=20000.0).contains(&h) {
            size.width = w.round() as i32;
            size.height = h.round() as i32;
        }
        Ok(size)
    }

    fn save(self, dir: &Path) -> Result<()> {
        let mode = OPENING.get(self.opening as usize).ok_or_else(|| Error::other(crate::i18n::tr("Неизвестный режим окна")))?;
        // Темы могли измениться с момента запуска.
        let mut look = profile::read(dir, "look.json", serde_json::json!({}))?;
        if (240..=20000).contains(&self.width) && (150..=20000).contains(&self.height) {
            look["width"] = self.width.into();
            look["height"] = self.height.into();
        }
        look["opening"] = (*mode).into();
        look["maximized"] = self.maximized.into();
        profile::save(dir, "look.json", &look)
    }
}

#[unsafe(no_mangle)]
extern "C" fn blik_save_window(session: &Session, size: Window) -> bool {
    attempt(|| {
        let data = session.profile.as_ref().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?;
        size.save(&data.dir)
    }).is_some()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_open(
    music: *const c_char, system: *const c_char, beside: *const c_char, resume: &mut bool,
    year: i32, day: i32,
    ready: extern "C" fn(*mut c_void, Window, bool, profile::Layout, Text), context: *mut c_void,
) -> *mut Session {
    attempt(|| -> Result<_> {
        let path = |p| unsafe { path_from(p) }.ok_or_else(|| Error::other(crate::i18n::tr("Не задана папка плеера")));
        let mut issue = None;
        let (mut session, warning) = Session::open_desktop_with(path(music)?, path(system)?, path(beside)?, |data| {
            let size = Window::load(&data.dir).unwrap_or_else(|error| {
                issue = Some(crate::i18n::read_window(&error));
                Window::default()
            });
            // При пустой библиотеке списки могут так и не появиться. Размер окна уже сохраняется при выходе.
            let first = size.width == 0 && data.state.as_object().is_some_and(|s| s.is_empty())
                && !data.dir.join("lists.json").is_file();
            // Первый кадр уже с выбранной темой, до обхода папки музыки.
            let look = profile::look::appearance(&data.dir, &serde_json::json!({}), year, day)
                .map(|v| v.to_string()).unwrap_or_else(|error| {
                    issue.get_or_insert_with(|| crate::i18n::read_theme(&error));
                    String::new()
                });
            ready(context, size, first, data.layout(), Text::new(look.as_bytes()));
        })?;
        if let Some(message) = issue { session.issues.push(message.into()); }
        session.set_volume(linear(blik_slider(&session)));
        *resume = session.profile.as_ref().is_some_and(|p| p.resume);
        if let Some(message) = warning { session.issues.push(message.into()); }
        Ok(Box::into_raw(Box::new(session)))
    }).unwrap_or(null_mut())
}

// Шкала 0.1.1 — 40 дБ с отдельным нулём. Новый стенд запускается без звука.
fn linear(slider: f64) -> f32 {
    if slider == 0. { 0. } else { 10_f32.powf((slider as f32 - 1.) * 2.) }
}

#[unsafe(no_mangle)]
extern "C" fn blik_slider(session: &Session) -> f64 {
    session.profile.as_ref().and_then(|p| p.state["slider"].as_f64()).unwrap_or_default().clamp(0., 1.)
}

#[unsafe(no_mangle)]
extern "C" fn blik_set_slider(session: &mut Session, value: f64) -> bool {
    attempt(|| {
        if !value.is_finite() { return Err(Error::other(crate::i18n::tr("Недопустимая громкость"))); }
        let value = value.clamp(0., 1.);
        if value == blik_slider(session) { return Ok(()); }
        let data = session.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?;
        // Пока папка музыки недоступна, очередь и позиция есть только в профиле.
        if session.tracks.is_empty() {
            data.preferences([("slider", value.into())])?;
            session.set_volume(linear(value));
            return Ok(());
        }
        data.state["slider"] = value.into();
        session.set_volume(linear(value));
        // Серия команд громкости попадёт в одну запись при ближайшем опросе.
        // На паузе таймер не работает.
        session.pending_save = true;
        if session.playing { Ok(()) } else { session.save() }
    }).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn blik_issue_count(session: &Session) -> usize {
    session.issues.len()
}

#[unsafe(no_mangle)]
extern "C" fn blik_issue_list(session: &Session) -> *mut c_char {
    string_result(|| Ok(serde_json::to_string(&session.read_errors())?))
}

#[unsafe(no_mangle)]
extern "C" fn blik_issues(session: &Session) -> *mut c_char {
    if session.issues.is_empty() { return null_mut(); }
    attempt(|| CString::new(session.read_errors().join("\n").replace('\0', " ")))
        .map_or(null_mut(), CString::into_raw)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_portable(beside: *const c_char, on: bool) -> bool {
    attempt(|| {
        let dir = unsafe { path_from(beside) }.ok_or_else(|| Error::other(crate::i18n::tr("Не задана папка плеера")))?;
        Session::set_portable(dir, on)
    }).is_some()
}

unsafe fn file_paths<'a>(paths: *const *const c_char, count: usize) -> Result<Vec<&'a Path>> {
    if paths.is_null() || count == 0 { return Err(Error::other(crate::i18n::tr("Не выбраны файлы"))); }
    let paths = unsafe { std::slice::from_raw_parts(paths, count) };
    paths.iter().map(|&p| {
        unsafe { path_from(p) }.filter(|p| p.is_absolute() && p.to_str().is_some())
            .ok_or_else(|| Error::other(crate::i18n::tr("Нужен полный путь к файлу в UTF-8")))
    }).collect()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_open_files(
    session: &mut Session, paths: *const *const c_char, count: usize, out: &mut Status,
) -> bool {
    attempt(|| {
        let result = unsafe { file_paths(paths, count) }.and_then(|paths| session.open_files(&paths));
        *out = Status::new(session, session.state());
        result
    }).is_some()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_set_layout(session: &mut Session, key: Text, value: i32) -> bool {
    attempt(|| {
        let data = session.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?;
        data.set_layout(unsafe { key.utf8()? }, value)
    }).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn blik_sound(session: &Session) -> super::Sound { session.sound }

#[unsafe(no_mangle)]
extern "C" fn blik_set_sound(session: &mut Session, sound: super::Sound) -> bool {
    attempt(|| session.set_sound(sound)).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn blik_seek_step(session: &Session) -> i32 {
    session.profile.as_ref().and_then(|p| p.state["seekStep"].as_i64()).unwrap_or(5).clamp(1, 30) as i32
}

#[unsafe(no_mangle)]
extern "C" fn blik_set_seek_step(session: &mut Session, seconds: i32) -> bool {
    attempt(|| {
        if !(1..=30).contains(&seconds) { return Err(Error::other(crate::i18n::tr("Шаг перемотки от 1 до 30 секунд"))); }
        if seconds == blik_seek_step(session) { return Ok(()); }
        let data = session.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?;
        data.preferences([("seekStep", seconds.into())])
    }).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn blik_library_summary(session: &Session) -> *mut c_char {
    string_result(|| Ok(session.library_summary()))
}

#[unsafe(no_mangle)]
extern "C" fn blik_erase_now(session: &Session) -> bool { session.erase_now() }

#[unsafe(no_mangle)]
extern "C" fn blik_show_folder(session: &Session) -> bool {
    session.profile.as_ref().is_none_or(|p| p.state["showFolder"] != false)
}

#[unsafe(no_mangle)]
extern "C" fn blik_set_file_options(session: &mut Session, folder: bool, permanent: bool) -> bool {
    attempt(|| {
        if blik_show_folder(session) == folder { return session.set_erase_now(permanent); }
        session.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?
            .preferences([("showFolder", folder.into()), ("eraseNow", permanent.into())])
    }).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn blik_move_dropped(session: &Session) -> bool {
    session.profile.as_ref().is_some_and(|p| p.state["moveDropped"] == true)
}

#[unsafe(no_mangle)]
extern "C" fn blik_set_move_dropped(session: &mut Session, on: bool) -> bool {
    attempt(|| {
        let data = session.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?;
        if data.state["moveDropped"] == on { return Ok(()); }
        data.preferences([("moveDropped", on.into())])
    }).is_some()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_drop_files(
    music: *const c_char, paths: *const *const c_char, count: usize, moving: bool,
) -> *mut Import {
    attempt(|| {
        let music = unsafe { path_from(music) }.ok_or_else(|| Error::other(crate::i18n::tr("Нет папки музыки")))?;
        Import::run(music, &unsafe { file_paths(paths, count) }?, moving)
    }).map_or(null_mut(), |result| Box::into_raw(Box::new(result)))
}

#[repr(C)]
struct CachedRow { before: i32, after: i32 }

unsafe fn refresh_rows(
    session: &mut Session, changes: Changes, rows: *mut CachedRow, count: usize,
    out: &mut Status, refresh: &mut bool,
) -> Result<()> {
    let result = session.refresh_files(changes);
    *out = Status::new(session, session.state());
    let reuse = result?;
    *refresh = reuse.is_some();
    if let Some(reuse) = reuse {
        unsafe { remap_tiles(rows, count, reuse.into_iter().take(session.available)) };
    }
    if session.pending_save { session.save()?; }
    Ok(())
}

#[unsafe(no_mangle)]
extern "C" fn blik_reset_settings(session: &mut Session) -> bool {
    attempt(|| session.reset_settings()).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn blik_journal(session: &mut Session, flags: i32) -> *mut c_char {
    string_result(|| session.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?.journal(flags))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_glyph(name: Text) -> Text {
    macro_rules! glyphs {
        ($($n:literal),*) => {
            match unsafe { name.utf8() }.unwrap_or("") {
                $($n => Text::new(include_bytes!(concat!("../assets/glyphs/", $n, ".svg"))),)*
                _ => Text::new(&[]),
            }
        };
    }
    glyphs!("grid","album","search","play-last","settings","minimize","maximize","restore","close",
        "play","pause","skip-next","skip-previous","shuffle","repeat","repeat-one","heart","heart-full",
        "volume","mute","chevron","expand","arrow-up","arrow-down","back","brush","sparkles","library",
        "hand","globe","download","chat","box","contrast","palette","bucket","gradient","arrow-out",
        "blur","drop","animation","levels","fast-forward","keyboard","folder-open","rename","refresh",
        "trash","line-spacing","file-move","open-full","mouse","receipt","broom","reset","plus-circle",
        "bulb","cloud-up","badge","terminal","globe-search","store","lock","check","update",
        "edit","image","wand","playlist-add","playlist","play-next","add","minus-circle","clock",
        "alert","folder","tune","luggage","snowflake","sun","flower","smile","egg","moon","tie")
}

#[unsafe(no_mangle)]
extern "C" fn blik_notices() -> Text {
    Text { data: super::NOTICES.as_ptr(), len: super::NOTICES.len() }
}

#[unsafe(no_mangle)]
extern "C" fn blik_watch(session: &Session) -> i32 {
    session.watch.as_ref().map_or(-1, std::os::fd::AsRawFd::as_raw_fd)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_watched_file(name: *const c_char) -> bool {
    let Some(path) = (unsafe { path_from(name) }) else { return false };
    if path.as_os_str().as_encoded_bytes().starts_with(b".pereliv-tmp-") { return false; }
    let ext = path.extension().unwrap_or_default().to_string_lossy().to_ascii_lowercase();
    library::supported(&ext) || super::covers::Pictures::supported(&ext) || ext == "wvc"
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_refresh(
    session: &mut Session, reread: bool, rows: *mut CachedRow, count: usize, out: &mut Status, refresh: &mut bool,
) -> bool {
    let changes = Changes { reread, ..Default::default() };
    attempt(|| unsafe { refresh_rows(session, changes, rows, count, out, refresh) }).is_some()
}

unsafe fn remap_tiles(rows: *mut CachedRow, count: usize, order: impl Iterator<Item=Option<usize>>) {
    if count > 0 {
        // В Qt возвращаются только перестановки плиток в кэше окна.
        let rows = unsafe { std::slice::from_raw_parts_mut(rows, count) };
        let mut left = count;
        for (new, old) in order.enumerate() {
            if let Some(old) = old && old >= rows[0].before as usize && old <= rows[count-1].before as usize
                && let Ok(i) = rows.binary_search_by_key(&(old as i32), |r| r.before) {
                rows[i].after = new as i32;
                left -= 1;
                if left == 0 { break; }
            }
        }
    }
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_search(session: &Session, query: Text, context: *mut c_void,
                                  ready: extern "C" fn(*mut c_void, *const i32, usize)) -> bool {
    attempt(|| {
        let ids = session.search(unsafe { query.utf8()? });
        ready(context, ids.as_ptr(), ids.len());
        Ok::<_, Error>(())
    }).is_some()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_play_found(session: &mut Session, id: usize, ids: *const i32, count: usize, out: &mut Status) -> bool {
    attempt(|| {
        let rows = unsafe { std::slice::from_raw_parts(ids, count) };
        let result = session.apply_with_results(Command::Select(id), rows);
        *out = Status::new(session, session.state());
        result
    }).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn blik_sorting(session: &Session, lists: bool, down: &mut bool) -> Text {
    let (by, reverse) = session.sorting(lists);
    *down = reverse;
    Text::new(by.as_bytes())
}

#[unsafe(no_mangle)]
extern "C" fn blik_list_cover(session: &Session, list: usize) -> *mut c_char {
    string_result(|| Ok(session.list_cover(list).map_or_else(String::new, |p| p.to_string_lossy().into_owned())))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_export_collection(session: &Session, len: *mut usize, playlist: Text, destination: Text) -> *mut u8 {
    attempt(|| unsafe { session.export_file(playlist.utf8()?, destination.utf8()?) }).map_or(null_mut(), |bytes| unsafe { give_bytes(bytes, len) })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_import_collection(session: &mut Session, data: Text, origin: Text,
        rows: *mut CachedRow, count: usize, refresh: &mut bool) -> *mut c_char {
    string_result(|| {
        let (message, order) = unsafe { session.import_file(data.bytes()?, origin.utf8()?)? };
        *refresh = order.is_some();
        if let Some(order) = order {
            unsafe { remap_tiles(rows, count, order.into_iter().take(session.available).map(Some)) };
        }
        Ok(message)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_collection(session: &mut Session, op: Text, list: i32, row: i32, text: Text,
                                     jpeg: Text, rows: *mut CachedRow, count: usize, refresh: &mut bool) -> bool {
    attempt(|| {
        let order = unsafe { session.collection(op.utf8()?, list, row, text.utf8()?, jpeg.bytes()?)? };
        *refresh = !order.is_empty();
        if *refresh {
            unsafe { remap_tiles(rows, count, order.into_iter().take(session.available).map(Some)) };
        }
        Ok::<_, Error>(())
    }).is_some()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_finish_edit(
    session: &mut Session, changes: *mut Changes, resume: bool, rows: *mut CachedRow, count: usize,
    out: &mut Status, refresh: &mut bool,
) -> bool {
    let ok = attempt(|| -> Result<()> {
        if changes.is_null() { return Ok(()); }
        let mut changes = *unsafe { Box::from_raw(changes) };
        let errors = std::mem::take(&mut changes.errors);
        let moved = changes.moved.len();
        if changes.changed() {
            *refresh = true;
            unsafe { refresh_rows(session, changes, rows, count, out, refresh)?; }
        }
        if !errors.is_empty() {
            if let [only] = errors.as_slice() && moved == 0 { return Err(Error::other(only.clone())); }
            return Err(Error::other(crate::i18n::renamed(moved, errors.len(), errors.join("\n"))));
        }
        Ok(())
    }).is_some();
    if resume && session.sweep.is_none() && (!*refresh || !ok) { session.start_sweep(); }
    ok
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_finish_drop(
    session: &mut Session, import: *mut Import, rows: *mut CachedRow, count: usize,
    out: &mut Status, refresh: &mut bool,
) -> *mut c_char {
    attempt(|| -> Result<_> {
        let Import { mut changes, added, skipped } = *unsafe { Box::from_raw(import) };
        let mut errors = std::mem::take(&mut changes.errors);
        *refresh = added > 0;
        if *refresh {
            unsafe { refresh_rows(session, changes, rows, count, out, refresh)?; }
            errors.extend(session.read_errors());
        }
        let mut message = crate::i18n::added(added);
        if skipped > 0 { message += &crate::i18n::skipped(skipped); }
        if !errors.is_empty() { message += " · "; message += &errors.join("\n"); }
        Ok(CString::new(message)?.into_raw())
    }).unwrap_or(null_mut())
}

#[unsafe(no_mangle)]
extern "C" fn blik_apply(session: &mut Session, action: i32, value: i64, out: &mut Status) -> bool {
    attempt(|| {
        let command = match action {
            0 => Command::Poll,
            1 if session.playing => Command::Pause,
            1 => Command::Play,
            2 => Command::Previous,
            3 => Command::Next,
            4 => Command::Select(value as usize),
            5 => Command::Seek(value),
            6 => Command::Repeat(match value {
                0 => Repeat::Off, 1 => Repeat::All, 2 => Repeat::One,
                _ => return Err(Error::other(crate::i18n::tr("Неизвестный режим повтора"))),
            }),
            7 => Command::ToggleShuffle,
            8 if session.id.is_none() && session.position_ms == 0 => Command::Poll,
            8 => Command::Stop,
            9 if session.playing => Command::Pause,
            10 if !session.playing => Command::Play,
            9 | 10 => Command::Poll,
            11 => Command::MediaNext,
            12 => Command::MediaPrevious,
            13 => Command::PlayNext(value as usize),
            14 => Command::AddToEnd(value as usize),
            15 => Command::Remove(value as usize),
            16 => Command::ShuffleUpcoming,
            17 => Command::Nudge(value),
            18 if value == -1 => Command::UseLibrary,
            18 if value >= 0 => Command::UseList(value as usize),
            _ => return Err(Error::other(crate::i18n::tr("Неизвестная команда плеера"))),
        };
        // Даже при ошибке записи состояние воспроизведения могло измениться.
        let result = session.apply(command);
        let state = result.as_ref().copied().unwrap_or_else(|_| session.state());
        *out = Status::new(session, state);
        result.map(|_| ())
    }).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn blik_list_name(session: &Session, list: usize) -> Text {
    Text::new(session.playlists().get(list).map_or(&[], |p| p.name.as_bytes()))
}

fn order(session: &Session, list: i32) -> Result<&[usize]> {
    if list == -1 { Ok(session.queue()) } else { session.list(list as usize) }
}

#[unsafe(no_mangle)]
extern "C" fn blik_cursor(session: &Session) -> usize { session.queue.cursor() }

#[unsafe(no_mangle)]
extern "C" fn blik_has_current(session: &Session) -> bool {
    !session.queue().is_empty() && (session.queue.current() < session.playable || session.id.is_some())
}

#[unsafe(no_mangle)]
extern "C" fn blik_can_advance(session: &Session) -> bool {
    !session.queue().is_empty() && session.queue.following(true, 0).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn blik_total_seconds(session: &Session, list: i32, skip: usize) -> i64 {
    let tracks = order(session, list).unwrap_or_default();
    tracks.iter().skip(skip).filter_map(|&id| session.tracks.get(id))
        .map(|track| track.duration_ms.max(0)).sum::<i64>() / 1000
}

#[unsafe(no_mangle)]
extern "C" fn blik_order(session: &Session, list: i32, len: &mut usize) -> *const usize {
    let rows = order(session, list).unwrap_or_default();
    *len = rows.len();
    rows.as_ptr()
}

#[unsafe(no_mangle)]
extern "C" fn blik_row_action(session: &mut Session, list: i32, from: i32, to: i32,
                             first: usize, last: usize, out: &mut Status) -> bool {
    attempt(|| {
        let from = from as usize;
        let command = order(session, list).and_then(|rows| {
            if rows.get(from) != Some(&first) || (to != -1 && rows.get(to as usize) != Some(&last)) {
                return Err(Error::other(crate::i18n::tr("Порядок треков изменился")));
            }
            Ok(match (list, to) {
                (-1, -1) => Command::PlayQueued(from),
                (-1, _) => Command::Move { from, to: to as usize },
                (_, -1) => Command::PlayList { list: list as usize, at: from },
                _ => Command::MoveInList { list: list as usize, from, to: to as usize },
            })
        });
        let result = command.and_then(|cmd| session.apply(cmd));
        *out = Status::new(session, result.as_ref().copied().unwrap_or_else(|_| session.state()));
        result.map(|_| ())
    }).is_some()
}

#[unsafe(no_mangle)]
extern "C" fn blik_track(session: &Session, row: usize, out: &mut Row) -> bool {
    let Some(t) = session.tracks.get(row) else { return false };
    let art = t.artwork();
    let (album_artist, genre) = t.album_artist_genre.as_deref()
        .map_or(("", ""), |(a, g)| (a.as_str(), g.as_str()));
    // В ключе лежат название, исполнитель и альбом. Не держим вторую копию альбома.
    let album = t.album().as_bytes();
    *out = Row {
        title: Text::new(t.title.as_bytes()), artist: Text::new(t.artist.as_bytes()),
        album: Text::new(album), album_artist: Text::new(album_artist.as_bytes()),
        genre: Text::new(genre.as_bytes()), path: Text::new(t.path.as_os_str().as_encoded_bytes()),
        cover_key: if row == session.queue.current() { art.as_ref().map_or(0, super::Cover::key) } else { 0 },
        cover: art.is_some(),
        cover_path: Text::new(art.as_ref().map_or(&[], |a| a.path.as_os_str().as_encoded_bytes())),
        embedded: art.is_some_and(|a| a.embedded),
        seconds: (t.duration_ms / 1000) as i32,
    };
    true
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_thumbnail(
    session: &Session, row: usize, cache: *const c_char, side: u32, len: &mut usize,
    scale: extern "C" fn(Text, u32, *mut c_void) -> Text, context: *mut c_void,
) -> *mut u8 {
    *len = 0;
    attempt(|| {
        let cache = unsafe { path_from(cache) }.ok_or_else(|| Error::other(crate::i18n::tr("Не задана папка кэша")))?;
        let cover = session.tracks.get(row).and_then(|t| t.artwork())
            .ok_or_else(|| Error::other(crate::i18n::tr("Нет обложки")))?;
        cover.thumbnail_with(cache, side, |bytes| {
            if bytes.starts_with(&[0xff, 0xd8]) {
                // Qt владеет результатом до возврата из blik_thumbnail.
                let scaled = scale(Text::new(bytes), side, context);
                if scaled.len != 0 { return Ok(unsafe { scaled.bytes()? }.to_vec()); }
            }
            pereliv_engine::cover::shrink(bytes, side).map_err(Error::other)
        })
    }).map_or(null_mut(), |bytes| unsafe { give_bytes(bytes, len) })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_close(session: *mut Session) -> bool {
    attempt(|| {
        let mut session = unsafe { Box::from_raw(session) };
        if session.playing || session.pending_save {
            if session.playing { session.poll()?; }
            session.save()?;
        }
        Ok::<_, Error>(())
    }).is_some()
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn desktop_rename_reports_conflicts_without_overwriting() -> Result<()> {
    use std::{env, fs, path::PathBuf};
    let _device = crate::tests::fake_device()?;
    let dir = env::temp_dir().join("desktop-rename");
    let music = dir.join("Music");
    fs::create_dir_all(&music)?;
    fs::write(dir.join("state.json"), r#"{"writeGain":false,"slider":0,"netOn":false}"#)?;
    let source = PathBuf::from(env::var_os("PERELIV_TEST_TRACKS").unwrap()).join("00.flac");
    let path = music.join("a.flac");
    fs::copy(&source, &path)?;
    let (mut session, _) = Session::open_desktop(&music, &dir, &dir)?;
    let mut len = 0;
    let plan = blik_rename_plan(&session, &mut len);
    assert!(!plan.is_null() && len == 1);
    let mut plan = unsafe { Box::from_raw(plan) };
    let mut flag = 0;
    assert!(unsafe { blik_check_plan(&mut plan, &mut flag, 1) });
    assert_eq!(flag, 1);
    let taken = music.join(format!("{}.flac", plan[0].stem));
    fs::write(&taken, "занято")?;
    let mut state = Status::default();
    let mut refresh = false;
    let changes = unsafe { blik_rename(&mut plan, Text::new(&[flag])) };
    assert!(!changes.is_null());
    assert!(!unsafe { blik_finish_edit(&mut session, changes, false, null_mut(), 0, &mut state, &mut refresh) });
    assert!(!refresh);
    assert_eq!(fs::read(path)?, fs::read(source)?);
    assert_eq!(fs::read_to_string(taken)?, "занято");
    drop(session);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn sound_settings_preserve_queue_and_rollback_on_failure() -> Result<()> {
    use std::{env, fs, os::unix::fs::MetadataExt};
    let _device = crate::tests::fake_device()?;
    let dir = env::temp_dir().join("desktop-sound");
    let music = dir.join("Music");
    fs::create_dir_all(&music)?;
    let open = || Session::open_desktop(&music, &dir, &dir).map(|p| p.0);
    let path = dir.join("state.json");
    fs::write(&path, r#"{"slider":0,"other":[42],"blend":0.3,"backAfter":20}"#)?;
    let mut s = open()?;
    let old = blik_sound(&s);
    assert_eq!(old, super::Sound { blend_ms: 300, back_ms: 10000, leveling: true, write_gain: true, direct: false });
    assert!(s.queue().is_empty());
    let direct = super::Sound { direct: true, ..old };
    assert!(blik_set_sound(&mut s, direct));
    drop(s);
    let mut s = open()?;
    assert_eq!(blik_sound(&s), direct);
    assert!(!s.sound.normalizes());
    assert!(blik_set_sound(&mut s, old));
    assert!(s.sound.normalizes());
    let sound = super::Sound { blend_ms: 12000, back_ms: 2000, leveling: false, write_gain: false, direct: false };
    assert!(blik_set_sound(&mut s, sound));
    let inode = fs::metadata(&path)?.ino();
    assert!(blik_set_sound(&mut s, sound));
    assert!(!blik_set_sound(&mut s, super::Sound { blend_ms: 12001, ..sound }));
    assert_eq!(fs::metadata(&path)?.ino(), inode);
    drop(s);
    let samples = std::path::PathBuf::from(env::var_os("PERELIV_TEST_TRACKS").unwrap());
    for name in ["00.flac", "01.flac"] { fs::copy(samples.join(name), music.join(name))?; }
    let mut s = open()?;
    assert_eq!(blik_sound(&s), sound);
    s.apply(Command::MediaNext)?;
    s.apply(Command::Seek(2001))?;
    assert_eq!(s.apply(Command::MediaPrevious)?.index, 1);
    let paused = s.apply(Command::Seek(4000))?;
    let decks = (s.id, s.next, s.queue.revision);
    let saved = dir.join("saved");
    fs::rename(&path, &saved)?;
    fs::create_dir(&path)?;
    assert!(!blik_set_sound(&mut s, old));
    assert_eq!(blik_sound(&s), sound);
    assert_eq!(super::Sound::read(s.profile.as_ref()), sound);
    fs::remove_dir(&path)?;
    fs::rename(&saved, &path)?;
    s.pending_save = true;
    assert_eq!(s.apply(Command::BackAfter(0))?, paused);
    assert!(s.pending_save);
    assert_eq!(s.apply(Command::Poll)?, paused);
    assert!(!s.pending_save);
    assert_eq!(decks, (s.id, s.next, s.queue.revision));
    assert_eq!(s.apply(Command::MediaPrevious)?.index, 0);
    let data: serde_json::Value = serde_json::from_slice(&fs::read(path)?)?;
    assert_eq!(data["other"][0], 42);
    assert_eq!(data["backAfter"], 0.);
    drop(s);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужна изолированная тестовая ALSA"]
fn volume_while_music_is_missing_preserves_the_saved_queue() -> Result<()> {
    use serde_json::json;
    use std::{env, fs};
    let _device = crate::tests::fake_device()?;
    let dir = env::temp_dir().join(format!("missing-music-{}", fastrand::u64(..)));
    let music = dir.join("Music");
    let [a, b] = ["a.wav", "b.wav"].map(|name| music.join(name));
    fs::create_dir(&dir)?;
    profile::save(&dir, "state.json", &json!({"slider":0.2,"leveling":false,"writeGain":false,
        "path":b,"seconds":1.25,"source":"Очередь","queueSlot":0,"heard":[a]}))?;
    profile::save(&dir, "queue-0.json", &json!({"manual":[b,a],"shuffled":[]}))?;
    let open = || Session::open_desktop(&music, &dir, &dir).map(|p| p.0);
    let mut s = open()?;
    assert!(s.queue().is_empty());
    assert!(blik_set_slider(&mut s, 0.));
    drop(s);
    let mut s = open()?;
    assert_eq!(blik_slider(&s), 0.);
    let revision = s.queue.revision;
    fs::create_dir(&music)?;
    for path in [a, b] {
        pereliv_engine::wav::write_wav(&path, 48000, &vec![0.; 192_000]);
    }
    s.refresh()?;
    assert!(s.queue.revision > revision);
    assert_eq!(s.queue(), [1, 0]);
    assert_eq!((s.state().index, s.position_ms), (1, 1250));
    assert_eq!(s.queue.heard().collect::<Vec<_>>(), [0]);
    drop(s);
    fs::remove_dir_all(dir)
}

#[test]
#[ignore = "Нужна изолированная тестовая ALSA"]
fn external_files_survive_offline_seek_but_not_an_explicit_switch_to_library() -> Result<()> {
    use std::{env, fs};
    let _device = crate::tests::fake_device()?;
    let dir = env::temp_dir().join(format!("external-{}", fastrand::u64(..)));
    let music = dir.join("Music");
    fs::create_dir_all(&music)?;
    let a = music.join("a.wav");
    let x = dir.join("x.wav");
    let y = dir.join("y.wav");
    for path in [&a, &x, &y] {
        pereliv_engine::wav::write_wav(path, 48000, &vec![0.; 192_000]);
    }
    profile::save(&dir, "state.json", &serde_json::json!({"leveling":false,"writeGain":false}))?;
    let open = || Session::open_desktop(&music, &dir, &dir).map(|p| p.0);
    let mut s = open()?;
    s.open_files(&[&x, &y])?;
    s.apply(Command::Pause)?;
    drop(s);
    fs::rename(&y, dir.join("offline"))?;
    let mut s = open()?;
    s.apply(Command::Seek(1212))?;
    fs::rename(dir.join("offline"), &y)?;
    s.refresh()?;
    assert_eq!(s.queue(), [0, 1, 2]);
    assert_eq!(s.tracks[2].duration_ms, 2000);
    s.apply(Command::Poll)?;
    drop(s);
    let mut s = open()?;
    assert_eq!(s.queue(), [0, 1, 2]);
    assert_eq!(s.tracks[2].path, y);
    assert_eq!((s.state().index, s.position_ms), (1, 1212));
    s.apply(Command::Select(0))?;
    s.apply(Command::Pause)?;
    let revision = s.queue.revision;
    fs::rename(&a, dir.join("removed"))?;
    s.refresh_files(Changes { removed: Some(a), ..Default::default() })?;
    assert!(s.queue.revision > revision);
    assert!(!blik_has_current(&s) && !blik_can_advance(&s));
    assert!(s.queue().is_empty() && s.tracks().is_empty());
    assert!(!s.apply(Command::Poll)?.playing);
    assert!(x.is_file() && y.is_file());
    drop(s);
    fs::remove_dir_all(dir)
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn external_files_keep_queue_and_shuffle_order() -> Result<()> {
    use std::{env, fs, path::PathBuf};
    let _device = crate::tests::fake_device()?;
    let dir = env::temp_dir().join("desktop-files");
    let music = dir.join("Music");
    fs::create_dir(&dir)?;
    let samples = PathBuf::from(env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let a = samples.join("00.flac");
    let b = samples.join("01.flac");
    let c = samples.join("02.flac");
    fs::write(dir.join("state.json"), serde_json::json!({
        "writeGain":false, "slider":0, "playing":true, "path":a
    }).to_string())?;
    let open = || Session::open_desktop(&music, &dir, &dir).map(|p| p.0);
    let mut player = open()?;
    assert!(player.queue().is_empty());
    assert!(player.open_files(&[&dir, &a, &b, &a]).is_err());
    assert!(player.playing && player.library().is_empty());
    assert_eq!(player.queue(), [0, 1]);
    assert_eq!(player.next.unwrap().1, 1);
    drop(player);
    let mut player = open()?;
    assert_eq!(player.queue(), [0, 1]);
    player.apply(Command::Play)?;
    let id = player.id;
    assert!(player.open_files(&[&dir]).is_err());
    assert_eq!(player.id, id);
    player.apply(Command::ToggleShuffle)?;
    player.open_files(&[&c, &b, &c])?;
    assert_eq!(player.queue(), [0, 2, 1]);
    assert_eq!(player.queue.plain(), [0, 2, 1]);
    assert_eq!(player.tracks.len(), 3);
    player.apply(Command::Pause)?;
    player.apply(Command::Seek(9876))?;
    drop(player);
    fs::create_dir(&music)?;
    fs::copy(&a, music.join("копия.flac"))?;
    let mut player = open()?;
    assert_eq!(player.available, 1);
    assert_eq!(player.position_ms, 9876);
    assert!(!player.playing && player.queue.shuffled());
    player.apply(Command::ToggleShuffle)?;
    let paths = player.queue().iter().map(|&i| &player.tracks[i].path).collect::<Vec<_>>();
    assert_eq!(paths, [&a, &c, &b]);
    player.open_files(&[&music.join("копия.flac")])?;
    assert_eq!(player.state().index, 0);
    assert_eq!(player.next.unwrap().1, *player.queue().last().unwrap());
    drop(player);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn moving_playing_file_relinks_queue_and_favorites() -> Result<()> {
    use std::{env, fs, path::PathBuf};
    let _device = crate::tests::fake_device()?;
    let dir = env::temp_dir().join("drop-playing");
    fs::create_dir(&dir)?;
    let music = dir.join("Music");
    let source = dir.join("трек.flac");
    let dest = music.join("трек.flac");
    let samples = PathBuf::from(env::var_os("PERELIV_TEST_TRACKS").unwrap());
    fs::copy(samples.join("01.flac"), &source)?;
    let next = samples.join("02.flac");
    fs::write(dir.join("state.json"), r#"{"writeGain":false,"slider":0,"other":42}"#)?;
    fs::write(dir.join("lists.json"), serde_json::json!({"favorites":[source]}).to_string())?;
    let open = || Session::open_desktop(&music, &dir, &dir).map(|p| p.0);
    let mut player = open()?;
    assert!(!blik_move_dropped(&player));
    assert!(blik_set_move_dropped(&mut player, true));
    player.open_files(&[&source, &next])?;
    let id = player.id;
    let transfer = Import::run(&music, &[&source], true)?;
    player.refresh_files(transfer.changes)?;
    assert!(player.playing && player.id == id && player.next.unwrap().1 == 1);
    assert_eq!(player.library()[0].path, dest);
    assert_eq!(player.queue(), [0, 1]);
    player.apply(Command::Pause)?;
    player.apply(Command::Seek(9876))?;
    drop(player);
    let player = open()?;
    assert!(blik_move_dropped(&player));
    assert_eq!(player.profile.as_ref().unwrap().state["other"], 42);
    assert_eq!(player.list(0)?, [0]);
    assert_eq!(player.queue(), [0, 1]);
    assert_eq!(player.tracks[1].path, next);
    assert_eq!(player.tracks[player.state().index].path, dest);
    assert_eq!(player.position_ms, 9876);
    drop(player);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
fn desktop_window_preserves_themes_and_normal_size() -> Result<()> {
    use std::{env, fs};
    let dir = env::temp_dir().join(format!("window-{:x}", fastrand::u64(..)));
    fs::create_dir(&dir)?;
    let path = dir.join("look.json");
    assert_eq!(Window::load(&dir)?, Window::default());
    fs::write(&path, r#"{"width":910.6,"height":620.0,"opening":"normal","maximized":true}"#)?;
    let mut window = Window::load(&dir)?;
    assert_eq!(window, Window { width: 911, height: 620, opening: 2, maximized: true });
    fs::write(&path, r#"{"width":800,"height":600,"themes":[{"name":"Моя"}],"other":55}"#)?;
    window.width = 0;
    window.opening = 1;
    window.save(&dir)?;
    let look: serde_json::Value = serde_json::from_slice(&fs::read(&path)?)?;
    assert_eq!(look["themes"][0]["name"], "Моя");
    assert_eq!(look["other"], 55);
    assert_eq!(look["opening"], "maximized");
    assert_eq!(Window::load(&dir)?, Window { width: 800, height: 600, ..window });
    fs::write(&path, r#"{"width":99999,"height":500,"opening":42}"#)?;
    assert_eq!(Window::load(&dir)?, Window::default());
    fs::write(&path, "broken")?;
    assert!(window.save(&dir).is_err());
    assert_eq!(fs::read_to_string(path)?, "broken");
    fs::remove_dir_all(dir)
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn desktop_restores_only_the_saved_track() -> Result<()> {
    use std::{env, fs, path::PathBuf};
    let _device = crate::tests::fake_device()?;
    let root = env::temp_dir().join(format!("desktop-{:x}", fastrand::u64(..)));
    fs::create_dir(&root)?;
    let system = root.join("system");
    fs::create_dir(&system)?;
    let dir = CString::new(system.as_os_str().as_encoded_bytes())?;
    let beside = CString::new(root.as_os_str().as_encoded_bytes())?;
    let folder = PathBuf::from(env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let music = CString::new(folder.as_os_str().as_encoded_bytes())?;
    let open = |expected| {
        let mut resume = false;
        extern "C" fn ready(ctx: *mut c_void, _: Window, _: bool, _: profile::Layout, look: Text) {
            let bytes = unsafe { look.bytes() }.unwrap_or_default();
            unsafe { &mut *ctx.cast::<Vec<u8>>() }.extend_from_slice(bytes);
        }
        let mut initial = Vec::<u8>::new();
        let session = unsafe { blik_open(music.as_ptr(), dir.as_ptr(), beside.as_ptr(), &mut resume,
            2026, 350, ready, std::ptr::from_mut(&mut initial).cast()) };
        let theme: serde_json::Value = serde_json::from_slice(&initial).unwrap();
        assert_eq!(theme["active"]["name"], "Vice");
        assert!(!session.is_null());
        assert_eq!(resume, expected);
        session
    };
    fs::write(system.join("look.json"), r#"{"palette":{"name":"Vice"}}"#)?;
    fs::write(system.join("state.json"), r#"{"playing":true,"path":"/missing","writeGain":false}"#)?;
    let first = open(false);
    let mut state = Status::default();
    let player = unsafe { &mut *first };
    assert!(blik_apply(player, 4, 2, &mut state));
    assert!(state.playing && state.index == 2 && state.count == player.library().len());
    assert!(unsafe { blik_close(first) });
    let second = open(true);
    let player = unsafe { &mut *second };
    assert!(blik_apply(player, 5, 12345, &mut state));
    assert!(!blik_apply(player, 4, -1, &mut state));
    assert!(!state.playing && state.position == 12345 && state.index == 2);
    assert_eq!(blik_seek_step(player), 5);
    assert!(!blik_set_seek_step(player, 0) && !blik_set_seek_step(player, 31));
    assert!(blik_set_seek_step(player, 6));
    assert!(unsafe { blik_close(second) });
    let path = system.join("state.json");
    let mut saved: serde_json::Value = serde_json::from_slice(&fs::read(&path)?)?;
    assert_eq!(saved["playing"], false);
    for value in [serde_json::Value::Null, "false".into(), 1.into(), false.into()] {
        if value.is_null() {
            saved.as_object_mut().unwrap().remove("playing");
        } else {
            saved["playing"] = value;
        }
        fs::write(&path, serde_json::to_vec(&saved)?)?;
        let restored = open(false);
        assert_eq!(unsafe { &*restored }.state().position_ms, 12345);
        assert!(unsafe { blik_close(restored) });
    }
    let third = open(false);
    let player = unsafe { &mut *third };
    assert!(blik_apply(player, 0, 0, &mut state));
    assert_eq!(state.position, 12345);
    assert_eq!(blik_seek_step(player), 6);
    for expected in [6345, 345, 0] {
        assert!(blik_apply(player, 17, -6000, &mut state));
        assert_eq!(state.position, expected);
        assert!(!state.playing);
    }
    assert!(blik_apply(player, 11, 0, &mut state) && state.index == 3 && !state.playing);
    assert!(blik_apply(player, 12, 0, &mut state) && state.index == 2 && !state.playing);
    assert!(blik_apply(player, 6, 2, &mut state) && state.repeat == 2);
    assert!(blik_apply(player, 7, 0, &mut state) && state.shuffled);
    assert!(!blik_set_slider(player, f64::NAN));
    assert_eq!(blik_slider(player), 0.);
    assert_eq!(linear(0.5), 0.1);
    assert!(blik_apply(player, 1, 0, &mut state) && state.playing);
    let saved = fs::read(system.join("state.json"))?;
    assert!(blik_set_slider(player, 0.1) && blik_set_slider(player, 0.2) && blik_set_slider(player, 0.));
    assert!(player.pending_save);
    assert_eq!(fs::read(system.join("state.json"))?, saved);
    assert!(blik_apply(player, 0, 0, &mut state) && !player.pending_save);
    let data: serde_json::Value = serde_json::from_slice(&fs::read(system.join("state.json"))?)?;
    assert_eq!(data["slider"], 0.);
    assert!(blik_apply(player, 8, 0, &mut state));
    assert!(!state.playing && state.position == 0 && player.id.is_none() && player.next.is_none());
    assert!(blik_apply(player, 7, 0, &mut state));
    player.save_playlist("Порядок")?;
    assert!(blik_row_action(player, 1, 2, -1, 2, 0, &mut state));
    assert!(blik_row_action(player, 1, 4, 3, 4, 3, &mut state));
    assert!(!blik_row_action(player, 1, 4, 3, 4, 3, &mut state));
    assert_eq!(player.queue(), player.list(1)?);
    assert!(blik_apply(player, 3, 0, &mut state) && state.index == 4);
    assert!(blik_apply(player, 8, 0, &mut state));
    assert!(blik_apply(player, 10, 0, &mut state));
    player.output_lost = true;
    player.save()?;
    assert!(player.state().playing);
    let read = || -> Result<serde_json::Value> { Ok(serde_json::from_slice(&fs::read(&path)?)?) };
    assert_eq!(read()?["playing"], false);
    player.output_lost = false;
    player.save()?;
    assert_eq!(read()?["playing"], true);
    player.output_lost = true;
    assert!(unsafe { blik_close(third) });
    let fourth = open(false);
    assert!(unsafe { blik_close(fourth) });
    fs::remove_dir_all(root)?;
    Ok(())
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_updates(session: &Session, action: Text, data: Text) -> *mut c_char {
    string_result(|| unsafe { session.updates(action.utf8()?, data.bytes()?) })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_release_redirect(url: Text) -> bool {
    unsafe { url.utf8() }.is_ok_and(super::updates::redirect)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn blik_share_image(
    path: *const c_char, embedded: bool, key: u64, cache: *const c_char, len: &mut usize,
) -> *mut u8 {
    *len = 0;
    attempt(|| {
        let path = unsafe { path_from(path) }.ok_or_else(|| Error::other(crate::i18n::tr("Нет пути обложки")))?;
        let cache = unsafe { path_from(cache) }.ok_or_else(|| Error::other(crate::i18n::tr("Не задана папка кэша")))?;
        super::Cover::reopen(path, embedded, key)?.thumbnail(cache, 512)
    }).map_or(null_mut(), |bytes| unsafe { give_bytes(bytes, len) })
}
