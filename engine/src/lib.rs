//! Движок звука «Перелива».
//!
//! Чтение форматов, сведение треков, выход звука, замер громкости и запись
//! тегов. Окно на Flutter зовёт движок через `ffi` (dart:ffi).

// На Android часть форматов видна только через выданный доступ к Music.
// Обычные файлы не требуют вызова Java.
#[cfg(target_os = "android")]
pub type DocumentReader = Box<dyn Fn(&std::path::Path) -> std::io::Result<std::fs::File> + Send + Sync>;
#[cfg(target_os = "android")]
pub static DOCUMENT_READER: std::sync::OnceLock<DocumentReader> = std::sync::OnceLock::new();

pub fn media_file(path: &std::path::Path) -> std::io::Result<std::fs::File> {
    let result = std::fs::File::open(path);
    #[cfg(target_os = "android")]
    if let Err(e) = &result && matches!(e.kind(), std::io::ErrorKind::NotFound | std::io::ErrorKind::PermissionDenied)
        && let Some(open) = DOCUMENT_READER.get() {
        return open(path).or_else(|e| if e.kind() == std::io::ErrorKind::NotFound { result } else { Err(e) });
    }
    result
}

pub fn media_metadata(path: &std::path::Path) -> std::io::Result<std::fs::Metadata> {
    let result = std::fs::symlink_metadata(path);
    #[cfg(target_os = "android")]
    if let Err(e) = &result && matches!(e.kind(), std::io::ErrorKind::NotFound | std::io::ErrorKind::PermissionDenied)
        && let Some(open) = DOCUMENT_READER.get() {
        return open(path)?.metadata();
    }
    result
}

pub mod cover;
pub mod decode;
pub mod ffi;
mod faad;
mod opus;
#[cfg(target_os = "android")]
mod android;
pub mod feed;
pub mod info;
pub mod i18n;
pub mod loudness;
pub mod mix;
pub mod player;
pub mod resample;
pub mod tags;
pub mod wav;
#[cfg(feature = "zvell")]
mod zvell;
mod wavpack;
mod legacy;

/// Проверки записи тегов и кодеков делают файлы через ffmpeg. Без него — падение, а не тихий зелёный пропуск;
/// пропустить нарочно — PERELIV_SKIP_FFMPEG=1.
#[cfg(test)]
pub(crate) fn no_ffmpeg(what: &str) {
    assert!(
        std::env::var("PERELIV_SKIP_FFMPEG").as_deref() == Ok("1"),
        "нет ffmpeg ({what}): проверки движка без него не идут; пропустить нарочно — PERELIV_SKIP_FFMPEG=1"
    );
    eprintln!("нет ffmpeg — {what} пропущен (PERELIV_SKIP_FFMPEG)");
}
