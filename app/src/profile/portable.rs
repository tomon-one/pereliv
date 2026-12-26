use super::{Profile, atomic};
use crate::{Changes, Session};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Error, ErrorKind, Result, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

const MARKER: &str = "портативный.txt";
const OWN: &str = ".pereliv-portable";
const BACK: &str = ".pereliv-back";
const COPYING: &str = ".pereliv-copying";

impl Session {
    /// beside — папка исполняемого файла или своего AppImage. Переключение со следующего запуска.
    pub fn set_portable(beside: &Path, on: bool) -> Result<()> {
        let marker = beside.join(MARKER);
        if on {
            if marker.try_exists()? {
                if marker.is_file() { return Ok(()); }
                return Err(Error::other(crate::i18n::tr("Вместо портативный.txt найдена папка")));
            }
            atomic(beside, MARKER, |out| writeln!(out,
                "{}", crate::i18n::tr("«Перелив» хранит память в папке «данные» рядом с плеером.\nУдалите этот файл, чтобы вернуть память в систему при следующем запуске.")))
        } else {
            remove_marker(&marker)
        }
    }

    pub fn open_desktop(folder: &Path, system: &Path, beside: &Path) -> Result<(Self, Option<String>)> {
        Self::open_desktop_with(folder, system, beside, |_| {})
    }

    pub(crate) fn open_desktop_with(
        folder: &Path, system: &Path, beside: &Path, ready: impl FnOnce(&Profile),
    ) -> Result<(Self, Option<String>)> {
        let (profile, warning) = Profile::desktop(system, beside)?;
        ready(&profile);
        Ok((Self::start_inner(folder, Some(profile), Changes::default(), crate::Startup::Desktop)?, warning))
    }
}

fn remove_marker(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        result => result,
    }
}

fn copy_tree(from: &Path, to: &Path) -> Result<()> {
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        let name = entry.file_name();
        let name = name.to_str().ok_or_else(|| Error::other(crate::i18n::tr("Неверная кодировка имени в профиле")))?;
        if matches!(name, OWN | BACK | COPYING | ".pereliv.lock") || name.ends_with(".tmp") { continue; }
        if kind.is_dir() {
            let dest = to.join(name);
            if !dest.try_exists()? { fs::DirBuilder::new().mode(0o700).create(&dest)?; }
            if !dest.symlink_metadata()?.is_dir() { return Err(Error::other(crate::i18n::taken(name))); }
            copy_tree(&entry.path(), &dest)?;
        } else if kind.is_file() {
            let mut input = OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW).open(entry.path())?;
            atomic(to, name, |out| io::copy(&mut input, out).map(|_| ()))?;
        }
    }
    File::open(to)?.sync_all()
}

impl Profile {
    // Первый запуск «Блика». Старый профиль остаётся на месте для отката.
    fn import_legacy(system: &Path) -> Result<()> {
        if system.file_name().is_none_or(|n| n != "ru.pereliv.blik") || system.try_exists()? {
            return Ok(());
        }
        let legacy = system.with_file_name("ru.pereliv.pereliv");
        if legacy.is_symlink() || !["state.json", "lists.json"].iter().any(|name| legacy.join(name).is_file()) {
            return Ok(());
        }
        let _old = Self::lock(&legacy)?;
        let part = system.with_file_name(format!(".blik-{:x}.part", fastrand::u64(..)));
        fs::DirBuilder::new().mode(0o700).create(&part)?;
        copy_tree(&legacy, &part).and_then(|_| fs::rename(&part, system))
            .inspect_err(|_| { let _ = fs::remove_dir_all(&part); })?;
        File::open(system.parent().unwrap())?.sync_all()
    }

    fn desktop(system: &Path, beside: &Path) -> Result<(Self, Option<String>)> {
        let dir = beside.join("данные");
        let on = beside.join(MARKER).is_file();
        let ours = dir.is_dir() && !dir.is_symlink() && (dir.join(OWN).is_file()
            || dir.join("state.json").is_file() && dir.join("library.json").is_file());
        let pending = system.join(COPYING);
        let back = system.join(BACK);
        if system.starts_with(&dir) {
            return Err(Error::other(crate::i18n::tr("Системная папка находится внутри портативной")));
        }
        if on && ours && !system.try_exists()? {
            return Ok((Self::open(&dir)?, None));
        }
        if !ours { Self::import_legacy(system)?; }
        let lock = Self::lock(system)?;
        if pending.try_exists()? {
            if on || !ours || fs::read(&pending)? != dir.canonicalize()?.as_os_str().as_bytes() {
                return Err(Error::other(crate::i18n::tr("Прерван возврат данных. Запусти плеер из исходной портативной папки")));
            }
        }
        if !on && !ours { return Ok((Self::locked(system, lock)?, None)); }
        if on && ours {
            let profile = Self::open(&dir)?;
            remove_marker(&back)?;
            return Ok((profile, None));
        }
        let beside = &beside.canonicalize()?;
        if dir.is_symlink() || dir.try_exists()? && !ours {
            return Ok((Self::locked(system, lock)?, Some(
                crate::i18n::tr("Папка «данные» занята. Память осталась в системной папке").into())));
        }
        let system = &system.canonicalize()?;
        if beside.starts_with(system) || system.starts_with(beside.join("данные")) {
            return Err(Error::other(crate::i18n::tr("Папки профиля не должны быть вложены друг в друга")));
        }
        if on {
            let part = beside.join(format!(".данные-{:x}.part", fastrand::u64(..)));
            let stage = || -> Result<File> {
                let portable = Self::lock(&part)?;
                copy_tree(system, &part)?;
                atomic(&part, OWN, |_| Ok(()))?;
                remove_marker(&back)?;
                fs::rename(&part, &dir)?;
                Ok(portable)
            };
            let result = fs::DirBuilder::new().mode(0o700).create(&part).and_then(|_| {
                stage().inspect_err(|_| { let _ = fs::remove_dir_all(&part); })
            });
            match result {
                Ok(portable) => Ok((Self::locked(&dir, portable)?, None)),
                Err(e) => Ok((Self::locked(system, lock)?, Some(crate::i18n::system_folder(&e)))),
            }
        } else {
            // До полного возврата не открываем системную папку с частичными данными.
            let _portable = Self::lock(&dir)?;
            if !back.try_exists()? {
                let source = dir.canonicalize()?;
                atomic(system, COPYING, |out| out.write_all(source.as_os_str().as_bytes()))?;
                File::open(system)?.sync_all()?;
                copy_tree(&dir, system)?;
                atomic(system, BACK, |_| Ok(()))?;
                File::open(system)?.sync_all()?;
            }
            remove_marker(&pending)?;
            File::open(system)?.sync_all()?;
            let name = "данные — вернулись в систему";
            let mut aside = beside.join(name);
            let mut i = 2;
            while aside.try_exists()? || aside.is_symlink() {
                aside = beside.join(format!("{name} {i}"));
                i += 1;
            }
            fs::rename(&dir, aside)?;
            File::open(beside)?.sync_all()?;
            remove_marker(&back)?;
            Ok((Self::locked(system, lock)?, None))
        }
    }
}

#[test]
fn portable_profile_round_trip() -> Result<()> {
    use std::os::unix::fs::symlink;
    let root = std::env::temp_dir().join(format!("portable-{:x}", fastrand::u64(..)));
    fs::create_dir(&root)?;
    let system = root.join("system");
    let beside = root.join("app");
    fs::create_dir(&beside)?;
    let dir = beside.join("данные");
    let open = || Profile::desktop(&system, &beside);
    let set = |on| Session::set_portable(&beside, on);
    let (active, _) = open()?;
    fs::write(system.join("state.json"), r#"{"seconds":1}"#)?;
    fs::write(system.join("state.json.tmp"), "черновик")?;
    fs::create_dir(system.join("covers"))?;
    fs::write(system.join("covers/a"), "обложка")?;
    symlink(&root, system.join("link"))?;
    set(true)?;
    assert!(open().is_err());
    drop(active);
    fs::create_dir(&dir)?;
    fs::write(dir.join("other"), "не трогать")?;
    assert!(open()?.1.is_some());
    assert_eq!(fs::read_to_string(dir.join("other"))?, "не трогать");
    fs::rename(&dir, root.join("foreign"))?;
    for n in 1..=2 {
        set(true)?;
        fs::write(system.join(BACK), "")?;
        let (active, warning) = open()?;
        assert!(warning.is_none());
        assert_eq!(active.dir, dir);
        assert!(!system.join(BACK).exists());
        assert!(!dir.join("state.json.tmp").exists() && !dir.join("link").exists());
        assert_eq!(fs::read_to_string(dir.join("covers/a"))?, "обложка");
        assert_eq!(active.state["seconds"], n);
        super::save(&dir, "state.json", &serde_json::json!({"seconds":n+1}))?;
        drop(active);
        assert_eq!(open()?.0.state["seconds"], n+1);
        let lock = open()?.0;
        set(false)?;
        assert!(open().is_err());
        drop(lock);
        assert_eq!(open()?.0.state["seconds"], n+1);
        assert!(!dir.exists());
    }
    assert!(beside.join("данные — вернулись в систему 2").is_dir());
    fs::create_dir(&dir)?;
    fs::write(dir.join("state.json"), r#"{"seconds":4}"#)?;
    fs::write(dir.join("library.json"), "[]")?;
    fs::write(system.join(BACK), "")?;
    assert_eq!(open()?.0.state["seconds"], 3);
    fs::rename(beside.join("данные — вернулись в систему 3"), &dir)?;
    assert_eq!(open()?.0.state["seconds"], 4);
    fs::remove_dir_all(root)
}
