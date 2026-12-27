use super::{Track, library::Stamp};
use pereliv_engine::{cover, info};
use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::io::{Error, Read, Result, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

#[derive(Clone, PartialEq, Eq)]
pub(super) enum Artwork {
    Embedded,
    Missing,
    // Папка подходит и в том случае, если картинку добавят позже.
    Album(Option<Arc<Picture>>),
}

#[derive(PartialEq, Eq)]
pub(super) struct Picture {
    path: PathBuf,
    stamp: Stamp,
    rank: usize,
}

#[derive(Default)]
pub(super) struct Pictures(HashMap<PathBuf, Arc<Picture>>);

impl Pictures {
    pub fn supported(ext: &str) -> bool {
        ["jpg", "jpeg", "png", "webp"].iter().any(|s| ext.eq_ignore_ascii_case(s))
    }

    pub fn consider(&mut self, dir: &Path, path: PathBuf, entry: &fs::DirEntry) {
        let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else { return };
        let Some(rank) = ["cover", "folder", "front"].iter().position(|s| stem.eq_ignore_ascii_case(s)) else {
            return;
        };
        if self.0.get(dir).is_some_and(|p| (p.rank, &p.path) <= (rank, &path)) {
            return;
        }
        match entry.metadata().and_then(|stat| Stamp::from_metadata(&stat)) {
            Ok(stamp) => {
                self.0.insert(dir.to_owned(), Arc::new(Picture { path, stamp, rank }));
            }
            Err(e) => eprintln!("{}: {e}", path.display()),
        }
    }

    pub fn get(&self, dir: &Path) -> Option<&Arc<Picture>> {
        self.0.get(dir)
    }

    fn update(&self, tracks: &mut [Track], mut changed: impl FnMut(usize)) {
        for (index, track) in tracks.iter_mut().enumerate() {
            let Artwork::Album(old) = &mut track.artwork else { continue };
            let next = self.get(track.path.parent().unwrap());
            if old.as_ref() != next {
                *old = next.cloned();
                changed(index);
            }
        }
    }

    // Смена одной картинки не затрагивает очередь, декодеры и фоновый замер.
    pub fn refresh(&self, tracks: &mut [Track], available: usize) -> Option<Vec<Option<usize>>> {
        let count = tracks.len();
        let mut reuse = None;
        self.update(&mut tracks[..available], |index| {
            reuse.get_or_insert_with(|| (0..count).map(Some).collect::<Vec<_>>())[index] = None;
        });
        reuse
    }

    // После смены доступа к фото нужны только папки альбомов без встроенной картинки.
    #[cfg(any(target_os = "android", test))]
    pub fn refresh_albums(tracks: &mut [Track], allowed: bool) -> Vec<i32> {
        let mut pictures = Self::default();
        if allowed {
            let mut seen = std::collections::HashSet::new();
            for track in tracks.iter() {
                if !matches!(track.artwork, Artwork::Album(_)) { continue; }
                let dir = track.path.parent().unwrap();
                if !seen.insert(dir) { continue; }
                let entries = match fs::read_dir(dir) {
                    Ok(entries) => entries,
                    Err(e) => { eprintln!("{}: {e}", dir.display()); continue; }
                };
                for entry in entries {
                    let entry = match entry {
                        Ok(entry) => entry,
                        Err(e) => { eprintln!("{}: {e}", dir.display()); continue; }
                    };
                    let name = entry.file_name();
                    let Some(ext) = Path::new(&name).extension().and_then(|s| s.to_str()) else { continue };
                    if Self::supported(ext)
                        && entry.file_type().is_ok_and(|kind| kind.is_file()) {
                        pictures.consider(dir, entry.path(), &entry);
                    }
                }
            }
        }
        let mut changed = Vec::new();
        pictures.update(tracks, |i| changed.push(i as i32));
        changed
    }
}

impl Track {
    pub fn artwork(&self) -> Option<Cover<'_>> {
        match &self.artwork {
            Artwork::Embedded => Some(Cover { path: &self.path, stamp: self.stamp, embedded: true }),
            Artwork::Album(Some(file)) => Some(Cover { path: &file.path, stamp: file.stamp, embedded: false }),
            _ => None,
        }
    }

    pub fn cover(&self) -> Result<Vec<u8>> {
        self.artwork().ok_or_else(|| Error::other(crate::i18n::no_art(&self.title)))?.read()
    }
}

pub struct Cover<'a> {
    pub path: &'a Path,
    stamp: Stamp,
    pub embedded: bool,
}

fn hash(value: impl Hash) -> u64 {
    let mut hasher = DefaultHasher::new();
    value.hash(&mut hasher);
    hasher.finish()
}

impl<'a> Cover<'a> {
    pub fn key(&self) -> u64 {
        hash((self.path, self.stamp, self.embedded))
    }

    // Задание от окна может прийти уже после замены файла.
    pub fn reopen(path: &'a Path, embedded: bool, key: u64) -> Result<Self> {
        let stat = pereliv_engine::media_metadata(path)?;
        let source = Self { path, embedded, stamp: Stamp::from_metadata(&stat)? };
        if !stat.is_file() || source.key() != key {
            return Err(Error::other(crate::i18n::tr("Источник обложки изменился")));
        }
        Ok(source)
    }

    fn read(&self) -> Result<Vec<u8>> {
        if self.embedded {
            return info::read_cover(self.path).map_err(|e| Error::other(e.to_string()))?
                .map(|(bytes, _)| bytes).ok_or_else(|| Error::other(crate::i18n::tr("Встроенная обложка пропала")));
        }
        let file = OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(self.path)?;
        let stat = file.metadata()?;
        if !stat.is_file() || Stamp::from_metadata(&stat)? != self.stamp || stat.len() > cover::MAX_BYTES as u64 {
            return Err(Error::other(crate::i18n::tr("Обложка изменилась или превышает 32 МиБ")));
        }
        let mut bytes = Vec::with_capacity(stat.len() as usize);
        file.take(cover::MAX_BYTES as u64 + 1).read_to_end(&mut bytes)?;
        if bytes.len() as u64 != stat.len() {
            return Err(Error::other(crate::i18n::tr("Обложка изменилась во время чтения")));
        }
        Ok(bytes)
    }

    fn thumbnail_path(&self, cache: &Path, side: u32) -> Result<PathBuf> {
        if !(1..=600).contains(&side) {
            return Err(Error::other(crate::i18n::tr("Недопустимый размер миниатюры")));
        }
        // По одному файлу на источник и размер. Замена картинки перезаписывает
        // прежнюю миниатюру, даже если у альбома сотни треков.
        Ok(cache.join(format!("{:016x}.thumb", hash((self.path, side)))))
    }

    fn cached(&self, path: &Path) -> Option<Vec<u8>> {
        let mut file = OpenOptions::new().read(true)
            .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW).open(path).ok()?;
        let stat = file.metadata().ok()?;
        if !stat.is_file() || !(17..=2 << 20).contains(&stat.len()) { return None; }
        let mut header = [0; 16];
        file.read_exact(&mut header).ok()?;
        if header[..8] != self.key().to_le_bytes() { return None; }
        let mut saved = vec![0; stat.len() as usize - header.len()];
        file.read_exact(&mut saved).ok()?;
        (header[8..] == hash(&saved).to_le_bytes()).then_some(saved)
    }

    #[cfg(any(target_os = "android", test))]
    pub fn cached_thumbnail(&self, cache: &Path, side: u32) -> Result<Option<Vec<u8>>> {
        Ok(self.cached(&self.thumbnail_path(cache, side)?))
    }

    pub fn thumbnail(&self, cache: &Path, side: u32) -> Result<Vec<u8>> {
        self.thumbnail_with(cache, side, |bytes| cover::shrink(bytes, side).map_err(Error::other))
    }

    pub(super) fn thumbnail_with(&self, cache: &Path, side: u32,
        shrink: impl FnOnce(&[u8]) -> Result<Vec<u8>>,
    ) -> Result<Vec<u8>> {
        let path = self.thumbnail_path(cache, side)?;
        if let Some(saved) = self.cached(&path) { return Ok(saved); }
        let key = self.key().to_le_bytes();
        let bytes = self.read()?;
        // Как в 0.1.1, встроенные GIF и BMP уменьшает системный декодер.
        if self.embedded && bytes.len() <= cover::MAX_BYTES
            && (bytes.starts_with(b"GIF") || bytes.starts_with(b"BM")) {
            return Ok(bytes);
        }
        // В соседних файлах альбома часто одна и та же встроенная картинка.
        // Держим только последнюю миниатюру, без оригинала и без привязки к тегам альбома.
        type Recent = (u32, [u8; 32], Vec<u8>);
        thread_local! {
            static LAST: std::cell::RefCell<Option<Recent>> = const { std::cell::RefCell::new(None) };
        }
        let small = if self.embedded {
            use sha2::{Digest, Sha256};
            let digest: [u8; 32] = Sha256::digest(&bytes).into();
            let hit = LAST.with_borrow(|last| last.as_ref()
                .filter(|(size, id, _)| *size == side && *id == digest)
                .map(|(_, _, jpeg)| jpeg.clone()));
            if let Some(jpeg) = hit {
                jpeg
            } else {
                let jpeg = shrink(&bytes)?;
                LAST.set((jpeg.len() <= 128 * 1024).then(|| (side, digest, jpeg.clone())));
                jpeg
            }
        } else {
            shrink(&bytes)?
        };
        if !self.stamp.matches(self.path) {
            return Err(Error::other(crate::i18n::tr("Обложка изменилась во время чтения")));
        }
        let save = || -> Result<()> {
            fs::create_dir_all(cache)?;
            let temp = path.with_extension(format!("{:x}.part", fastrand::u64(..)));
            let mut file = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&temp)?;
            let result = file.write_all(&key)
                .and_then(|_| file.write_all(&hash(&small).to_le_bytes()))
                .and_then(|_| file.write_all(&small))
                .and_then(|_| fs::rename(&temp, &path));
            if result.is_err() { let _ = fs::remove_file(temp); }
            result
        };
        if let Err(e) = save() { eprintln!("{}: {e}", path.display()); }
        Ok(small)
    }
}
