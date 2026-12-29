//! Интерфейс отдельной библиотеки движка для C.
//!
//! Ошибка — отрицательное число или пустой указатель, текст — `pereliv_error()`.
//! Память, выделенную движком, вызывающая сторона освобождает через `pereliv_free_*`.

use crate::i18n::tr;
use std::cell::RefCell;
use std::collections::VecDeque;
use std::ffi::{CStr, CString, c_char};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

use crate::info::{read_cover, read_info};
use crate::loudness::{Measurement, measure};
use crate::mix::Event;
use crate::player::Player;

thread_local! {
    static LAST_ERROR: RefCell<CString> = RefCell::new(CString::default());
}

fn set_error(text: impl ToString) {
    let text = CString::new(text.to_string().replace('\0', " ")).unwrap_or_default();
    LAST_ERROR.with(|e| *e.borrow_mut() = text);
}

/// Паника не должна пройти в окно (там — падение плеера): `None` и текст ошибки.
fn guarded<T>(f: impl FnOnce() -> T) -> Option<T> {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(v) => Some(v),
        Err(payload) => {
            let what = payload
                .downcast_ref::<&str>()
                .map(|s| s.to_string())
                .or_else(|| payload.downcast_ref::<String>().cloned())
                .unwrap_or_default();
            set_error(format!("{}: {what}", tr("сбой в движке")));
            None
        }
    }
}

/// Общая граница C API движка и сессии. При ошибке читать pereliv_error на том же потоке.
pub fn attempt<T, E: ToString>(f: impl FnOnce() -> Result<T, E>) -> Option<T> {
    match guarded(f)? {
        Ok(v) => Some(v),
        Err(e) => {
            set_error(e);
            None
        }
    }
}

/// Коды записи тегов: 0 записано, 1 формат не пишется, 2 защищён, 3 только что менялся, 4 не вышло.
fn tag_code(f: impl FnOnce() -> Result<(), crate::tags::TagError>) -> i32 {
    use crate::tags::TagError;
    match guarded(f) {
        None => 4,
        Some(Ok(())) => 0,
        Some(Err(e)) => {
            let code = match e {
                TagError::Unsupported => 1,
                TagError::ReadOnly => 2,
                TagError::Busy => 3,
                TagError::Failed(_) | TagError::Replaced(_) => 4,
            };
            set_error(e);
            code
        }
    }
}

/// # Safety
/// В len можно записать размер. Получатель вызывает pereliv_free_bytes с той же длиной.
pub unsafe fn give_bytes(bytes: Vec<u8>, len: *mut usize) -> *mut u8 {
    let bytes = bytes.into_boxed_slice();
    unsafe { *len = bytes.len() };
    Box::into_raw(bytes) as *mut u8
}

/// Последняя ошибка этого потока; живёт до следующего вызова.
#[unsafe(no_mangle)]
pub extern "C" fn pereliv_error() -> *const c_char {
    LAST_ERROR.with(|e| e.borrow().as_ptr())
}

/// # Safety
/// Ненулевой указатель должен вести на строку C, действительную всё время заимствования.
pub unsafe fn path_from<'a>(path: *const c_char) -> Option<&'a Path> {
    if path.is_null() {
        return None;
    }
    let bytes = unsafe { CStr::from_ptr(path) }.to_bytes();
    Some(Path::new(std::ffi::OsStr::from_bytes(bytes)))
}

pub struct Handle {
    player: Player,
    pending: VecDeque<Event>,
}

/// `kind`: 1 зазвучал, 2 доиграл, 3 играть нечего, 4 выход открыт заново с другой частотой.
#[repr(C)]
pub struct PerelivEvent {
    pub kind: u32,
    pub id: u64,
}

#[unsafe(no_mangle)]
pub extern "C" fn pereliv_player_new() -> *mut Handle {
    attempt(Player::new).map_or(std::ptr::null_mut(), |player| {
        Box::into_raw(Box::new(Handle { player, pending: VecDeque::new() }))
    })
}

/// # Safety
/// `handle` — из `pereliv_player_new`, освобождается один раз.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_player_free(handle: *mut Handle) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle) });
    }
}

/// # Safety
/// `handle` — живой проигрыватель.
unsafe fn player<'a>(handle: *mut Handle) -> &'a mut Handle {
    unsafe { &mut *handle }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_play(handle: *mut Handle, path: *const c_char, gain_db: f64) -> i64 {
    let (h, path) = unsafe { (player(handle), path_from(path)) };
    let Some(path) = path else { return -1 };
    attempt(|| h.player.play(path, gain_db)).map_or(-1, |id| id as i64)
}

/// Пустой путь — ничего. Номер трека, −1 «ничего», −2 ошибка.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_set_next(handle: *mut Handle, path: *const c_char, gain_db: f64) -> i64 {
    let (h, path) = unsafe { (player(handle), path_from(path)) };
    match attempt(|| h.player.set_next(path.map(|p| (p, gain_db)))) {
        Some(Some(id)) => id as i64,
        Some(None) => -1,
        None => -2,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_seek(handle: *mut Handle, path: *const c_char, gain_db: f64, seconds: f64) -> i64 {
    let (h, path) = unsafe { (player(handle), path_from(path)) };
    let Some(path) = path else { return -1 };
    attempt(|| h.player.seek(path, gain_db, seconds)).map_or(-1, |id| id as i64)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_set_blend(handle: *mut Handle, seconds: f64) {
    unsafe { player(handle) }.player.set_blend(seconds);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_set_volume(handle: *mut Handle, volume: f32) {
    unsafe { player(handle) }.player.set_volume(volume);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_set_paused(handle: *mut Handle, paused: bool) {
    unsafe { player(handle) }.player.set_paused(paused);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_set_gain(handle: *mut Handle, id: u64, gain_db: f64) {
    unsafe { player(handle) }.player.set_gain(id, gain_db);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_stop(handle: *mut Handle) {
    unsafe { player(handle) }.player.stop();
}

/// `false` — ничего не играет.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_now(handle: *mut Handle, id: *mut u64, seconds: *mut f64) -> bool {
    let h = unsafe { player(handle) };
    let Some((now_id, now_seconds)) = h.player.now() else { return false };
    unsafe {
        *id = now_id;
        *seconds = now_seconds;
    }
    true
}

/// Пик басов с прошлого вызова: по нему скачет волна окна.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_level(handle: *mut Handle) -> f32 {
    unsafe { player(handle) }.player.level()
}

/// Остальные события ждут следующего вызова.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_poll(handle: *mut Handle, out: *mut PerelivEvent, capacity: usize) -> usize {
    let h = unsafe { player(handle) };
    h.pending.extend(guarded(|| h.player.poll()).unwrap_or_default());
    let count = capacity.min(h.pending.len());
    for (at, event) in h.pending.drain(..count).enumerate() {
        let (kind, id) = match event {
            Event::Started(id) => (1, id),
            Event::Ended(id) => (2, id),
            Event::Drained => (3, 0),
            Event::Reset => (4, 0),
            Event::NoOutput => (5, 0),
            Event::OutputBack => (6, 0),
        };
        unsafe { out.add(at).write(PerelivEvent { kind, id }) };
    }
    count
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_info(path: *const c_char) -> *mut c_char {
    let Some(path) = (unsafe { path_from(path) }) else { return std::ptr::null_mut() };
    let Some(info) = attempt(|| read_info(path)) else { return std::ptr::null_mut() };
    let mut json = String::from("{");
    let mut field = |name: &str, value: String| {
        if json.len() > 1 {
            json.push(',');
        }
        json.push_str(&format!("\"{name}\":{value}"));
    };
    let text = |v: &Option<String>| v.as_deref().map_or("null".into(), json_string);
    let number = |v: Option<f64>| v.filter(|x| x.is_finite()).map_or("null".into(), |x| x.to_string());
    field("title", text(&info.title));
    field("artist", text(&info.artist));
    field("album", text(&info.album));
    field("albumArtist", text(&info.album_artist));
    field("year", text(&info.year));
    field("genre", text(&info.genre));
    field("seconds", number(info.seconds));
    field("gainDb", number(info.gain_db));
    field("hasCover", info.has_cover.to_string());
    json.push('}');
    CString::new(json).map_or(std::ptr::null_mut(), CString::into_raw)
}

fn json_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_free_string(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

/// Пусто — обложки нет или ошибка (тогда `pereliv_error()` не пуст).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_cover(path: *const c_char, len: *mut usize) -> *mut u8 {
    set_error("");
    unsafe { *len = 0 };
    let Some(path) = (unsafe { path_from(path) }) else { return std::ptr::null_mut() };
    match attempt(|| read_cover(path)) {
        Some(Some((bytes, _))) => unsafe { give_bytes(bytes, len) },
        _ => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_free_bytes(bytes: *mut u8, len: usize) {
    if !bytes.is_null() {
        // SAFETY: тот же срез той же длины
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(bytes, len)) });
    }
}

/// Долго (читает весь файл): звать не из потока окна.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_measure(path: *const c_char, lufs: *mut f64, peak_db: *mut f64) -> bool {
    let Some(path) = (unsafe { path_from(path) }) else { return false };
    let Some(m) = attempt(|| measure(path)) else { return false };
    unsafe {
        *lufs = m.lufs;
        *peak_db = m.peak_db;
    }
    true
}

/// FLAC, mp3, m4a. Коды как у `tag_code`; при 4 файл не тронут.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_write_gain(path: *const c_char, db: f64) -> i32 {
    let Some(path) = (unsafe { path_from(path) }) else { return 4 };
    tag_code(|| crate::tags::write_track_gain(path, db))
}

/// Запись «в сторону» (телефон): копия `<имя>.pereliv-tmp` остаётся в `dir`, оригинал заменяет Android.
/// Пустой указатель — выключить.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_tags_aside(dir: *const c_char) {
    let dir = unsafe { path_from(dir) }.map(Path::to_path_buf);
    crate::tags::set_aside(dir);
}

unsafe fn text_from(s: *const c_char) -> Option<String> {
    (!s.is_null()).then(|| unsafe { CStr::from_ptr(s) }.to_string_lossy().into_owned())
}

/// Пустой указатель — поле не трогать, пустая строка — убрать.
/// `cover_mode`: 0 не трогать, 1 убрать, 2 поставить `cover` (JPEG из `pereliv_prepare_cover`).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_write_tags(
    path: *const c_char,
    title: *const c_char,
    artist: *const c_char,
    album: *const c_char,
    year: *const c_char,
    cover_mode: i32,
    cover: *const u8,
    cover_len: usize,
) -> i32 {
    let Some(path) = (unsafe { path_from(path) }) else { return 4 };
    let cover = match cover_mode {
        1 => Some(None),
        2 if !cover.is_null() => Some(Some(unsafe { std::slice::from_raw_parts(cover, cover_len) }.to_vec())),
        _ => None,
    };
    let edit = unsafe {
        crate::tags::Edit {
            title: text_from(title),
            artist: text_from(artist),
            album: text_from(album),
            year: text_from(year),
            cover,
            ..Default::default()
        }
    };
    tag_code(|| crate::tags::edit_tags(path, &edit))
}

/// JPEG не больше `side` точек (0 — как для тега). Пусто — картинка не годится.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pereliv_prepare_cover(bytes: *const u8, len: usize, side: u32, out_len: *mut usize) -> *mut u8 {
    unsafe { *out_len = 0 };
    if bytes.is_null() {
        return std::ptr::null_mut();
    }
    let input = unsafe { std::slice::from_raw_parts(bytes, len) };
    let side = if side == 0 { crate::cover::SIDE } else { side };
    match attempt(|| crate::cover::shrink(input, side)) {
        Some(jpeg) => unsafe { give_bytes(jpeg, out_len) },
        None => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn pereliv_gain_db(lufs: f64, peak_db: f64) -> f64 {
    Measurement { lufs, peak_db }.gain_db()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn error_text() -> String {
        unsafe { CStr::from_ptr(pereliv_error()) }.to_string_lossy().into_owned()
    }

    #[test]
    fn error_and_panic_both_become_none_with_text() {
        assert_eq!(attempt(|| Ok::<_, String>(3)), Some(3));
        assert_eq!(attempt(|| Err::<i32, _>("нет файла")), None);
        assert_eq!(error_text(), "нет файла");
        assert_eq!(attempt(|| -> Result<i32, String> { panic!("нарочно") }), None);
        assert_eq!(error_text(), "сбой в движке: нарочно");
        assert_eq!(guarded(|| 7), Some(7));
        assert_eq!(guarded(|| -> i32 { panic!("нарочно") }), None);
        assert_eq!(error_text(), "сбой в движке: нарочно");
    }

    #[test]
    fn tag_errors_become_codes() {
        use crate::tags::TagError;
        assert_eq!(tag_code(|| Ok(())), 0);
        assert_eq!(tag_code(|| Err(TagError::Unsupported)), 1);
        assert_eq!(tag_code(|| Err(TagError::ReadOnly)), 2);
        assert_eq!(tag_code(|| Err(TagError::Busy)), 3);
        assert_eq!(tag_code(|| Err(TagError::Failed("x".into()))), 4);
        assert_eq!(tag_code(|| panic!("нарочно")), 4);
    }

    #[test]
    fn json_strings_are_escaped() {
        assert_eq!(json_string(r#"a "b" \ c"#), r#""a \"b\" \\ c""#);
        assert_eq!(json_string("строка\n"), "\"строка\\u000a\"");
    }
}
