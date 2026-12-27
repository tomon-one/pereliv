//! Импорт Linux не держит сессию во время обхода и копирования.
use super::{Changes, edit::rename_no_replace, library::{Stamp, supported}};
use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Error, ErrorKind, Result};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

#[derive(Default)]
pub(super) struct Import {
    pub changes: Changes,
    pub added: usize,
    pub skipped: usize,
}

// Проверка свободного имени и переименование — одна операция, включая битые ссылки.
fn publish(source: &Path, music: &Path, name: &Path) -> Result<PathBuf> {
    let mut dest = music.join(name);
    let mut n = 1;
    loop {
        super::edit::check_wavpack_pair(&dest)?;
        match rename_no_replace(source, &dest) {
            Ok(()) => return Ok(dest),
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                n += 1;
                dest.set_file_name(format!("{} ({n}).{}", name.file_stem().unwrap().to_string_lossy(),
                    name.extension().unwrap().to_string_lossy()));
            }
            Err(e) => return Err(e),
        }
    }
}

impl Import {
    fn transfer(&mut self, from: &Path, music: &Path, moving: bool, stamp: Stamp) -> Result<()> {
        super::edit::check_wavpack_pair(from)?;
        let name = Path::new(from.file_name().unwrap());
        if moving {
            match publish(from, music, name) {
                Ok(to) => {
                    self.changes.moved.insert(from.to_owned(), to);
                    return Ok(());
                }
                Err(e) if e.kind() == ErrorKind::CrossesDevices => {}
                Err(e) => return Err(e),
            }
        }
        let mut input = OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(from)?;
        if Stamp::from_metadata(&input.metadata()?)? != stamp { return Err(Error::other(crate::i18n::tr("Файл изменился"))); }
        let draft = music.join(format!(".pereliv-tmp-{:x}", fastrand::u64(..)));
        let mut output = OpenOptions::new().create_new(true).write(true).mode(0o600).open(&draft)?;
        let mut copy = || -> Result<_> {
            let bytes = io::copy(&mut input, &mut output)?;
            if bytes != input.metadata()?.len() || !stamp.matches(from) {
                return Err(Error::other(crate::i18n::tr("Файл изменился при копировании")));
            }
            output.sync_all()?;
            publish(&draft, music, name)
        };
        let to = copy().inspect_err(|_| { let _ = fs::remove_file(&draft); })?;
        if moving {
            // На другом томе исходник остаётся до записи файла и его имени на диск.
            let remove = || -> Result<()> {
                File::open(music)?.sync_all()?;
                if !stamp.matches(from) || !Stamp::from_metadata(&output.metadata()?)?.matches(&to) {
                    return Err(Error::other(crate::i18n::tr("Файл изменился")));
                }
                fs::remove_file(from)
            };
            match remove() {
                Ok(()) => { self.changes.moved.insert(from.to_owned(), to); }
                Err(e) => self.changes.errors.push(crate::i18n::copied(&e, from.display())),
            }
        }
        Ok(())
    }

    fn failed(&mut self, path: &Path, error: Error) {
        self.skipped += 1;
        self.changes.errors.push(format!("{}: {error}", path.display()));
    }

    pub fn run(music: &Path, paths: &[&Path], moving: bool) -> Result<Self> {
        fs::create_dir_all(music)?;
        let real = music.canonicalize()?;
        let mut result = Self::default();
        let mut roots = HashSet::new();
        let mut pending = Vec::new();
        // В памяти остаются только каталоги. Для их содержимого настоящий
        // путь уже проверен при входе, ссылки не раскрываются.
        let visit = |result: &mut Self, path: &Path, root: bool, pending: &mut Vec<PathBuf>| -> Result<()> {
            let stat = path.symlink_metadata()?;
            if stat.is_dir() {
                pending.push(path.to_owned());
            } else if stat.is_file() && path.to_str().is_some()
                && path.extension().and_then(|s| s.to_str()).is_some_and(|ext| supported(&ext.to_ascii_lowercase()))
                && !path.file_name().unwrap().as_encoded_bytes().starts_with(b".pereliv-tmp-")
                && (!root || !path.canonicalize()?.starts_with(&real)) {
                result.transfer(path, music, moving, Stamp::from_metadata(&stat)?)?;
                result.added += 1;
            } else {
                result.skipped += 1;
            }
            Ok(())
        };
        for &path in paths {
            if roots.insert(path) && let Err(e) = visit(&mut result, path, true, &mut pending) {
                result.failed(path, e);
            }
        }
        let mut seen = HashSet::new();
        let home = real.metadata()?;
        seen.insert((home.dev(), home.ino()));
        while let Some(dir) = pending.pop() {
            let mut walk = || -> Result<()> {
                let stat = dir.symlink_metadata()?;
                if !stat.is_dir() || !seen.insert((stat.dev(), stat.ino())) || dir.canonicalize()?.starts_with(&real) {
                    result.skipped += 1;
                    return Ok(());
                }
                for entry in fs::read_dir(&dir)? {
                    let path = match entry {
                        Ok(entry) => entry.path(),
                        Err(e) => { result.failed(&dir, e); continue; }
                    };
                    if !roots.contains(path.as_path()) && let Err(e) = visit(&mut result, &path, false, &mut pending) {
                        result.failed(&path, e);
                    }
                }
                Ok(())
            };
            if let Err(e) = walk() { result.failed(&dir, e); }
        }
        Ok(result)
    }
}

#[test]
fn import_skips_links_own_files_and_overlapping_roots() -> Result<()> {
    use std::os::unix::fs::symlink;
    let dir = std::env::temp_dir().join(format!("drop-{:x}", fastrand::u64(..)));
    fs::create_dir(&dir)?;
    let music = dir.join("Music");
    let real = dir.join("real");
    fs::create_dir(&real)?;
    symlink(&real, &music)?;
    let inbox = dir.join("входящие");
    fs::create_dir(&inbox)?;
    let track = inbox.join("трек.FLAC");
    let old = music.join("трек.FLAC");
    fs::write(&old, b"old")?;
    fs::write(&track, b"new")?;
    fs::write(inbox.join("cover.jpg"), b"")?;
    symlink(&inbox, inbox.join("loop"))?;
    symlink(&track, inbox.join("link.flac"))?;
    symlink("missing", music.join("трек (2).FLAC"))?;
    let result = Import::run(&music, &[&track, &inbox, &old, &real, &track], false)?;
    assert_eq!((result.added, result.skipped), (1, 5));
    assert!(result.changes.errors.is_empty());
    assert_eq!(fs::read(music.join("трек (3).FLAC"))?, b"new");
    assert_eq!(fs::read(&track)?, b"new");
    let result = Import::run(&music, &[&track], true)?;
    let dest = music.join("трек (4).FLAC");
    assert_eq!(result.changes.moved.get(&track), Some(&dest));
    assert_eq!(fs::read(dest)?, b"new");
    assert!(!track.exists());
    assert_eq!(fs::read(old)?, b"old");
    assert!(music.join("трек (2).FLAC").is_symlink());
    assert_eq!(fs::read_dir(&real)?.count(), 4);
    fs::remove_dir_all(dir)
}
