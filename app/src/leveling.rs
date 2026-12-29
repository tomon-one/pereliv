//! Один проход по новым файлам и отложенным тегам. Номера действуют до смены библиотеки.
use super::library::{self, Stamp};
use super::{Profile, Queue, Track};
use pereliv_engine::tags::{self, TagError};
use pereliv_engine::{decode::Fingerprint, loudness};
use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::Relaxed};
use std::sync::{Arc, mpsc};
use std::thread;
use std::time::{Duration, Instant};

struct Control {
    stop: AtomicBool,
    current: AtomicUsize,
    next: AtomicUsize,
}

#[derive(Clone, Copy)]
pub(super) struct Update {
    pub stamp: Stamp,
    pub gain: f64,
    pub write_later: bool,
}

impl Update {
    fn write_tag(&mut self, path: &Path, sound: Option<Fingerprint>, active: impl Fn() -> bool) {
        let expected = |stat: &std::fs::Metadata| Stamp::from_metadata(stat).is_ok_and(|s| s == self.stamp);
        match tags::write_track_gain_if(path, self.gain, sound, expected, active) {
            Ok(stat) => match Stamp::from_metadata(&stat) {
                Ok(new) => self.stamp = new,
                Err(error) => eprintln!("{}", crate::i18n::update_failed(&error, path.display())),
            },
            Err(TagError::Busy) => self.write_later = true,
            Err(TagError::ReadOnly | TagError::Unsupported) => {}
            Err(error) => eprintln!("{}: {error}", path.display()),
        }
    }
}

pub(super) struct Sweep {
    control: Arc<Control>,
    pub results: mpsc::Receiver<(usize, Update)>,
    worker: Option<thread::JoinHandle<()>>,
}

// Погрешность разности десятичных дробей на границе 0,5 дБ.
fn needs_tag(tagged: Option<f64>, gain: f64) -> bool {
    tagged.is_none_or(|db| (db - gain).abs() > 0.5 + 1e-9)
}

impl Sweep {
    pub fn start(tracks: &[Track], queue: &Queue, profile: Option<&Profile>, write: bool) -> Option<Self> {
        let mut pending = BTreeMap::new();
        for (index, track) in tracks.iter().enumerate() {
            if !track.measured || (write && (track.write_later || needs_tag(track.tag_gain_db, track.gain_db))
                && tags::supports_write(&track.path) && tags::settled(track.stamp.modified)) {
                let known = track.measured.then_some(track.gain_db);
                pending.insert(index, (track.path.clone(), track.stamp, track.tag_gain_db, known));
            }
        }
        if pending.is_empty() {
            return None;
        }
        let dir = profile.map(|p| p.dir.clone());
        let control = Arc::new(Control {
            stop: AtomicBool::new(false),
            current: AtomicUsize::new(queue.current()),
            next: AtomicUsize::new(queue.following(false, 0).unwrap_or(usize::MAX)),
        });
        let request = control.clone();
        let (send, results) = mpsc::channel();
        let worker = thread::Builder::new().name("loudness".into()).spawn(move || {
            let mut gains = HashMap::new();
            let mut saved = Instant::now();
            let active = || !request.stop.load(Relaxed);
            // На телефоне делим работу между пакетами, в том числе внутри длинного трека.
            #[cfg(target_os = "android")]
            let mut analyze_next = {
                let mut start = Instant::now();
                move || {
                    if start.elapsed() >= Duration::from_millis(60) && active() {
                        thread::park_timeout(Duration::from_millis(30));
                        start = Instant::now();
                    }
                    active()
                }
            };
            #[cfg(not(target_os = "android"))]
            let mut analyze_next = active;
            while active() && !pending.is_empty() {
                let current = request.current.load(Relaxed);
                let next = request.next.load(Relaxed);
                let Some((index, (path, stamp, tagged, known))) = pending.remove_entry(&current)
                    .or_else(|| pending.remove_entry(&next))
                    .or_else(|| pending.pop_first()) else { break };
                let Ok(stat) = pereliv_engine::media_metadata(&path) else { continue };
                if Stamp::from_metadata(&stat).ok() != Some(stamp) { continue; }
                let can_write = write && !stat.permissions().readonly() && tags::supports_write(&path);
                if known.is_some() && !can_write { continue; }
                let (gain, sound) = if let Some(gain) = known {
                    (gain, None)
                } else {
                    match loudness::analyze(&path, can_write && tags::settled(stamp.modified), &mut analyze_next) {
                        Ok(Some((m, sound))) => (m.gain_db(), sound),
                        Ok(None) => break,
                        Err(error) => {
                            eprintln!("{}", crate::i18n::loudness(&error, path.display()));
                            continue;
                        }
                    }
                };
                if !stamp.matches(&path) {
                    continue;
                }
                let mut update = Update { stamp, gain, write_later: false };
                if can_write && needs_tag(tagged, gain) {
                    // Движок может применить замер, пока проверяется копия с тегом.
                    if known.is_none() && send.send((index, update)).is_err() {
                        break;
                    }
                    update.write_tag(&path, sound, active);
                    if (known.is_some() && update.write_later) || !update.stamp.matches(&path) {
                        continue;
                    }
                }
                if send.send((index, update)).is_err() {
                    break;
                }
                if let Some(dir) = &dir {
                    gains.insert(path, (stamp, update));
                    if saved.elapsed() >= Duration::from_secs(60) {
                        match library::save_gains(dir, &gains) {
                            Ok(()) => gains.clear(),
                            Err(e) => eprintln!("{e}"),
                        }
                        saved = Instant::now();
                    }
                }
            }
            if let Some(dir) = dir && !gains.is_empty() && let Err(e) = library::save_gains(&dir, &gains) {
                eprintln!("{e}");
            }
        });
        match worker {
            Ok(worker) => Some(Self { control, results, worker: Some(worker) }),
            Err(error) => {
                eprintln!("{}", crate::i18n::measure_failed(&error));
                None
            }
        }
    }

    pub fn prioritize(&self, current: usize, next: Option<usize>) {
        self.control.current.store(current, Relaxed);
        self.control.next.store(next.unwrap_or(usize::MAX), Relaxed);
    }

    pub fn stop(&mut self) {
        // До чтения нового кэша и снятия блокировки профиля завершаем старую запись.
        self.control.stop.store(true, Relaxed);
        if let Some(worker) = self.worker.take() {
            #[cfg(target_os = "android")]
            worker.thread().unpark();
            if worker.join().is_err() { eprintln!("{}", crate::i18n::tr("Прерван замер громкости")); }
        }
    }
}

impl Drop for Sweep {
    fn drop(&mut self) {
        self.stop();
    }
}
