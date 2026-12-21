//! Суточные счётчики 0.1.1. Диск затрагивается только при сохранении профиля.
use super::{Track, profile};
use pereliv_engine::feed::Played;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::io::{Error, Result};
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Default, Deserialize, Serialize)]
struct Entry {
    ms: u64,
    plays: u64,
    #[serde(flatten)]
    extra: serde_json::Map<String, serde_json::Value>,
}

#[derive(Default)]
struct Day {
    rows: BTreeMap<String, Entry>,
    loaded: bool,
    dirty: bool,
}

impl Day {
    fn save(&mut self, dir: &Path, date: i32) -> Result<()> {
        let name = format!("{:04}-{:02}-{:02}.json", date / 10000, date / 100 % 100, date % 100);
        if !self.loaded {
            let mut rows: BTreeMap<String, Entry> =
                profile::read_checked(dir, &name, BTreeMap::new(), |_| true)?;
            if !rows.is_empty() {
                profile::save(dir, &format!("{name}.good"), &rows)?;
            }
            for (key, delta) in std::mem::take(&mut self.rows) {
                let row = rows.entry(key).or_default();
                row.ms = row.ms.saturating_add(delta.ms);
                row.plays = row.plays.saturating_add(delta.plays);
                row.extra.extend(delta.extra);
            }
            // Если запись не удалась, при повторе уже учтённые данные не прибавятся второй раз.
            self.rows = rows;
            self.loaded = true;
        }
        profile::save(dir, &name, &self.rows)?;
        self.dirty = false;
        Ok(())
    }
}

#[derive(Default)]
pub(super) struct Listening {
    current: Option<Played>,
    pub next: Option<Played>,
    previous_ms: u64,
    heard: Option<u64>,
    latest: i32,
    days: BTreeMap<i32, Day>,
}

impl Listening {
    pub fn start(&mut self, counter: Option<Played>, new_play: bool) {
        self.current = counter;
        self.previous_ms = 0;
        if new_play {
            self.heard = Some(0);
        }
    }

    pub fn advance(&mut self, track: &Track, active: bool) {
        let next = self.next.take();
        // При позднем опросе первые кадры следующего уже прозвучали.
        self.sample(track, active, next.as_ref().map_or(0, Played::millis));
        self.start(next, true);
    }

    pub fn tick(&mut self, track: &Track, active: bool) {
        self.sample(track, active, 0);
    }

    fn sample(&mut self, track: &Track, active: bool, offset_ms: u64) {
        let Some(counter) = &self.current else { return };
        let ms = counter.millis();
        let delta = ms - self.previous_ms;
        self.previous_ms = ms;
        if active && delta > 0 {
            let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
            self.add(track, delta, now.as_millis() as i64 - offset_ms as i64);
        }
    }

    fn add(&mut self, track: &Track, elapsed: u64, end_ms: i64) {
        let (date, since_midnight) = local_day(end_ms);
        let today = elapsed.min(since_midnight);
        if elapsed > today {
            let (yesterday, _) = local_day(end_ms - today as i64 - 1);
            self.record(track, yesterday, elapsed - today);
        }
        if today > 0 {
            self.record(track, date, today);
        }
    }

    fn record(&mut self, track: &Track, date: i32, elapsed: u64) {
        self.latest = date;
        let day = self.days.entry(date).or_default();
        day.dirty = true;
        let row = match day.rows.get_mut(&track.key) {
            Some(row) => row,
            None => day.rows.entry(track.key.clone()).or_default(),
        };
        row.ms = row.ms.saturating_add(elapsed);
        if let Some(heard) = self.heard {
            let total = heard + elapsed;
            let threshold = if track.duration_ms > 0 {
                (track.duration_ms as u64).div_ceil(2).min(240_000)
            } else {
                240_000
            };
            if total >= threshold {
                row.plays = row.plays.saturating_add(1);
                self.heard = None;
            } else {
                self.heard = Some(total);
            }
        }
        if let Some(year) = track.year && row.extra.get("year").and_then(|v| v.as_u64()) != Some(year.into()) {
            row.extra.insert("year".into(), year.into());
        }
    }

    pub fn save(&mut self, profile: &Path) -> Result<()> {
        if !self.days.values().any(|day| day.dirty) {
            return Ok(());
        }
        let dir = profile.join("listening");
        std::fs::create_dir_all(&dir)?;
        let mut failure = None;
        for (&date, day) in &mut self.days {
            if day.dirty && let Err(error) = day.save(&dir, date) {
                failure = Some(Error::other(format!("Статистика за {date}: {error}")));
            }
        }
        self.days.retain(|&date, day| date == self.latest || day.dirty);
        failure.map_or(Ok(()), Err)
    }
}

fn local_day(ms: i64) -> (i32, u64) {
    let seconds = ms.div_euclid(1000) as libc::time_t;
    let mut time = std::mem::MaybeUninit::uninit();
    // localtime_r заполняет переданную структуру и учитывает часовой пояс устройства.
    let time = unsafe {
        let result = libc::localtime_r(&seconds, time.as_mut_ptr());
        assert!(!result.is_null(), "Дата вне диапазона системных часов");
        time.assume_init()
    };
    let date = (time.tm_year + 1900) * 10000 + (time.tm_mon + 1) * 100 + time.tm_mday;
    let seconds = (time.tm_hour * 60 + time.tm_min) * 60 + time.tm_sec;
    (date, seconds as u64 * 1000 + ms.rem_euclid(1000) as u64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::library;
    use serde_json::{Value, json};
    use std::fs;
    use std::os::unix::fs::MetadataExt;

    #[test]
    fn midnight_legacy_data_and_retry() -> Result<()> {
        let root = std::env::temp_dir().join(format!("test-listening-{}", std::process::id()));
        let dir = root.join("listening");
        fs::create_dir(&root)?;
        fs::create_dir(&dir)?;
        pereliv_engine::wav::write_wav(&root.join("Песня.wav"), 8000, &[0.; 1600]);
        let mut scan = library::initial(&root)?;
        let mut track = library::load(&mut scan, None, "own", false)?.remove(0);
        assert!(track.tags().is_none());
        assert_eq!(track.key, "Песня\0\0");
        track.duration_ms = 8_000;
        track.year = Some(1996);
        let noon = 1_767_268_800_000;
        let midnight = noon - local_day(noon).1 as i64;
        let path = |date: i32| dir.join(format!("{:04}-{:02}-{:02}.json", date / 10000, date / 100 % 100, date % 100));
        let before = path(local_day(midnight - 1).0);
        let after = path(local_day(midnight).0);
        let read = |file: &Path| -> Value { serde_json::from_slice(&fs::read(file).unwrap()).unwrap() };
        let legacy = json!({
            "Старый трек": {"ms":750, "plays":1},
            (&track.key): {"ms":300, "plays":2, "future":true}
        });
        fs::write(&before, legacy.to_string())?;
        let mut stats = Listening::default();
        stats.start(None, true);
        stats.add(&track, 3500, midnight - 250);
        stats.start(None, false);
        stats.add(&track, 1000, midnight + 750);
        stats.save(&root)?;
        let first = read(&before);
        assert_eq!(first["Старый трек"], legacy["Старый трек"]);
        assert_eq!(first[&track.key], json!({"ms":4050,"plays":2,"year":1996,"future":true}));
        assert_eq!(read(&after)[&track.key], json!({"ms":750,"plays":1,"year":1996}));
        assert_eq!(stats.days.len(), 1);
        let inode = fs::metadata(&after)?.ino();
        stats.save(&root)?;
        assert_eq!(fs::metadata(&after)?.ino(), inode);
        stats.add(&track, 5000, midnight + 5750);
        stats.start(None, true);
        stats.add(&track, 4000, midnight + 9750);
        stats.save(&root)?;
        assert_eq!(read(&after)[&track.key]["plays"], 2);

        fs::rename(&after, after.with_extension("json.good"))?;
        let bad = br#"{"x":{"ms":-1,"plays":0}}"#;
        fs::write(&after, bad)?;
        track.year = None;
        track.duration_ms = 600_000;
        let mut stats = Listening::default();
        stats.start(None, true);
        stats.add(&track, 239_999, midnight + 300_000);
        stats.save(&root)?;
        assert_eq!(fs::read(after.with_extension("json.broken"))?, bad);
        assert_eq!(read(&after)[&track.key], json!({"ms":249749,"plays":2,"year":1996}));
        stats.add(&track, 1, midnight + 300_001);
        fs::remove_file(&after)?;
        fs::create_dir(&after)?;
        assert!(stats.save(&root).is_err());
        fs::remove_dir(&after)?;
        stats.save(&root)?;
        assert_eq!(read(&after)[&track.key], json!({"ms":249750,"plays":3,"year":1996}));
        fs::remove_dir_all(root)?;
        Ok(())
    }
}
