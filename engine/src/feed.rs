//! Трек для звуковой карты: поток чтения держит звук наперёд.
//! Буфер длиннее самого долгого сведения, поэтому конец трека известен точно, даже если заголовок врёт о длине.

use crate::i18n::{self, tr};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::Duration;

use rtrb::{Consumer, RingBuffer};

use crate::decode::ReadError;
use crate::mix::Source;
use crate::resample::Stream;

pub const LOOKAHEAD_SECONDS: u32 = 15;

/// Самое долгое сведение: должно быть заметно короче запаса наперёд.
pub const MAX_BLEND_SECONDS: u32 = 12;

/// До приближения стыка следующему треку хватает запаса на пробуждение чтения.
const STANDBY_SECONDS: u32 = 3;

const CHUNK: usize = 4096;

/// При полном кольце набираем несколько блоков за раз. Даже долгий сон
/// укладывается в запас между LOOKAHEAD_SECONDS и MAX_BLEND_SECONDS.
const NAP: Duration = Duration::from_millis(200);
const LONG_NAP: Duration = Duration::from_millis(640);

/// Столько окно ждёт открытия файла: дольше — «не открылся», а не окно без ответа.
const OPEN_WAIT: Duration = Duration::from_secs(3);

/// Кадры основного трека с начала открытия, без перемотки и простоя чтения.
pub struct Played {
    shared: Arc<Shared>,
    rate: u32,
}

impl Played {
    pub fn millis(&self) -> u64 {
        let frames = self.shared.frames.load(Ordering::Relaxed);
        (frames * 1000 + u64::from(self.rate) / 2) / u64::from(self.rate)
    }
}

struct Shared {
    frames: AtomicU64,
    standby: AtomicBool,
    finished: AtomicBool,
    underruns: AtomicU64,
    error: Mutex<Option<String>>,
}

pub struct Feed {
    ring: Consumer<f32>,
    reader: thread::Thread,
    shared: Arc<Shared>,
    /// Ждать данных, а не отдавать тишину (для записи в файл, не для карты).
    wait: bool,
    frames: u64,
}

impl Feed {
    /// Файл открывается в потоке чтения, а не в потоке звука; ждать открытия — не дольше [OPEN_WAIT].
    /// Зависший том (FUSE, сеть) держит только поток чтения: он выйдет сам, когда том ответит.
    pub fn open(path: &Path, rate: u32, seconds: f64) -> Result<Feed, ReadError> {
        Self::open_buffered(path, rate, seconds, false)
    }

    pub(crate) fn open_buffered(path: &Path, rate: u32, seconds: f64, standby: bool) -> Result<Feed, ReadError> {
        let shared = Arc::new(Shared {
            frames: AtomicU64::new(0),
            standby: AtomicBool::new(standby),
            finished: AtomicBool::new(false),
            underruns: AtomicU64::new(0),
            error: Mutex::new(None),
        });
        let theirs = shared.clone();
        let path = path.to_owned();
        let (opened_tx, opened) = mpsc::sync_channel(1);
        let reader = thread::Builder::new()
            .name("pereliv-read".into())
            .spawn(move || {
                let mut stream = match Stream::open_at(&path, rate, seconds) {
                    Ok(stream) => stream,
                    Err(e) => return drop(opened_tx.send(Err(e))),
                };
                let capacity = (rate * LOOKAHEAD_SECONDS) as usize;
                let standby_frames = (rate * STANDBY_SECONDS) as usize;
                let (mut producer, consumer) = RingBuffer::new(capacity * 2);
                // Не дождались — `consumer` уйдёт вместе с каналом, и цикл ниже выйдет сразу
                if opened_tx.send(Ok(consumer)).is_err() {
                    return;
                }
                let mut buf = vec![0.0f32; CHUNK * 2];
                // Запас не тратится (пауза) — проверять всё реже
                let mut nap = NAP;
                loop {
                    if producer.is_abandoned() {
                        return;
                    }
                    let free = producer.slots() / 2;
                    // Сразу резервируем всё кольцо, но не заполняем лишние страницы до стыка.
                    let buffered = capacity - free;
                    if free < CHUNK || (buffered >= standby_frames && theirs.standby.load(Ordering::Relaxed)) {
                        thread::park_timeout(nap);
                        nap = LONG_NAP;
                        continue;
                    }
                    nap = NAP;
                    // Паника в чтении (испорченный файл) — конец трека, а не вечная тишина
                    let read = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| stream.fill(&mut buf)));
                    match read.unwrap_or_else(|_| Err(ReadError::Broken(tr("сбой чтения").into()))) {
                        Ok(n) => {
                            let (_, rest) = producer.push_partial_slice(&buf[..n * 2]);
                            debug_assert!(rest.is_empty(), "место проверено выше");
                            if n < CHUNK {
                                break;
                            }
                        }
                        Err(e) => {
                            // Испорченный посередине файл кончается там, где испорчен
                            *theirs.error.lock().unwrap_or_else(|p| p.into_inner()) = Some(e.to_string());
                            break;
                        }
                    }
                }
                theirs.finished.store(true, Ordering::Release);
            })
            .expect("поток чтения не запустился");
        match opened.recv_timeout(OPEN_WAIT) {
            Ok(Ok(ring)) => Ok(Feed { ring, reader: reader.thread().clone(), shared, wait: false, frames: 0 }),
            Ok(Err(e)) => Err(e),
            Err(_) => Err(ReadError::Open(std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                i18n::read_timeout(OPEN_WAIT.as_secs()),
            ))),
        }
    }

    pub fn waiting(mut self) -> Feed {
        self.prefetch();
        self.wait = true;
        self
    }

    pub fn ready(&self, frames: usize) -> bool {
        self.ring.slots() / 2 >= frames || self.shared.finished.load(Ordering::Acquire)
    }

    pub fn underruns(&self) -> u64 {
        self.shared.underruns.load(Ordering::Relaxed)
    }

    pub(crate) fn played(&self, rate: u32) -> Played {
        Played { shared: self.shared.clone(), rate }
    }

    fn read(&mut self, out: &mut [f32], current: bool) -> usize {
        if self.wait {
            // Запись идёт быстрее реального времени: ждать полного запаса, иначе конец трека узнаётся поздно
            let full = self.ring.buffer().capacity() / 2 - CHUNK;
            while !self.ready(full) {
                self.reader.unpark();
                thread::sleep(Duration::from_millis(1));
            }
        }
        let mut got = 0;
        loop {
            let finished = self.shared.finished.load(Ordering::Acquire);
            let (filled, _) = self.ring.pop_partial_slice(&mut out[got * 2..]);
            got += filled.len() / 2;
            if current {
                self.frames += (filled.len() / 2) as u64;
                self.shared.frames.store(self.frames, Ordering::Relaxed);
            }
            if got * 2 == out.len() {
                return got;
            }
            if finished && self.ring.is_empty() {
                return got;
            }
            if !self.wait {
                // Чтение не успело: тишина вместо обрыва, трек не кончился
                self.shared.underruns.fetch_add(1, Ordering::Relaxed);
                out[got * 2..].fill(0.0);
                return out.len() / 2;
            }
            self.reader.unpark();
            thread::sleep(Duration::from_millis(1));
        }
    }
}

impl Source for Feed {
    fn prefetch(&self) {
        self.shared.standby.store(false, Ordering::Relaxed);
    }

    fn fill(&mut self, out: &mut [f32]) -> usize {
        self.read(out, false)
    }

    fn fill_current(&mut self, out: &mut [f32]) -> usize {
        self.read(out, true)
    }

    fn remaining(&self) -> Option<u64> {
        self.shared.finished.load(Ordering::Acquire).then(|| (self.ring.slots() / 2) as u64)
    }

    fn trouble(&self) -> Option<String> {
        match (self.shared.error.lock().unwrap_or_else(|p| p.into_inner()).clone(), self.underruns()) {
            (None, 0) => None,
            (None, n) => Some(i18n::underruns(n)),
            (Some(e), 0) => Some(format!("{}: {e}", tr("оборвался"))),
            (Some(e), n) => Some(format!("{}: {e}; {}", tr("оборвался"), i18n::underruns(n))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wav::write_wav;

    /// Канал без писателя: открытие стоит, как на зависшем томе.
    #[test]
    fn hung_file_gives_an_error_in_time_not_a_frozen_caller() {
        let dir = std::env::temp_dir().join(format!("pereliv-hung-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("hung.flac");
        assert!(std::process::Command::new("mkfifo").arg(&path).status().unwrap().success());
        let started = std::time::Instant::now();
        let Err(ReadError::Open(e)) = Feed::open(&path, 8000, 0.0) else { panic!("открылся") };
        assert_eq!(e.kind(), std::io::ErrorKind::TimedOut);
        assert!(started.elapsed() < OPEN_WAIT + Duration::from_secs(1));
        // Отпустить поток чтения: писатель открывает канал и закрывает
        drop(std::fs::OpenOptions::new().write(true).open(&path).unwrap());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn trouble_names_the_break_and_counts_the_misses() {
        let dir = std::env::temp_dir().join(format!("pereliv-trouble-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("t.wav");
        write_wav(&path, 8000, &vec![0.0; 800 * 2]);
        let feed = Feed::open(&path, 8000, 0.0).unwrap();
        assert_eq!(feed.trouble(), None);
        feed.shared.underruns.store(3, Ordering::Relaxed);
        assert_eq!(feed.trouble().as_deref(), Some("чтение не успело 3 раз"));
        *feed.shared.error.lock().unwrap() = Some("том снят".into());
        assert_eq!(feed.trouble().as_deref(), Some("оборвался: том снят; чтение не успело 3 раз"));
        feed.shared.underruns.store(0, Ordering::Relaxed);
        assert_eq!(feed.trouble().as_deref(), Some("оборвался: том снят"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn queued_feed_expands_when_the_current_end_is_known() {
        use crate::mix::{Deck, Mixer};

        let rate = 8000;
        let dir = std::env::temp_dir().join(format!("pereliv-standby-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("silence.wav");
        write_wav(&path, rate, &vec![0.0; rate as usize * 14 * 2]);
        let queued = Feed::open_buffered(&path, rate, 0.0, true).unwrap();
        let ready = (rate * STANDBY_SECONDS) as usize;
        let start = std::time::Instant::now();
        while !queued.ready(ready) {
            assert!(start.elapsed() < OPEN_WAIT);
            thread::sleep(NAP);
        }
        assert!(queued.ring.slots() / 2 < ready + CHUNK);
        let shared = queued.shared.clone();
        let deck = |id, source: Feed| Deck {
            id,
            source: Box::new(source),
            gain: 1.0,
            target: None,
            start: 0,
            played: 0,
        };
        let mut mixer = Mixer::new(rate);
        mixer.switch(deck(1, Feed::open(&path, rate, 0.0).unwrap().waiting()), 0);
        mixer.set_next(Some(deck(2, queued)));
        mixer.set_blend((rate * MAX_BLEND_SECONDS) as u64);
        mixer.render(&mut [0.0; 2048]);
        mixer.render(&mut [0.0; 2048]);
        while !shared.finished.load(Ordering::Acquire) {
            assert!(start.elapsed() < OPEN_WAIT);
            thread::sleep(NAP);
        }
        let until_blend = 2 * rate as usize - 2048;
        mixer.render(&mut vec![0.0; until_blend * 2]);
        assert_eq!(mixer.now(), Some((1, 16_000)));
        mixer.render(&mut [0.0; 2]);
        assert_eq!(mixer.now(), Some((2, 1)));
        assert_eq!(shared.underruns.load(Ordering::Relaxed), 0);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn end_becomes_known_before_the_blend_must_start() {
        let dir = std::env::temp_dir().join(format!("pereliv-feed-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("short.wav");
        write_wav(&path, 8000, &vec![0.25; 8000 * 2 * 2]);
        let mut feed = Feed::open(&path, 8000, 0.0).unwrap().waiting();
        let mut buf = vec![0.0; 1000 * 2];
        assert_eq!(feed.fill(&mut buf), 1000);
        for _ in 0..200 {
            if feed.remaining().is_some() {
                break;
            }
            thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(feed.remaining(), Some(15_000));
        let mut total = 1000;
        loop {
            let n = feed.fill(&mut buf);
            total += n;
            if n < 1000 {
                break;
            }
        }
        assert_eq!(total, 16_000);
        assert_eq!(feed.remaining(), Some(0));
        assert_eq!(feed.underruns(), 0);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
