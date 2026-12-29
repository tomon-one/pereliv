//! Запись тегов: поправка громкости, название, исполнитель, альбом, год, обложка.
//! FLAC и ZVELL — комментарии и PICTURE, mp3 — `id3.rs`, m4a — `mp4.rs`, Ogg — `ogg.rs`, WAV/AIFF — блок ID3 (`riff.rs`). CAF — только чтение.
//! Своими руками, не lofty: он переставлял поля FLAC (два ARTIST) и переделывал тег mp3 целиком (ID3v2.3 → 2.4, кадр TIPL).
//! Пишется во временную копию рядом; копия проверяется (звук совпадает до отсчёта, записанное читается назад) и подменяет оригинал.
//! До замены оригинал не трогаем. Сбой синхронизации после замены сообщаем отдельно.

use crate::i18n::tr;
use std::fs::{self, File};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

use std::sync::atomic::{AtomicU64, Ordering};

use crate::decode::{Fingerprint, fingerprint_while};
use crate::info::read_info;
use crate::loudness::{format_replay_gain, parse_replay_gain};

pub(crate) mod id3;
mod mp4;
mod ogg;
mod riff;

pub(crate) use riff::riff_info;

const KEY: &str = "REPLAYGAIN_TRACK_GAIN";

/// Что поменять в тегах. `None` — не трогать; пустая строка — убрать поле.
#[derive(Clone, Debug, Default)]
pub struct Edit {
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    pub year: Option<String>,
    pub genre: Option<String>,
    pub gain: Option<String>,
    /// `Some(None)` — убрать обложку; `Some(Some(jpeg))` — поставить эту.
    pub cover: Option<Option<Vec<u8>>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Field {
    Title,
    Artist,
    Album,
    Year,
    Genre,
    Gain,
}

impl Edit {
    fn fields(&self) -> Vec<(Field, &str)> {
        [
            (Field::Title, &self.title),
            (Field::Artist, &self.artist),
            (Field::Album, &self.album),
            (Field::Year, &self.year),
            (Field::Genre, &self.genre),
            (Field::Gain, &self.gain),
        ]
        .into_iter()
        .filter_map(|(f, v)| v.as_deref().map(|v| (f, v.trim())))
        .collect()
    }
}

/// Папка «в сторону» (телефон): копия собирается, проверяется и остаётся там, оригинал заменяет Android. None — копия рядом и сразу встаёт на место.
static ASIDE: Mutex<Option<PathBuf>> = Mutex::new(None);

/// Тестам: что сделать с файлом между записью копии и подменой (чужая правка в это окно).
#[cfg(test)]
type Hook = Box<dyn Fn(&Path) + Send>;
#[cfg(test)]
static BEFORE_SWAP: Mutex<Option<Hook>> = Mutex::new(None);

pub fn set_aside(dir: Option<PathBuf>) {
    *ASIDE.lock().unwrap_or_else(|e| e.into_inner()) = dir;
}

pub fn aside_path(dir: &Path, path: &Path) -> PathBuf {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    dir.join(format!("{name}.pereliv-tmp"))
}

/// Недавно менявшийся файл могут ещё копировать: дописанный поверх хвост его испортит.
const SETTLED: Duration = Duration::from_secs(10);

pub fn settled(modified: SystemTime) -> bool {
    modified.elapsed().is_ok_and(|age| age >= SETTLED)
}

#[derive(Debug)]
pub enum TagError {
    Unsupported,
    ReadOnly,
    Busy,
    Failed(String),
    Replaced(std::io::Error),
}

impl std::fmt::Display for TagError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            TagError::Unsupported => f.write_str(tr("в такой файл теги не пишутся")),
            TagError::ReadOnly => f.write_str(tr("файл защищён от записи")),
            TagError::Busy => f.write_str(tr("файл только что менялся — запись позже")),
            TagError::Replaced(e) => write!(f, "{}: {e}", tr("файл заменён, но сохранение на диск не подтверждено")),
            TagError::Failed(e) => write!(f, "{}: {e}", tr("теги не записались (файл не тронут)")),
        }
    }
}

/// Тип файловой системы под путём — по /proc/self/mountinfo (самая длинная точка монтирования); нет — None.
fn mount_kind(path: &Path) -> Option<String> {
    kind_in(&fs::read_to_string("/proc/self/mountinfo").ok()?, path)
}

fn kind_in(mountinfo: &str, path: &Path) -> Option<String> {
    let mut best: Option<(usize, &str)> = None;
    for line in mountinfo.lines() {
        let Some((left, right)) = line.split_once(" - ") else { continue };
        let (Some(point), Some(kind)) = (left.split(' ').nth(4), right.split(' ').next()) else { continue };
        // Пробел и прочее в точке монтирования — восьмеричным \040
        let point = point.replace("\\040", " ").replace("\\011", "\t").replace("\\134", "\\");
        if path.starts_with(&point) && best.is_none_or(|(n, _)| point.len() >= n) {
            best = Some((point.len(), kind));
        }
    }
    best.map(|(_, kind)| kind.to_string())
}

/// Предел длины пути у Linux с завершающим нулём: путь не короче система не откроет.
const PATH_MOST: usize = 4096;

fn failed(e: impl ToString) -> TagError {
    TagError::Failed(e.to_string())
}

pub fn write_track_gain(path: &Path, db: f64) -> Result<(), TagError> {
    write_track_gain_if(path, db, None, |_| true, || true).map(drop)
}

/// Фоновая запись для замеренного файла. Возвращает данные проверенной копии.
pub fn write_track_gain_if(
    path: &Path, db: f64, sound: Option<Fingerprint>,
    expected: impl Fn(&fs::Metadata) -> bool, active: impl Fn() -> bool,
) -> Result<fs::Metadata, TagError> {
    let edit = Edit { gain: Some(format_replay_gain(db)), ..Edit::default() };
    write(path, &edit, None, true, sound, &expected, &active)
}

pub fn write_tags(path: &Path, edit: &Edit) -> Result<(), TagError> {
    write(path, edit, None, true, None, &|_| true, &|| true).map(drop)
}

/// Правка руками: человек видит файл и сохраняет сам — ждать не нужно.
pub fn edit_tags(path: &Path, edit: &Edit) -> Result<(), TagError> {
    edit_tags_if(path, edit, |_| true).map(drop)
}

/// Файл мог измениться, пока был открыт редактор.
pub fn edit_tags_if(
    path: &Path, edit: &Edit, expected: impl Fn(&fs::Metadata) -> bool,
) -> Result<fs::Metadata, TagError> {
    write(path, edit, None, false, None, &expected, &|| true)
}

/// Для MediaStore. Проверенная копия остаётся у вызывающего до подтверждения записи.
pub fn edit_copy_if(
    path: &Path, copy: &Path, edit: &Edit, expected: impl Fn(&fs::Metadata) -> bool,
) -> Result<fs::Metadata, TagError> {
    match fs::symlink_metadata(copy) {
        Ok(_) => return Err(TagError::Busy),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(failed(e)),
    }
    write(path, edit, Some(copy), false, None, &expected, &|| true)
}

type Writer = fn(&Path, &Path, &Edit) -> Result<(), TagError>;

fn writer_for(path: &Path) -> Option<Writer> {
    Some(match path.extension()?.to_str()?.to_ascii_lowercase().as_str() {
        "flac" => write_flac,
        #[cfg(feature = "zvell")]
        "zvell" => write_zvell,
        "wv" => write_wavpack,
        "ape" | "wma" => write_legacy,
        "mp3" | "mp2" | "mp1" | "aac" | "adts" => id3::write,
        "m4a" | "mp4" | "m4b" => mp4::write,
        "ogg" | "oga" | "opus" => ogg::write,
        "wav" | "aif" | "aiff" | "aifc" => riff::write,
        _ => return None,
    })
}

/// Проверяет поддержку формата, без обращения к файлу.
pub fn supports_write(path: &Path) -> bool {
    writer_for(path).is_some()
}

fn write(
    path: &Path, edit: &Edit, copy: Option<&Path>, settle: bool, sound: Option<Fingerprint>,
    expected: &dyn Fn(&fs::Metadata) -> bool, active: &dyn Fn() -> bool,
) -> Result<fs::Metadata, TagError> {
    let writer = writer_for(path).ok_or(TagError::Unsupported)?;
    // Копия рядом длиннее короткого имени: у пути на пределе системы она не создаётся, а ошибка была по-английски
    let aside = copy.map(Path::to_owned).or_else(|| {
        ASIDE.lock().unwrap_or_else(|e| e.into_inner()).as_ref().map(|dir| aside_path(dir, path))
    });
    if aside.is_none() && temp_path(path).as_os_str().len() >= PATH_MOST {
        return Err(failed(tr("путь к файлу слишком длинный: копии рядом не поместиться, сократите имена папок")));
    }
    // Для отдельной копии MediaStore исходник не заменяется. Читаем тот же
    // обычный файл, который проверил редактор, без повторного обхода пути.
    let real = if copy.is_none() { Some(fs::canonicalize(path).map_err(failed)?) } else { None };
    let path = real.as_deref().unwrap_or(path);
    let meta = crate::media_metadata(path).map_err(failed)?;
    if !meta.is_file() || !active() || !expected(&meta) {
        return Err(TagError::Busy);
    }
    if meta.permissions().readonly() {
        return Err(TagError::ReadOnly);
    }
    if settle && !meta.modified().is_ok_and(settled) {
        return Err(TagError::Busy);
    }
    // Подмена разорвала бы вторую жёсткую ссылку: правка дошла бы до одной. ntfs-3g (fuseblk) считает
    // короткое имя DOS 8.3 второй ссылкой — у файлов с диска Windows это не ссылка
    let dos_name = meta.nlink() == 2 && mount_kind(path).as_deref() == Some("fuseblk");
    if meta.nlink() > 1 && !dos_name {
        return Err(failed(tr("у файла есть вторая жёсткая ссылка")));
    }
    // Чужой файл: читать можно, а подмена через rename сделала бы его своим
    let me = fs::metadata("/proc/self").map(|m| m.uid()).ok();
    if aside.is_none() && me.is_some_and(|me| me != meta.uid()) {
        return Err(TagError::ReadOnly);
    }
    // При повторе не декодируем занятый файл ради сверки с копией.
    if settle && sound.is_none() && aside.is_none() && written_elsewhere(path) {
        return Err(TagError::Busy);
    }
    let sound = match sound {
        Some(sound) => sound.finish(),
        None => sound_of(path, active)?,
    };
    if sound.0 == 0 {
        return Err(failed(tr("в файле нет звука")));
    }
    let temp = match &aside {
        Some(file) => file.clone(),
        None => {
            use std::os::unix::fs::OpenOptionsExt;
            let file = temp_path(path);
            File::options().write(true).create_new(true).mode(0o600).open(&file).map_err(failed)?;
            file
        }
    };
    let result = (|| {
        writer(path, &temp, edit)?;
        check(path, &temp, edit, sound, active)?;
        let copy = File::open(&temp).map_err(failed)?;
        if aside.is_some() {
            // Копию на место ставит Android, оригинал при этом обрезается: она должна быть на диске до «готово»
            copy.sync_all().map_err(failed)?;
            return copy.metadata().map_err(failed);
        }
        // Копировщик на паузе держит файл открытым на запись: подмена отвязала бы его, и докопированное ушло бы
        // в никуда, а у человека остался бы обрезок. Фоновая поправка ждёт, правка руками — тоже не затирает
        if written_elsewhere(path) {
            return Err(TagError::Busy);
        }
        #[cfg(test)]
        if let Some(hook) = BEFORE_SWAP.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
            hook(path);
        }
        // Группа файла остаётся прежней (tomon:wheel не становится tomon:tomon)
        if copy.metadata().map_err(failed)?.gid() != meta.gid() {
            std::os::unix::fs::chown(&temp, None, Some(meta.gid())).map_err(|_| failed(tr("не удалось сохранить группу файла")))?;
        }
        #[cfg(target_os = "linux")]
        copy_attributes(&File::open(path).map_err(failed)?, &copy)
            .map_err(|e| failed(format!("{}: {e}", tr("не удалось сохранить атрибуты файла"))))?;
        copy.set_permissions(meta.permissions()).map_err(failed)?;
        // До подмены копия на диске, после — запись о подмене: обрыв питания не оставит неполный файл
        copy.sync_all().map_err(failed)?;
        // Сверяем прямо перед заменой. При копировании могут сохранить размер и дату.
        let now = fs::symlink_metadata(path).map_err(|_| failed(tr("файл убрали во время записи")))?;
        if !active() || now.dev() != meta.dev() || now.ino() != meta.ino()
            || now.ctime() != meta.ctime() || now.ctime_nsec() != meta.ctime_nsec()
            || now.modified().ok() != meta.modified().ok() || now.len() != meta.len() {
            return Err(TagError::Busy);
        }
        fs::rename(&temp, path).map_err(failed)?;
        if let Some(folder) = path.parent() {
            // Каталог не умеет fsync (EINVAL, EOPNOTSUPP у иных ФС) — не беда; отказ тома (EIO) — сказать
            match File::open(folder).and_then(|f| f.sync_all()) {
                Err(e) if !matches!(e.raw_os_error(), Some(22 | 95)) => return Err(TagError::Replaced(e)),
                _ => {}
            }
        }
        // vfat (флешка) пишет каталог и таблицу размещения отложенно: без fsync по новому имени
        // вынутая в течение минуты флешка оставляла запись каталога на освобождённых кластерах
        File::open(path).and_then(|f| f.sync_all()).map_err(TagError::Replaced)?;
        copy.metadata().map_err(TagError::Replaced)
    })();
    if result.is_err() && !matches!(result, Err(TagError::Replaced(_))) {
        let _ = fs::remove_file(&temp);
    }
    result
}

// Режим группы у файла с ACL описывает маску, а не права основной группы.
// До chmod переносим сам ACL или убираем унаследованный от каталога.
#[cfg(target_os = "linux")]
fn copy_attributes(source: &File, dest: &File) -> std::io::Result<()> {
    use std::ffi::CStr;
    use std::io::Error;
    use std::os::fd::AsRawFd;
    let src = source.as_raw_fd();
    let dst = dest.as_raw_fd();
    let acl = c"system.posix_acl_access";
    let mut names = vec![0u8; 65536];
    let count = unsafe { libc::flistxattr(src, names.as_mut_ptr().cast(), names.len()) };
    if count < 0 {
        let error = Error::last_os_error();
        if error.raw_os_error() == Some(libc::ENOTSUP) { return Ok(()); }
        return Err(error);
    }
    let mut has_acl = false;
    let mut value = Vec::<u8>::new();
    for raw in names[..count as usize].split_inclusive(|&b| b == 0) {
        let name = CStr::from_bytes_with_nul(raw).map_err(Error::other)?;
        if name != acl && !raw.starts_with(b"user.") { continue; }
        has_acl |= name == acl;
        value.resize(65536, 0);
        let len = unsafe { libc::fgetxattr(src, name.as_ptr(), value.as_mut_ptr().cast(), value.len()) };
        if len < 0 || unsafe { libc::fsetxattr(dst, name.as_ptr(), value.as_ptr().cast(), len as usize, 0) } < 0 {
            return Err(Error::last_os_error());
        }
    }
    if !has_acl && unsafe { libc::fremovexattr(dst, acl.as_ptr()) } < 0 {
        let error = Error::last_os_error();
        if !matches!(error.raw_os_error(), Some(libc::ENODATA | libc::ENOTSUP)) { return Err(error); }
    }
    Ok(())
}

/// Открыт ли [path] на запись другим процессом (по /proc: дескрипторы и их флаги). Чужие процессы не видны —
/// копирует обычно сам человек своими программами.
fn written_elsewhere(path: &Path) -> bool {
    let me = std::process::id().to_string();
    let Ok(procs) = fs::read_dir("/proc") else { return false };
    for proc in procs.flatten() {
        let pid = proc.file_name();
        let Some(pid) = pid.to_str().filter(|p| p.bytes().all(|b| b.is_ascii_digit()) && *p != me) else { continue };
        let Ok(fds) = fs::read_dir(format!("/proc/{pid}/fd")) else { continue };
        for fd in fds.flatten() {
            if fs::read_link(fd.path()).is_ok_and(|target| target == path) {
                let info = fs::read_to_string(format!("/proc/{pid}/fdinfo/{}", fd.file_name().to_string_lossy()));
                let flags = info.ok().and_then(|t| {
                    t.lines().find_map(|l| l.strip_prefix("flags:")).and_then(|f| u32::from_str_radix(f.trim(), 8).ok())
                });
                // O_WRONLY или O_RDWR
                if flags.is_some_and(|f| f & 3 != 0) {
                    return true;
                }
            }
        }
    }
    false
}

/// Копия рядом с файлом: та же файловая система, подмена одним шагом. Имя не длиннее предела. Брошенные убирает обход папок (`library.dart`).
fn temp_path(path: &Path) -> PathBuf {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    path.with_file_name(format!(".pereliv-tmp-{}-{n}", std::process::id()))
}

/// Память под `n` байт; не хватило — отказ записи, а не падение плеера.
/// try_reserve на Linux не отказывает (память обещается), и m4b на 1,2 ГБ при 2 ГБ убивал плеер oom-kill
/// на каждом запуске: копия файла держится в памяти дважды — прочитанная и собранная. Свободной меньше — отказ сразу.
fn room(n: usize) -> Result<Vec<u8>, TagError> {
    if let Some(free) = available_memory() {
        if (n as u64).saturating_mul(2).saturating_add(64 << 20) > free {
            return Err(failed(tr("файл слишком велик для записи тега: не хватит памяти")));
        }
    }
    let mut v = Vec::new();
    v.try_reserve_exact(n).map_err(|_| failed(tr("не хватило памяти")))?;
    Ok(v)
}

/// MemAvailable из /proc/meminfo, байты; нет его (не Linux) — None.
fn available_memory() -> Option<u64> {
    let text = fs::read_to_string("/proc/meminfo").ok()?;
    let line = text.lines().find(|l| l.starts_with("MemAvailable:"))?;
    let kb: u64 = line.split_whitespace().nth(1)?.parse().ok()?;
    Some(kb * 1024)
}

fn read_all(path: &Path) -> Result<Vec<u8>, TagError> {
    use std::io::Read;
    let mut file = File::open(path).map_err(failed)?;
    let mut bytes = room(file.metadata().map_err(failed)?.len() as usize)?;
    file.read_to_end(&mut bytes).map_err(failed)?;
    Ok(bytes)
}

fn vorbis_key(field: Field) -> &'static str {
    match field {
        Field::Title => "TITLE",
        Field::Artist => "ARTIST",
        Field::Album => "ALBUM",
        Field::Year => "DATE",
        Field::Genre => "GENRE",
        Field::Gain => KEY,
    }
}

fn write_legacy(path: &Path, temp: &Path, edit: &Edit) -> Result<(), TagError> {
    use std::ffi::{CString, c_char};
    use std::os::unix::ffi::OsStrExt;
    unsafe extern "C" {
        fn pereliv_taglib_write(path: *const c_char, ape: i32, values: *const *const c_char,
                              jpeg: *const u8, size: u32) -> i32;
    }
    let name = CString::new(temp.as_os_str().as_bytes()).map_err(failed)?;
    let fields = [&edit.title, &edit.artist, &edit.album, &edit.year, &edit.genre, &edit.gain];
    let values = fields.iter().map(|field| field.as_ref().map(|v| CString::new(v.trim())).transpose())
        .collect::<Result<Vec<_>, _>>().map_err(failed)?;
    let pointers: Vec<_> = values.iter().map(|v| v.as_ref().map_or(std::ptr::null(), |s| s.as_ptr())).collect();
    let (jpeg, size) = match &edit.cover {
        None => (std::ptr::null(), 0),
        Some(None) => (b"".as_ptr(), 0),
        Some(Some(data)) => { picture_size(data)?; (data.as_ptr(), data.len().try_into().map_err(failed)?) }
    };
    let ape = path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("ape"));
    let mut src = crate::media_file(path).map_err(failed)?;
    let mut dest = File::create(temp).map_err(failed)?;
    std::io::copy(&mut src, &mut dest).map_err(failed)?;
    drop(dest);
    if unsafe { pereliv_taglib_write(name.as_ptr(), ape.into(), pointers.as_ptr(), jpeg, size) } == 0 {
        return Err(failed(tr("теги не записались (файл не тронут)")));
    }
    if !ape { update_asf_size(temp).map_err(failed)?; }
    Ok(())
}

// TagLib меняет размер заголовка ASF, оставляя прежний размер файла.
// При расхождении от 5% FFmpeg перестаёт доверять длительности.
fn update_asf_size(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::FileExt;
    const PROPERTIES: [u8; 16] = [0xa1,0xdc,0xab,0x8c,0x47,0xa9,0xcf,0x11,0x8e,0xe4,0,0xc0,0x0c,0x20,0x53,0x65];
    let file = File::options().read(true).write(true).open(path)?;
    let len = file.metadata()?.len();
    let mut header = [0; 12];
    file.read_exact_at(&mut header, 16)?;
    let end = u64::from_le_bytes(header[..8].try_into().unwrap()).min(len);
    let count = u32::from_le_bytes(header[8..].try_into().unwrap());
    let mut offset = 30;
    for _ in 0..count.min(50_000) {
        let mut object = [0; 24];
        if end.saturating_sub(offset) < 24 { break; }
        file.read_exact_at(&mut object, offset)?;
        let size = u64::from_le_bytes(object[16..].try_into().unwrap());
        if size < 24 || size > end - offset { break; }
        if object[..16] == PROPERTIES && size >= 104 {
            return file.write_all_at(&len.to_le_bytes(), offset + 40);
        }
        offset += size;
    }
    Err(std::io::ErrorKind::InvalidData.into())
}

fn write_wavpack(path: &Path, temp: &Path, edit: &Edit) -> Result<(), TagError> {
    let mut src = crate::media_file(path).map_err(failed)?;
    let mut dest = File::options().read(true).write(true).create(true).truncate(true).open(temp).map_err(failed)?;
    std::io::copy(&mut src, &mut dest).map_err(failed)?;
    let mut tag = crate::wavpack::Context::edit(dest).map_err(failed)?;
    let error = || failed(tr("теги не записались (файл не тронут)"));
    for (field, value) in edit.fields() {
        let key = match field {
            Field::Title => c"Title", Field::Artist => c"Artist", Field::Album => c"Album",
            Field::Year => c"Year", Field::Genre => c"Genre", Field::Gain => c"REPLAYGAIN_TRACK_GAIN",
        };
        if !tag.set(key, value.as_bytes(), false) { return Err(error()); }
    }
    if let Some(cover) = &edit.cover {
        let mut data = Vec::new();
        if let Some(jpeg) = cover {
            picture_size(jpeg)?;
            data.extend_from_slice(b"cover.jpg\0");
            data.extend_from_slice(jpeg);
        }
        if data.is_empty() {
            if !tag.remove_pictures() { return Err(error()); }
        } else if !tag.set(c"Cover Art (Front)", &data, true) { return Err(error()); }
    }
    if tag.save() { Ok(()) } else { Err(error()) }
}

/// FLAC: копия с правленым блоком комментариев (тронутые поля под любым регистром убраны, новые в конце) и, если трогали обложку, с новым PICTURE.
fn write_flac(path: &Path, temp: &Path, edit: &Edit) -> Result<(), TagError> {
    use std::io::{Read, Write};
    let mut src = crate::media_file(path).map_err(failed)?;
    let mut magic = [0u8; 4];
    src.read_exact(&mut magic).map_err(failed)?;
    if &magic != b"fLaC" {
        return Err(failed(tr("не FLAC")));
    }
    let mut blocks: Vec<(u8, Vec<u8>)> = Vec::new();
    loop {
        let mut head = [0u8; 4];
        src.read_exact(&mut head).map_err(failed)?;
        let last = head[0] & 0x80 != 0;
        let len = u32::from_be_bytes([0, head[1], head[2], head[3]]) as usize;
        let mut body = vec![0u8; len];
        src.read_exact(&mut body).map_err(failed)?;
        blocks.push((head[0] & 0x7F, body));
        if last {
            break;
        }
    }
    edit_blocks(&mut blocks, edit)?;
    let mut out = std::io::BufWriter::new(File::create(temp).map_err(failed)?);
    out.write_all(b"fLaC").map_err(failed)?;
    for (i, (kind, body)) in blocks.iter().enumerate() {
        let header = block_header(*kind, body.len(), i + 1 == blocks.len())?;
        out.write_all(&header).map_err(failed)?;
        out.write_all(body).map_err(failed)?;
    }
    std::io::copy(&mut src, &mut out).map_err(failed)?;
    out.into_inner().map_err(failed)?.sync_all().map_err(failed)
}

fn block_header(kind: u8, size: usize, last: bool) -> Result<[u8; 4], TagError> {
    if size >= 1 << 24 {
        return Err(failed(tr("блок метаданных слишком велик")));
    }
    let mut header = (size as u32).to_be_bytes();
    header[0] = kind | if last { 0x80 } else { 0 };
    Ok(header)
}

fn edit_blocks(blocks: &mut Vec<(u8, Vec<u8>)>, edit: &Edit) -> Result<(), TagError> {
    let changes: Vec<(&str, &str)> = edit.fields().into_iter().map(|(f, v)| (vorbis_key(f), v)).collect();
    if !changes.is_empty() {
        match blocks.iter_mut().find(|(kind, _)| *kind == 4) {
            Some((_, body)) => {
                *body = with_comments(body, &changes).ok_or_else(|| failed(tr("испорчен блок комментариев")))?
            }
            None => {
                let vendor = b"Pereliv";
                let mut body = Vec::new();
                body.extend_from_slice(&(vendor.len() as u32).to_le_bytes());
                body.extend_from_slice(vendor);
                body.extend_from_slice(&0u32.to_le_bytes());
                let body = with_comments(&body, &changes).ok_or_else(|| failed(tr("блок комментариев")))?;
                blocks.insert(1.min(blocks.len()), (4, body));
            }
        }
    }
    if let Some(cover) = &edit.cover {
        // При замене остаются задняя, буклет и прочие картинки
        let kinds: Vec<Option<u32>> = blocks
            .iter()
            .filter(|(kind, _)| *kind == 6)
            .map(|(_, body)| body.first_chunk().map(|k| u32::from_be_bytes(*k)))
            .collect();
        let mut gone = replaced_pictures(&kinds).into_iter();
        blocks.retain(|(kind, _)| *kind != 6 || (cover.is_some() & !gone.next().unwrap_or(true)));
        if let Some(jpeg) = cover {
            let at = blocks.iter().position(|(kind, _)| *kind == 4).map_or(1, |i| i + 1).min(blocks.len());
            blocks.insert(at, (6, flac_picture(jpeg)?));
        }
    }
    Ok(())
}

// В ZVLG каждый блок FLAC помечен последним. Длина и CRC охватывают все блоки,
// а смещение пакетов звука в файле в их контрольную сумму не входит.
#[cfg(feature = "zvell")]
fn write_zvell(path: &Path, temp: &Path, edit: &Edit) -> Result<(), TagError> {
    use crate::zvell::crc;
    use std::io::{Read, Write};
    const MAX_METADATA: usize = 64 << 20;
    let bad = || failed(tr("повреждены метаданные ZVLG v6"));
    let mut src = crate::media_file(path).map_err(failed)?;
    let mut header = [0; 28];
    src.read_exact(&mut header).map_err(failed)?;
    let mut left = u32::from_le_bytes(header[20..24].try_into().unwrap()) as usize;
    if &header[..5] != b"ZVLG\x06" || left > MAX_METADATA {
        return Err(bad());
    }
    let mut blocks = Vec::new();
    let mut sum = crc(u32::MAX, &header[..24]);
    while left != 0 {
        if left < 4 || blocks.len() >= 1024 { return Err(bad()); }
        let mut head = [0; 4];
        src.read_exact(&mut head).map_err(failed)?;
        let len = (u32::from_be_bytes(head) & 0x00ff_ffff) as usize;
        if head[0] & 128 == 0 || len > left - 4 { return Err(bad()); }
        let mut body = vec![0; len];
        src.read_exact(&mut body).map_err(failed)?;
        sum = crc(crc(sum, &head), &body);
        blocks.push((head[0] & 127, body));
        left -= 4 + len;
    }
    if (!sum).to_le_bytes() != header[24..] || blocks.iter().filter(|(k, _)| *k == 4).count() > 1 {
        return Err(bad());
    }
    edit_blocks(&mut blocks, edit)?;
    let size: usize = blocks.iter().map(|(_, body)| 4 + body.len()).sum();
    if size > MAX_METADATA || blocks.len() > 1024 {
        return Err(failed(tr("слишком много метаданных для ZVELL")));
    }
    header[20..24].copy_from_slice(&(size as u32).to_le_bytes());
    sum = crc(u32::MAX, &header[..24]);
    for (kind, body) in &blocks {
        sum = crc(crc(sum, &block_header(*kind, body.len(), true)?), body);
    }
    header[24..].copy_from_slice(&(!sum).to_le_bytes());
    let mut out = std::io::BufWriter::new(File::create(temp).map_err(failed)?);
    out.write_all(&header).map_err(failed)?;
    for (kind, body) in blocks {
        out.write_all(&block_header(kind, body.len(), true)?).map_err(failed)?;
        out.write_all(&body).map_err(failed)?;
    }
    std::io::copy(&mut src, &mut out).map_err(failed)?;
    out.flush().map_err(failed)
}

/// Какие картинки уходят при замене обложки: все передние (3); передней нет — только первая «другая» (0):
/// её плеер и показывал. Прочие «другие», задняя, буклет остаются. None — вид не прочитан, как «другая».
pub(crate) fn replaced_pictures(kinds: &[Option<u32>]) -> Vec<bool> {
    let front = kinds.contains(&Some(3));
    let mut first_other = !front;
    kinds
        .iter()
        .map(|kind| match kind {
            Some(3) => true,
            Some(0) | None if first_other => {
                first_other = false;
                true
            }
            _ => false,
        })
        .collect()
}

fn flac_picture(jpeg: &[u8]) -> Result<Vec<u8>, TagError> {
    let (width, height) = picture_size(jpeg)?;
    let mime = b"image/jpeg";
    let mut b = Vec::with_capacity(jpeg.len() + 64);
    for n in [3u32, mime.len() as u32] {
        b.extend_from_slice(&n.to_be_bytes());
    }
    b.extend_from_slice(mime);
    for n in [0u32, width, height, 24, 0, jpeg.len() as u32] {
        b.extend_from_slice(&n.to_be_bytes());
    }
    b.extend_from_slice(jpeg);
    Ok(b)
}

fn picture_size(bytes: &[u8]) -> Result<(u32, u32), TagError> {
    image::ImageReader::new(std::io::Cursor::new(bytes))
        .with_guessed_format()
        .map_err(failed)?
        .into_dimensions()
        .map_err(|e| failed(format!("{}: {e}", tr("обложка не читается"))))
}

fn base64_kind(value: &[u8]) -> Option<u32> {
    let digit = |c: u8| match c {
        b'A'..=b'Z' => Some(c - b'A'),
        b'a'..=b'z' => Some(c - b'a' + 26),
        b'0'..=b'9' => Some(c - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    };
    let mut bits = 0u64;
    for &c in value.get(1..7)? {
        bits = (bits << 6) | digit(c)? as u64;
    }
    Some((bits >> 4) as u32)
}

/// Год (DATE) уносит и прежнее YEAR: при чтении «год» главнее даты и перебил бы новое. None — блок испорчен.
fn with_comments(body: &[u8], changes: &[(&str, &str)]) -> Option<Vec<u8>> {
    let key_of = |item: &[u8]| item.split(|&b| b == b'=').next().unwrap_or_default().to_vec();
    let picture = |item: &[u8]| key_of(item).eq_ignore_ascii_case(b"METADATA_BLOCK_PICTURE");
    let new_picture = changes.iter().any(|(k, v)| *k == "METADATA_BLOCK_PICTURE" && !v.is_empty());
    let dropped = |item: &[u8], gone: &mut dyn Iterator<Item = bool>| {
        let key = key_of(item);
        if new_picture && picture(item) {
            return gone.next().unwrap_or(true);
        }
        changes.iter().any(|(k, _)| {
            key.eq_ignore_ascii_case(k.as_bytes()) || (*k == vorbis_key(Field::Year) && key.eq_ignore_ascii_case(b"YEAR"))
        })
    };
    let u32_at = |at: usize| Some(u32::from_le_bytes(body.get(at..at + 4)?.try_into().ok()?) as usize);
    let vendor_len = u32_at(0)?;
    let mut at = 4 + vendor_len;
    let count = u32_at(at)?;
    at += 4;
    // Запись — хотя бы 4 байта длины: большее число испорчено
    if count > body.len() / 4 {
        return None;
    }
    let mut items = Vec::with_capacity(count);
    for _ in 0..count {
        let len = u32_at(at)?;
        items.push(body.get(at + 4..at + 4 + len)?);
        at += 4 + len;
    }
    let kinds: Vec<Option<u32>> = items
        .iter()
        .filter(|item| picture(item))
        .map(|item| base64_kind(&item[b"METADATA_BLOCK_PICTURE".len()..]))
        .collect();
    let mut gone = replaced_pictures(&kinds).into_iter();
    let mut kept: Vec<Vec<u8>> = Vec::with_capacity(count + changes.len());
    for item in items {
        if !dropped(item, &mut gone) {
            kept.push(item.to_vec());
        }
    }
    for (key, value) in changes {
        if !value.is_empty() {
            kept.push(format!("{key}={value}").into_bytes());
        }
    }
    let mut out = Vec::with_capacity(body.len() + 64);
    out.extend_from_slice(body.get(..4 + vendor_len)?);
    out.extend_from_slice(&(kept.len() as u32).to_le_bytes());
    for item in &kept {
        out.extend_from_slice(&(item.len() as u32).to_le_bytes());
        out.extend_from_slice(item);
    }
    // Хвост после списка (бит кадрирования у Ogg; во FLAC его нет) — как был
    out.extend_from_slice(body.get(at..)?);
    Some(out)
}

fn sound_of(path: &Path, active: &dyn Fn() -> bool) -> Result<(u64, u64), TagError> {
    fingerprint_while(path, active).map_err(failed)?.ok_or(TagError::Busy)
}

fn check(original: &Path, temp: &Path, edit: &Edit, sound: (u64, u64), active: &dyn Fn() -> bool) -> Result<(), TagError> {
    let info = read_info(temp).map_err(failed)?;
    for (field, wanted) in edit.fields() {
        let ok = match field {
            Field::Title => info.title.as_deref().unwrap_or("") == wanted,
            Field::Artist => info.artist.as_deref().unwrap_or("") == wanted,
            Field::Album => info.album.as_deref().unwrap_or("") == wanted,
            Field::Year => info.year.as_deref().unwrap_or("") == wanted,
            Field::Genre => info.genre.as_deref().unwrap_or("") == wanted,
            Field::Gain => match (info.gain_db, parse_replay_gain(wanted)) {
                (Some(a), Some(b)) => (a - b).abs() < 0.006,
                (None, None) => true,
                _ => false,
            },
        };
        if !ok {
            return Err(failed(format!("{field:?}: {}", tr("читается не то, что записано"))));
        }
    }
    if let Some(cover) = &edit.cover
        && info.has_cover != cover.is_some()
    {
        return Err(failed(tr("обложка не записалась")));
    }
    if crate::decode::fingerprint_copy(temp, original, active).map_err(failed)?.ok_or(TagError::Busy)? != sound {
        return Err(failed(tr("после записи звук не совпал с оригиналом")));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decode::Reader;
    use std::process::Command;

    #[cfg(feature = "zvell")]
    #[test]
    fn zvell_edits_preserve_packets_and_verify_the_android_copy() {
        let dir = dir("zvell");
        let path = dir.join("тест.ZvElL");
        let copy = dir.join("replacement.audio");
        let original = include_bytes!("../../tests/data/replaygain.zvell");
        let packets = |data: &[u8]| {
            let size = u32::from_le_bytes(data[20..24].try_into().unwrap()) as usize;
            data[28 + size..].to_vec()
        };
        fs::write(&path, original).unwrap();
        let image = jpeg(16);
        let edit = Edit {
            title: Some("Свет".into()), artist: Some("Звук".into()),
            album: Some("Альбом".into()), year: Some("2026".into()),
            cover: Some(Some(image.clone())), ..Default::default()
        };
        edit_copy_if(&path, &copy, &edit, |_| true).unwrap();
        assert_eq!(fs::read(&path).unwrap(), original);
        assert_eq!(crate::info::read_cover(&copy).unwrap().unwrap().0, image);
        assert_eq!(read_info(&copy).unwrap().gain_db, Some(-4.25));
        assert_eq!(packets(&fs::read(&copy).unwrap()), packets(original));
        fs::rename(&copy, &path).unwrap();
        edit_tags(&path, &Edit { title: Some(String::new()), cover: Some(None), ..Default::default() }).unwrap();
        let after = read_info(&path).unwrap();
        assert_eq!(after.artist.as_deref(), Some("Звук"));
        assert!(!after.has_cover && after.title.is_none());
        assert_eq!(packets(&fs::read(&path).unwrap()), packets(original));
        for at in [24, original.len() - 1] {
            let mut damaged = *original;
            damaged[at] ^= 1;
            fs::write(&path, damaged).unwrap();
            assert!(edit_tags(&path, &edit).is_err());
            assert_eq!(fs::read(&path).unwrap(), damaged);
        }
        fs::remove_dir_all(dir).unwrap();
    }

    /// Главы, вложенные на тысячи уровней: правка тега отказывает ошибкой, а не роняет процесс (стек, память).
    #[test]
    fn deeply_nested_chapters_refuse_edit_without_crash() {
        fn chap(inner: &[u8]) -> Vec<u8> {
            let mut payload = b"ch\0".to_vec();
            payload.extend_from_slice(&[0; 16]);
            payload.extend_from_slice(inner);
            let mut frame = b"CHAP".to_vec();
            frame.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            frame.extend_from_slice(&[0, 0]);
            frame.extend_from_slice(&payload);
            frame
        }
        let mut nested = Vec::new();
        for _ in 0..8000 {
            nested = chap(&nested);
        }
        let len = nested.len();
        let mut file = b"ID3\x03\x00\x00".to_vec();
        file.extend((0..4).rev().map(|i| ((len >> (7 * i)) & 0x7F) as u8));
        file.extend_from_slice(&nested);
        // Кадр mp3 тишины следом
        file.extend_from_slice(&[0xFF, 0xFB, 0x90, 0x64]);
        file.extend(std::iter::repeat_n(0u8, 413));
        let path = std::env::temp_dir().join(format!("pereliv-deep-{}.mp3", std::process::id()));
        std::fs::write(&path, &file).unwrap();
        assert!(crate::info::read_info(&path).is_err());
        let edit = Edit { title: Some("Новое".into()), ..Edit::default() };
        assert!(write_tags(&path, &edit).is_err());
        let _ = std::fs::remove_file(&path);
    }

    /// None без ffmpeg — только с PERELIV_SKIP_FFMPEG ([crate::no_ffmpeg]), иначе падение.
    fn make(dir: &Path, ext: &str) -> Option<PathBuf> {
        let path = dir.join(format!("тон.{ext}"));
        let ok = Command::new("ffmpeg")
            .args(["-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=2"])
            .args(["-ac", "2", "-metadata", "title=Тон"])
            .args(match ext {
                "m4a" => vec!["-c:a", "aac"],
                "mp4" => vec!["-c:a", "aac", "-movflags", "+faststart"],
                "oga" => vec!["-c:a", "flac", "-f", "ogg"],
                "ogg" => vec!["-c:a", "libvorbis"],
                "opus" => vec!["-c:a", "libopus"],
                _ => vec![],
            })
            .arg(&path)
            .status()
            .is_ok_and(|s| s.success());
        if !ok || !path.metadata().is_ok_and(|m| m.len() > 0) {
            crate::no_ffmpeg(ext);
            return None;
        }
        // Как будто файл лежит давно: иначе запись откажется (только что менялся)
        let old = SystemTime::now() - Duration::from_secs(3600);
        File::options().write(true).open(&path).unwrap().set_modified(old).unwrap();
        Some(path)
    }

    fn dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("pereliv-tags-{name}-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn file_changed_during_the_write_is_not_overwritten() {
        let dir = dir("during");
        let Some(made) = make(&dir, "flac") else { return };
        // Своё имя: тесты идут разом, а крючок общий
        let path = dir.join("во-время-записи.flac");
        fs::rename(&made, &path).unwrap();
        let name = path.file_name().unwrap().to_owned();
        let before = fs::read(&path).unwrap();
        // Другая программа переписала файл той же длины (время другое) — пока шла запись копии
        *BEFORE_SWAP.lock().unwrap() = Some(Box::new(move |p: &Path| {
            if p.file_name() == Some(&name) {
                File::options().write(true).open(p).unwrap().set_modified(SystemTime::now() - Duration::from_secs(60)).unwrap();
            }
        }));
        let result = write_track_gain(&path, -3.0);
        *BEFORE_SWAP.lock().unwrap() = None;
        assert!(matches!(result, Err(TagError::Busy)), "{result:?}");
        assert_eq!(fs::read(&path).unwrap(), before, "чужое не затёрто");
        let name = path.file_name().unwrap().to_owned();
        let old = fs::metadata(&path).unwrap();
        *BEFORE_SWAP.lock().unwrap() = Some(Box::new(move |p| {
            if p.file_name() == Some(&name) {
                let new = p.with_extension("new");
                fs::copy(p, &new).unwrap();
                File::open(&new).unwrap().set_modified(fs::metadata(p).unwrap().modified().unwrap()).unwrap();
                fs::rename(new, p).unwrap();
            }
        }));
        let result = write_track_gain(&path, -3.0);
        *BEFORE_SWAP.lock().unwrap() = None;
        assert!(matches!(result, Err(TagError::Busy)), "{result:?}");
        assert_ne!(fs::metadata(&path).unwrap().ino(), old.ino());
        assert_eq!(fs::read(&path).unwrap(), before);
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 1, "копия убрана");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn group_of_the_file_stays() {
        let groups = String::from_utf8(Command::new("id").arg("-G").output().unwrap().stdout).unwrap();
        let mine = unsafe { libc_getgid() };
        let Some(other) = groups.split_whitespace().filter_map(|g| g.parse::<u32>().ok()).find(|&g| g != mine) else {
            eprintln!("второй группы нет — проверка группы пропущена");
            return;
        };
        let dir = dir("group");
        let Some(path) = make(&dir, "flac") else { return };
        std::os::unix::fs::chown(&path, None, Some(other)).unwrap();
        settle(&path);
        write_track_gain(&path, -2.0).unwrap();
        assert_eq!(fs::metadata(&path).unwrap().gid(), other);
        fs::remove_dir_all(&dir).unwrap();
    }

    unsafe extern "C" {
        #[link_name = "getgid"]
        fn libc_getgid() -> u32;
    }

    #[test]
    fn not_an_mp3_under_mp3_name_is_refused_untouched() {
        let dir = dir("notmp3");
        let Some(flac) = make(&dir, "flac") else { return };
        let path = dir.join("не-тот.mp3");
        fs::rename(&flac, &path).unwrap();
        let before = fs::read(&path).unwrap();
        let refused = write_track_gain(&path, -2.0).unwrap_err().to_string();
        assert!(refused.contains("это не mp3"), "{refused}");
        assert_eq!(fs::read(&path).unwrap(), before);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn old_id3v1_follows_ascii_edits_and_drops_the_rest() {
        let dir = dir("v1edit");
        let path = dir.join("старый.mp3");
        let ok = Command::new("ffmpeg")
            .args(["-v", "error", "-y", "-f", "lavfi", "-i", "sine=d=2", "-c:a", "libmp3lame", "-write_id3v2", "0"])
            .arg(&path)
            .status()
            .is_ok_and(|s| s.success());
        if !ok {
            return crate::no_ffmpeg("v1edit");
        }
        let mut v1 = b"TAG".to_vec();
        for field in [&b"Old Song"[..], b"Old Artist", b"Old Album"] {
            v1.extend(field.iter().copied().chain(std::iter::repeat(0)).take(30));
        }
        v1.extend_from_slice(b"1999");
        v1.extend([0; 30]);
        v1.push(255);
        let mut file = fs::read(&path).unwrap();
        file.extend(&v1);
        fs::write(&path, file).unwrap();
        settle(&path);
        let tail = |p: &Path| {
            let b = fs::read(p).unwrap();
            b[b.len() - 128..].to_vec()
        };
        write_tags(&path, &Edit { title: Some("New".into()), year: Some("2001".into()), ..Edit::default() }).unwrap();
        let t = tail(&path);
        assert_eq!(&t[3..6], b"New");
        assert_eq!(&t[33..43], b"Old Artist", "нетронутое на месте");
        assert_eq!(&t[63..72], b"Old Album");
        assert_eq!(&t[93..97], b"2001");
        settle(&path);
        write_tags(&path, &Edit { artist: Some("Кино".into()), album: Some("Звезда".into()), ..Edit::default() }).unwrap();
        let t = tail(&path);
        assert!(t[33..63].iter().all(|&b| b == 0) && t[63..93].iter().all(|&b| b == 0), "не-ASCII — пусто, не прежнее");
        assert_eq!(&t[3..6], b"New");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn wav_with_an_odd_chunk_keeps_it_and_the_sound() {
        let dir = dir("oddwav");
        let path = dir.join("нечёт.wav");
        crate::wav::write_wav(&path, 8000, &vec![0.25; 8000 * 2]);
        let mut b = fs::read(&path).unwrap();
        let data = b.windows(4).position(|w| w == b"data").unwrap();
        b.splice(data..data, b"odd \x03\0\0\0xyz\0".iter().copied());
        let riff = (b.len() - 8) as u32;
        b[4..8].copy_from_slice(&riff.to_le_bytes());
        fs::write(&path, &b).unwrap();
        settle(&path);
        let before = crate::decode::fingerprint(&path).unwrap();
        write_tags(&path, &Edit { title: Some("Нечёт".into()), ..Edit::default() }).unwrap();
        assert_eq!(crate::decode::fingerprint(&path).unwrap(), before);
        let after = fs::read(&path).unwrap();
        assert!(after.windows(12).any(|w| w == b"odd \x03\0\0\0xyz\0"), "чужой блок с добивкой цел");
        assert_eq!(crate::info::read_info(&path).unwrap().title.as_deref(), Some("Нечёт"));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn gain_is_written_and_the_rest_survives() {
        for ext in ["flac", "mp3", "m4a", "mp4", "ogg", "opus", "wav", "aiff"] {
            let dir = dir(ext);
            let Some(path) = make(&dir, ext) else { continue };
            let frames = Reader::open(&path).unwrap().frames;
            write_track_gain(&path, -4.25).unwrap_or_else(|e| panic!("{ext}: {e}"));
            let reader = Reader::open(&path).unwrap();
            assert_eq!(reader.tag_gain_db, Some(-4.25), "{ext}");
            if ext == "opus" {
                // R128 по стандарту Opus: (−4,25 − 5) · 256
                let bytes = fs::read(&path).unwrap();
                assert!(bytes.windows(21).any(|w| w == b"R128_TRACK_GAIN=-2368"), "opus: R128");
            }
            assert_eq!(reader.frames, frames, "{ext}: длина");
            let info = crate::info::read_info(&path).unwrap();
            assert_eq!(info.title.as_deref(), Some("Тон"), "{ext}: прежние теги на месте");
            let old = File::options().write(true).open(&path).unwrap();
            old.set_modified(SystemTime::now() - Duration::from_secs(3600)).unwrap();
            write_track_gain(&path, 1.5).unwrap();
            assert_eq!(Reader::open(&path).unwrap().tag_gain_db, Some(1.5), "{ext}");
            assert_eq!(fs::read_dir(&dir).unwrap().count(), 1, "{ext}");
            fs::remove_dir_all(&dir).unwrap();
        }
    }

    fn jpeg(size: u32) -> Vec<u8> {
        let img = image::RgbImage::from_fn(size, size, |x, y| image::Rgb([(x * 20) as u8, (y * 20) as u8, 128]));
        let mut out = std::io::Cursor::new(Vec::new());
        img.write_to(&mut out, image::ImageFormat::Jpeg).unwrap();
        out.into_inner()
    }

    fn settle(path: &Path) {
        File::options().write(true).open(path).unwrap().set_modified(SystemTime::now() - Duration::from_secs(3600)).unwrap();
    }

    #[test]
    #[ignore = "PERELIV_WV_TEST — два синтетических стереофайла 44,1 кГц и пары .wv + .wvc"]
    fn hybrid_wavpack_corrects_and_preserves_samples() {
        let fixtures = PathBuf::from(std::env::var_os("PERELIV_WV_TEST").unwrap());
        for bits in [16, 24] {
            let dir = dir(&format!("hybrid-{bits}"));
            let path = dir.join("Пара.wv");
            let fix = path.with_extension("wvc");
            let src = fixtures.join(format!("ramp{bits}.wav"));
            let hash = crate::decode::fingerprint(&src).unwrap();
            fs::copy(src.with_extension("wv"), &path).unwrap();
            assert_ne!(crate::decode::fingerprint(&path).unwrap(), hash);
            fs::copy(src.with_extension("wvc"), &fix).unwrap();
            let original = fs::read(&fix).unwrap();
            assert_eq!(crate::decode::fingerprint(&path).unwrap(), hash);
            let edit = Edit { title: Some("Коррекция".into()), cover: Some(Some(jpeg(16))), ..Edit::default() };
            edit_tags(&path, &edit).unwrap();
            assert_eq!(crate::decode::fingerprint(&path).unwrap(), hash);
            assert_eq!(fs::read(&fix).unwrap(), original);
            let mut reader = Reader::open(&path).unwrap();
            let mut reference = Reader::open(&src).unwrap();
            let mut pcm = Vec::new();
            while reference.read(&mut pcm).unwrap() {}
            for offset in [44100, 13, 88200, 0] {
                reader.seek(offset as f64 / 44100.).unwrap();
                let mut out = Vec::new();
                while reader.read(&mut out).unwrap() {}
                assert_eq!(out.len(), pcm.len() - offset * 2);
                assert!(out == pcm[offset * 2..]);
            }
            fs::remove_dir_all(dir).unwrap();
        }
    }

    #[test]
    fn legacy_seek_matches_sequential_pcm() {
        let dir = dir("legacy-seek");
        // Стерео, 8 кГц, 12000 кадров. Эталонные APE сжаты mac -c2000.
        for bits in [16, 24] {
            let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(format!("tests/data/short{bits}.ape"));
            let expected: Vec<f32> = (0..24000i32).map(|i| ((i * 751) << (32 - bits)) as f32 / 2147483648.).collect();
            check(&path, &expected, &[8000, 29, 0, 11997]);
        }
        for codec in ["wmav1", "wmav2"] {
            let path = dir.join(format!("{codec}.wma"));
            let ok = Command::new("ffmpeg").args(["-v", "error", "-f", "lavfi", "-i",
                "anoisesrc=seed=42:duration=4", "-ac", "2", "-ar", "44100", "-c:a", codec])
                .arg(&path).status().is_ok_and(|s| s.success());
            if !ok { crate::no_ffmpeg(codec); continue; }
            let mut reader = Reader::open(&path).unwrap();
            let mut pcm = Vec::new();
            while reader.read(&mut pcm).unwrap() {}
            assert!(pcm.len() > 3 * 44100 * 2);
            check(&path, &pcm, &[93741, 13, 0, 25000]);
        }
        fs::remove_dir_all(dir).unwrap();

        fn check(path: &Path, expected: &[f32], offsets: &[usize]) {
            let mut reader = Reader::open(path).unwrap();
            for &offset in offsets {
                reader.seek(offset as f64 / reader.rate as f64).unwrap();
                let mut out = Vec::new();
                while reader.read(&mut out).unwrap() {}
                assert_eq!(out.len(), expected.len() - offset * 2, "{path:?} {offset}");
                assert!(out == expected[offset * 2..], "{path:?} {offset}");
            }
        }
    }

    #[test]
    fn large_cover_preserves_other_tags_and_external_decode() {
        let dir = dir("legacy-art");
        let cover = jpeg(768);
        assert!(cover.len() > u16::MAX as usize);
        let marker = "Album artist #17";
        let Some(wma) = make(&dir, "wma") else { return };
        let ape = dir.join("test.ape");
        let mut bytes = include_bytes!("../../tests/data/short16.ape").to_vec();
        // Посторонний текстовый элемент APEv2, только footer.
        let mut item = (marker.len() as u32).to_le_bytes().to_vec();
        item.extend_from_slice(b"\0\0\0\0Album Artist\0");
        item.extend_from_slice(marker.as_bytes());
        bytes.extend_from_slice(&item);
        bytes.extend_from_slice(b"APETAGEX");
        for n in [2000u32, 32 + item.len() as u32, 1, 0, 0, 0] {
            bytes.extend_from_slice(&n.to_le_bytes());
        }
        fs::write(&ape, bytes).unwrap();
        let other = dir.join("other.wma");
        assert!(Command::new("ffmpeg").args(["-v", "error", "-i"]).arg(wma)
            .args(["-c", "copy", "-metadata", &format!("album_artist={marker}")])
            .arg(&other).status().unwrap().success());
        for path in [ape, other] {
            let decode = || {
                let output = Command::new("ffmpeg").args(["-v", "error", "-i"]).arg(&path)
                    .args(["-map", "0:a:0", "-f", "s32le", "-"]).output().unwrap();
                assert!(output.status.success() && !output.stdout.is_empty());
                output.stdout
            };
            let original = decode();
            let duration = read_info(&path).unwrap().seconds.unwrap();
            assert_eq!(read_info(&path).unwrap().album_artist.as_deref(), Some(marker));
            for art in [Some(cover.clone()), Some(jpeg(32)), None] {
                let edit = Edit { genre: Some("Рок".into()), cover: Some(art.clone()), ..Edit::default() };
                edit_tags(&path, &edit).unwrap_or_else(|e| panic!("{path:?}: {e}"));
                assert_eq!(read_info(&path).unwrap().album_artist.as_deref(), Some(marker));
                assert!(crate::info::read_cover(&path).unwrap().map(|pair| pair.0) == art);
                assert_eq!(read_info(&path).unwrap().seconds, Some(duration));
                assert!(decode() == original);
            }
        }
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn new_formats_edit_and_seek() {
        for ext in ["ape", "wma", "wv", "mp2", "aac", "mp1", "oga", "flac", "mp3", "m4a", "ogg", "opus", "wav", "aiff"] {
            let dir = dir(&format!("tags-{ext}"));
            let path = if ext == "ape" {
                let path = dir.join("Копия.ape");
                fs::write(&path, include_bytes!("../../tests/data/short24.ape")).unwrap();
                path
            } else if ext == "mp1" {
                // MPEG-1 Layer I, 128 кбит/с, 44,1 кГц, пустое распределение битов.
                let path = dir.join("silence.mp1");
                let mut frame = [0u8; 136];
                frame[..4].copy_from_slice(&[0xff, 0xff, 0x40, 0]);
                fs::write(&path, frame.repeat(230)).unwrap();
                path
            } else {
                let Some(path) = make(&dir, ext) else { continue };
                path
            };
            let original = crate::decode::fingerprint(&path).unwrap();
            let copy = dir.join("replacement.audio");
            let cover = jpeg(16);
            let edit = Edit {
                title: Some("Свет".into()), artist: Some("Кто-то".into()), album: Some("Альбом".into()),
                year: Some("2026".into()), genre: Some("Jazz".into()), gain: Some("-3.00 dB".into()),
                cover: Some(Some(cover.clone())),
            };
            edit_copy_if(&path, &copy, &edit, |_| true).unwrap_or_else(|e| panic!("{ext}: {e}"));
            assert_eq!(crate::info::read_cover(&copy).unwrap().unwrap().0, cover, "{ext}");
            fs::rename(copy, &path).unwrap();
            assert_eq!(crate::decode::fingerprint(&path).unwrap(), original);
            let mut reader = Reader::open(&path).unwrap();
            let mut out = Vec::new();
            reader.seek(1.0).unwrap();
            assert!(reader.read(&mut out).unwrap() && !out.is_empty());
            reader.seek(0.0).unwrap();
            assert!(reader.read(&mut out).unwrap());
            edit_tags(&path, &Edit { title: Some("Новое".into()), ..Edit::default() }).unwrap();
            assert_eq!(read_info(&path).unwrap().artist.as_deref(), Some("Кто-то"));
            assert_eq!(crate::info::read_cover(&path).unwrap().unwrap().0, cover);
            let clear = Edit {
                title: Some(String::new()), artist: Some(String::new()), album: Some(String::new()),
                year: Some(String::new()), genre: Some(String::new()), gain: Some(String::new()), cover: Some(None),
            };
            edit_tags(&path, &clear).unwrap_or_else(|e| panic!("{ext}: {e}"));
            assert_eq!(crate::decode::fingerprint(&path).unwrap(), original);
            fs::remove_dir_all(dir).unwrap();
        }
    }

    #[test]
    fn fields_and_cover_are_written_only_where_touched() {
        for ext in ["flac", "mp3", "m4a", "mp4", "ogg", "opus", "wav", "aiff"] {
            let dir = dir(&format!("edit-{ext}"));
            let Some(path) = make(&dir, ext) else { continue };
            let frames = Reader::open(&path).unwrap().frames;
            let cover = jpeg(16);
            let edit = Edit {
                artist: Some("Кто-то".into()),
                album: Some("Альбом «Ё»".into()),
                year: Some("1999".into()),
                cover: Some(Some(cover.clone())),
                ..Edit::default()
            };
            write_tags(&path, &edit).unwrap_or_else(|e| panic!("{ext}: {e}"));
            let info = crate::info::read_info(&path).unwrap();
            assert_eq!(info.title.as_deref(), Some("Тон"), "{ext}: нетронутое на месте");
            assert_eq!(info.artist.as_deref(), Some("Кто-то"), "{ext}");
            assert_eq!(info.album.as_deref(), Some("Альбом «Ё»"), "{ext}");
            assert_eq!(info.year.as_deref(), Some("1999"), "{ext}");
            assert_eq!(crate::info::read_cover(&path).unwrap().map(|c| c.0), Some(cover), "{ext}");
            assert_eq!(Reader::open(&path).unwrap().frames, frames, "{ext}: длина");

            settle(&path);
            let edit = Edit { title: Some(String::new()), cover: Some(None), gain: Some("-2.00 dB".into()), ..Edit::default() };
            write_tags(&path, &edit).unwrap_or_else(|e| panic!("{ext}: {e}"));
            let info = crate::info::read_info(&path).unwrap();
            assert_eq!(info.title, None, "{ext}");
            assert!(!info.has_cover, "{ext}");
            assert_eq!(info.artist.as_deref(), Some("Кто-то"), "{ext}");
            assert_eq!(info.gain_db, Some(-2.0), "{ext}");
            assert_eq!(fs::read_dir(&dir).unwrap().count(), 1, "{ext}: временных копий нет");
            fs::remove_dir_all(&dir).unwrap();
        }
    }

    #[test]
    fn id3v23_gets_utf16_text_and_keeps_its_version() {
        let dir = dir("v23");
        let path = dir.join("тон.mp3");
        let ok = Command::new("ffmpeg")
            .args(["-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=2", "-id3v2_version", "3"])
            .args(["-metadata", "title=Тон"])
            .arg(&path)
            .status()
            .is_ok_and(|s| s.success());
        if !ok {
            crate::no_ffmpeg("ID3v2.3");
            return;
        }
        settle(&path);
        assert_eq!(fs::read(&path).unwrap()[3], 3);
        write_tags(&path, &Edit { artist: Some("Дора".into()), year: Some("2021".into()), ..Edit::default() }).unwrap();
        let info = crate::info::read_info(&path).unwrap();
        assert_eq!((info.title.as_deref(), info.artist.as_deref(), info.year.as_deref()), (Some("Тон"), Some("Дора"), Some("2021")));
        assert_eq!(fs::read(&path).unwrap()[3], 3, "версия тега прежняя");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn replacing_a_cover_keeps_the_other_pictures() {
        let dir = dir("cover-kinds");
        let Some(path) = make(&dir, "flac") else { return };
        let kinds = |path: &Path| {
            let b = fs::read(path).unwrap();
            let (mut at, mut out) = (4, Vec::new());
            loop {
                let len = u32::from_be_bytes([0, b[at + 1], b[at + 2], b[at + 3]]) as usize;
                if b[at] & 0x7F == 6 {
                    out.push(b[at + 7]);
                }
                if b[at] & 0x80 != 0 {
                    return out;
                }
                at += 4 + len;
            }
        };
        let mut back = flac_picture(&jpeg(8)).unwrap();
        back[3] = 4;
        let mut file = fs::read(&path).unwrap();
        file.splice(4..4, [&[6u8][..], &(back.len() as u32).to_be_bytes()[1..], &back].concat());
        fs::write(&path, file).unwrap();
        settle(&path);
        edit_tags(&path, &Edit { cover: Some(Some(jpeg(9))), ..Default::default() }).unwrap();
        let mut left = kinds(&path);
        left.sort();
        assert_eq!(left, [3, 4]);
        settle(&path);
        edit_tags(&path, &Edit { cover: Some(None), ..Default::default() }).unwrap();
        assert!(kinds(&path).is_empty());
        // Три «другие»: уходит только первая (её показывали), две остаются; рядом с передней «другие» целы
        for (before, after) in [(&[0u8, 0, 0][..], vec![0u8, 0, 3]), (&[3, 0][..], vec![0, 3])] {
            let mut file = fs::read(&path).unwrap();
            for &kind in before.iter().rev() {
                let mut picture = flac_picture(&jpeg(8)).unwrap();
                picture[3] = kind;
                file.splice(4..4, [&[6u8][..], &(picture.len() as u32).to_be_bytes()[1..], &picture].concat());
            }
            fs::write(&path, file).unwrap();
            settle(&path);
            edit_tags(&path, &Edit { cover: Some(Some(jpeg(9))), ..Default::default() }).unwrap();
            let mut left = kinds(&path);
            left.sort();
            assert_eq!(left, after, "{before:?}");
            settle(&path);
            edit_tags(&path, &Edit { cover: Some(None), ..Default::default() }).unwrap();
        }
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn file_open_for_writing_by_a_copier_is_not_replaced() {
        let dir = dir("copier");
        let Some(path) = make(&dir, "flac") else { return };
        use std::{io::BufRead, process::Stdio};

        let mut copier = Command::new("sh")
            .args(["-c", "exec 3>>\"$1\"; echo ready; exec sleep 30", "sh"])
            .arg(&path)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut ready = String::new();
        std::io::BufReader::new(copier.stdout.take().unwrap()).read_line(&mut ready).unwrap();
        assert_eq!(ready.trim_end(), "ready");
        assert!(written_elsewhere(&path));
        assert!(matches!(write_track_gain(&path, -3.0), Err(TagError::Busy)));
        copier.kill().unwrap();
        copier.wait().unwrap();
        assert!(!written_elsewhere(&path));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn mount_kind_is_the_longest_mount_point() {
        let info = "22 1 0:21 / / rw - btrfs /dev/sda2 rw\n\
                    90 22 8:17 / /run/media/t/Диск\\040D rw - fuseblk /dev/sdb1 rw\n\
                    91 22 0:50 / /run/media rw - tmpfs tmpfs rw\n";
        assert_eq!(kind_in(info, Path::new("/run/media/t/Диск D/a.mp3")).as_deref(), Some("fuseblk"));
        assert_eq!(kind_in(info, Path::new("/run/media/x.mp3")).as_deref(), Some("tmpfs"));
        assert_eq!(kind_in(info, Path::new("/home/a.mp3")).as_deref(), Some("btrfs"));
    }

    #[test]
    fn path_too_long_for_the_copy_refuses_in_russian() {
        let long = format!("/tmp/{}/a.mp3", "п".repeat(2040));
        let Err(TagError::Failed(why)) = write_tags(Path::new(&long), &Edit::default()) else { panic!("должен быть отказ") };
        assert!(why.contains("слишком длинный"), "{why}");
    }

    #[test]
    fn room_refuses_more_than_free_memory() {
        let free = available_memory().expect("Linux: MemAvailable есть");
        assert!(room((free / 2) as usize).is_err());
        assert!(room(1 << 20).is_ok());
    }

    #[test]
    fn replaced_pictures_are_the_front_or_the_first_other() {
        assert_eq!(replaced_pictures(&[Some(0), Some(0), Some(0)]), [true, false, false]);
        assert_eq!(replaced_pictures(&[Some(3), Some(0)]), [true, false]);
        assert_eq!(replaced_pictures(&[Some(4), Some(0), Some(3)]), [false, false, true]);
        assert_eq!(replaced_pictures(&[Some(4)]), [false]);
        assert_eq!(replaced_pictures(&[None, Some(0)]), [true, false]);
    }

    #[test]
    fn symlink_stays_a_link_and_hard_link_is_refused() {
        let dir = dir("links");
        let Some(path) = make(&dir, "flac") else { return };
        let link = dir.join("ссылка.flac");
        std::os::unix::fs::symlink(&path, &link).unwrap();
        edit_tags(&link, &Edit { title: Some("Новое".into()), ..Default::default() }).unwrap();
        assert!(fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
        assert_eq!(crate::info::read_info(&path).unwrap().title.as_deref(), Some("Новое"));
        fs::hard_link(&path, dir.join("вторая.flac")).unwrap();
        assert!(edit_tags(&path, &Edit { title: Some("Ещё".into()), ..Default::default() }).is_err());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn long_file_name_is_writable() {
        let dir = dir("long-name");
        let Some(path) = make(&dir, "flac") else { return };
        let long = dir.join(format!("{}.flac", "я".repeat(120)));
        fs::rename(&path, &long).unwrap();
        edit_tags(&long, &Edit { title: Some("Длинное".into()), ..Default::default() }).unwrap();
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn wav_named_mp3_is_refused() {
        let dir = dir("fake-mp3");
        let Some(wav) = make(&dir, "wav") else { return };
        let path = dir.join("обман.mp3");
        fs::rename(&wav, &path).unwrap();
        let before = fs::read(&path).unwrap();
        assert!(edit_tags(&path, &Edit { title: Some("x".into()), ..Default::default() }).is_err());
        assert_eq!(fs::read(&path).unwrap(), before);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn id3v1_follows_the_edit() {
        let dir = dir("id3v1");
        let Some(path) = make(&dir, "mp3") else { return };
        let mut b = fs::read(&path).unwrap();
        let mut v1 = [0u8; 128];
        v1[..3].copy_from_slice(b"TAG");
        v1[3..8].copy_from_slice(b"OldV1");
        b.extend_from_slice(&v1);
        fs::write(&path, b).unwrap();
        settle(&path);
        edit_tags(&path, &Edit { title: Some("".into()), ..Default::default() }).unwrap();
        let b = fs::read(&path).unwrap();
        assert!(b[b.len() - 125..b.len() - 95].iter().all(|&c| c == 0));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn hopeless_comment_count_is_refused_without_allocating() {
        let mut body = 0u32.to_le_bytes().to_vec();
        body.extend_from_slice(&u32::MAX.to_le_bytes());
        assert!(with_comments(&body, &[("TITLE", "x")]).is_none());
    }

    #[test]
    fn picture_kind_reads_from_base64() {
        // 00 00 00 04 00 00 и 00 00 00 03 00 00
        assert_eq!(base64_kind(b"=AAAABAAA"), Some(4));
        assert_eq!(base64_kind(b"=AAAAAwAA"), Some(3));
        assert_eq!(base64_kind(b"=AA"), None);
    }

    #[test]
    fn flac_comments_keep_their_order() {
        let block = |items: &[&str]| {
            let mut b = Vec::new();
            b.extend_from_slice(&3u32.to_le_bytes());
            b.extend_from_slice(b"enc");
            b.extend_from_slice(&(items.len() as u32).to_le_bytes());
            for item in items {
                b.extend_from_slice(&(item.len() as u32).to_le_bytes());
                b.extend_from_slice(item.as_bytes());
            }
            b
        };
        let before = block(&["ARTIST=дора", "ARTIST=МЭЙБИ БЭЙБИ", "replaygain_track_gain=-10 dB", "TITLE=Барбисайз"]);
        let after = with_comments(&before, &[(KEY, "-5.70 dB")]).unwrap();
        assert_eq!(
            after,
            block(&["ARTIST=дора", "ARTIST=МЭЙБИ БЭЙБИ", "TITLE=Барбисайз", "REPLAYGAIN_TRACK_GAIN=-5.70 dB"])
        );
        assert_eq!(with_comments(&before[..10], &[("X", "1")]), None, "обрывок — отказ, а не порча");
    }

    #[test]
    fn fresh_and_read_only_files_are_left_alone() {
        let dir = dir("guard");
        let Some(path) = make(&dir, "flac") else { return };
        let bytes = fs::read(&path).unwrap();
        File::options().write(true).open(&path).unwrap().set_modified(SystemTime::now()).unwrap();
        assert!(matches!(write_track_gain(&path, -3.0), Err(TagError::Busy)));
        File::options().write(true).open(&path).unwrap()
            .set_modified(SystemTime::now() - Duration::from_secs(3600)).unwrap();
        let mut perms = fs::metadata(&path).unwrap().permissions();
        perms.set_readonly(true);
        fs::set_permissions(&path, perms.clone()).unwrap();
        assert!(matches!(write_track_gain(&path, -3.0), Err(TagError::ReadOnly)));
        assert_eq!(fs::read(&path).unwrap(), bytes, "файл не тронут");
        #[allow(clippy::permissions_set_readonly_false)]
        perms.set_readonly(false);
        fs::set_permissions(&path, perms).unwrap();
        assert!(matches!(write_track_gain(Path::new("/нет/файла.caf"), 0.0), Err(TagError::Unsupported)));
        assert!(matches!(write_track_gain(Path::new("/нет/файла.mid"), 0.0), Err(TagError::Unsupported)));
        for ext in ["ape", "wma"] { assert!(supports_write(&path.with_extension(ext))); }
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn year_replaces_old_year_field_too() {
        for ext in ["ogg", "opus", "flac"] {
            let dir = dir(&format!("year-{ext}"));
            let path = dir.join(format!("тон.{ext}"));
            let ok = Command::new("ffmpeg")
                .args(["-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=1"])
                .args(["-metadata", "title=Тон", "-metadata", "YEAR=1990"])
                .args(match ext {
                    "ogg" => vec!["-c:a", "libvorbis"],
                    "opus" => vec!["-c:a", "libopus"],
                    _ => vec![],
                })
                .arg(&path)
                .status()
                .is_ok_and(|s| s.success());
            if !ok {
                crate::no_ffmpeg(ext);
                continue;
            }
            settle(&path);
            assert_eq!(crate::info::read_info(&path).unwrap().year.as_deref(), Some("1990"), "{ext}: до");
            write_tags(&path, &Edit { year: Some("2005".into()), ..Edit::default() })
                .unwrap_or_else(|e| panic!("{ext}: {e}"));
            assert_eq!(crate::info::read_info(&path).unwrap().year.as_deref(), Some("2005"), "{ext}");
            let bytes = fs::read(&path).unwrap();
            assert!(!bytes.windows(5).any(|w| w.eq_ignore_ascii_case(b"YEAR=")), "{ext}: старое YEAR убрано");
            fs::remove_dir_all(&dir).unwrap();
        }
    }

    /// WAV без ID3, теги только в INFO (ffmpeg, рипперы): читаются до первой записи.
    #[test]
    fn wav_info_is_read_without_id3() {
        let dir = dir("wav-info");
        let path = dir.join("тон.wav");
        let ok = Command::new("ffmpeg")
            .args(["-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=1"])
            .args(["-metadata", "title=Тон", "-metadata", "artist=Кто-то", "-metadata", "album=Альбом"])
            .args(["-metadata", "date=1999", "-metadata", "genre=Поп"])
            .arg(&path)
            .status()
            .is_ok_and(|s| s.success());
        if !ok {
            crate::no_ffmpeg("WAV INFO");
            return;
        }
        let bytes = fs::read(&path).unwrap();
        assert!(bytes.windows(4).any(|w| w == b"INFO") && !bytes.windows(4).any(|w| w.eq_ignore_ascii_case(b"id3 ")));
        let info = crate::info::read_info(&path).unwrap();
        assert_eq!(info.title.as_deref(), Some("Тон"));
        assert_eq!(info.artist.as_deref(), Some("Кто-то"));
        assert_eq!(info.album.as_deref(), Some("Альбом"));
        assert_eq!(info.year.as_deref(), Some("1999"));
        assert_eq!(info.genre.as_deref(), Some("Поп"));
        // После записи прежнее название не остаётся в INFO: другие программы читают его оттуда
        edit_tags(&path, &Edit { title: Some("Новое".into()), ..Default::default() }).unwrap();
        let bytes = fs::read(&path).unwrap();
        assert!(!bytes.windows(4).any(|w| w == b"INAM"));
        assert!(!bytes.windows("Тон".len()).any(|w| w == "Тон".as_bytes()));
        let info = crate::info::read_info(&path).unwrap();
        assert_eq!(info.title.as_deref(), Some("Новое"));
        assert_eq!(info.artist.as_deref(), Some("Кто-то"));
        assert_eq!(info.genre.as_deref(), Some("Поп"));
        fs::remove_dir_all(&dir).unwrap();
    }
}
