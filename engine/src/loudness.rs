//! Одинаковая громкость: EBU R128, уровень −18 LUFS (ReplayGain 2).
//! Чужим и старым (к −14) поправкам в теге не верим: каждый файл один раз мерит сам «Перелив».

use std::path::Path;

use ebur128::{EbuR128, Mode};

use crate::decode::{ReadError, Reader};

pub const TARGET_LUFS: f64 = -18.0;

/// Пределы поправки. Вверх держит пик (−1 дБ до предела оцифровки), этот потолок — запасной.
pub const MAX_BOOST_DB: f64 = 15.0;

const MAX_PEAK_DB: f64 = 3.0;
pub const MAX_CUT_DB: f64 = -20.0;

/// Запас до предела оцифровки: выше него не поднимаем ни при каком замере.
pub const HEADROOM_DB: f64 = -1.0;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Measurement {
    pub lufs: f64,
    pub peak_db: f64,
}

impl Measurement {
    pub fn gain_db(&self) -> f64 {
        if self.lufs.is_nan() || self.lufs <= -70.0 {
            return 0.0;
        }
        // Выброс битого кадра не должен тянуть вниз всю дорожку
        let ceiling = HEADROOM_DB - self.peak_db.min(MAX_PEAK_DB);
        let gain = (TARGET_LUFS - self.lufs).min(ceiling).clamp(MAX_CUT_DB, MAX_BOOST_DB);
        (gain * 10.0).round() / 10.0
    }
}

/// Дальше пределов замера ([`MAX_CUT_DB`], [`MAX_BOOST_DB`]) не уходит, что бы ни пришло из памяти плеера.
pub fn db_to_amplitude(db: f64) -> f32 {
    if db.is_nan() {
        return 1.0;
    }
    10f64.powf(db.clamp(MAX_CUT_DB, MAX_BOOST_DB) / 20.0) as f32
}

/// Невнятное — `None`, не ноль: ноль значит «замерено, править не надо».
pub fn parse_replay_gain(raw: &str) -> Option<f64> {
    let raw = raw.trim();
    let start = raw.find(|c: char| c.is_ascii_digit() || c == '-' || c == '+')?;
    let rest = &raw[start..];
    let mut end = 0;
    let mut seen_digit = false;
    let mut seen_point = false;
    for (i, c) in rest.char_indices() {
        let ok = match c {
            '-' | '+' => i == 0,
            '0'..='9' => {
                seen_digit = true;
                true
            }
            '.' | ',' if !seen_point && seen_digit => {
                seen_point = true;
                true
            }
            _ => false,
        };
        if !ok {
            break;
        }
        end = i + c.len_utf8();
    }
    let number = rest[..end].trim_end_matches(['.', ',']).replace(',', ".");
    let value: f64 = number.parse().ok()?;
    if !value.is_finite() || !(-60.0..=60.0).contains(&value) {
        return None;
    }
    Some(value)
}

pub fn format_replay_gain(db: f64) -> String {
    format!("{}{:.2} dB", if db >= 0.0 { "+" } else { "" }, db)
}

pub struct Meter {
    inner: EbuR128,
}

impl Meter {
    pub fn new(rate: u32) -> Meter {
        let inner = EbuR128::new(2, rate, Mode::I | Mode::TRUE_PEAK)
            .expect("замер R128: два канала и частота файла всегда допустимы");
        Meter { inner }
    }

    pub fn add(&mut self, stereo: &[f32]) {
        // Ошибка здесь — только при нечётной длине, а её не бывает
        let _ = self.inner.add_frames_f32(stereo);
    }

    pub fn finish(&self) -> Measurement {
        let lufs = self.inner.loudness_global().unwrap_or(f64::NAN);
        let peak = (0..2)
            .filter_map(|ch| self.inner.true_peak(ch).ok())
            .fold(0.0f64, f64::max);
        let peak_db = if peak > 0.0 { 20.0 * peak.log10() } else { -120.0 };
        Measurement { lufs, peak_db }
    }
}

pub fn measure(path: &Path) -> Result<Measurement, ReadError> {
    let mut reader = Reader::open(path)?;
    let mut meter = Meter::new(reader.rate);
    let mut chunk = Vec::new();
    loop {
        chunk.clear();
        if !reader.read(&mut chunk)? {
            break;
        }
        meter.add(&chunk);
    }
    Ok(meter.finish())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn amplitude_stays_within_measured_limits() {
        assert_eq!(db_to_amplitude(f64::NAN), 1.0);
        assert_eq!(db_to_amplitude(200.0), db_to_amplitude(MAX_BOOST_DB));
        assert_eq!(db_to_amplitude(-200.0), db_to_amplitude(MAX_CUT_DB));
        assert!((db_to_amplitude(0.0) - 1.0).abs() < 1e-6);
        assert!((db_to_amplitude(-6.0) - 0.501_187).abs() < 1e-5);
        assert!((db_to_amplitude(6.0) - 1.995_262).abs() < 1e-5);
    }

    #[test]
    fn peak_is_in_decibels_and_silence_is_the_floor() {
        let rate = 48_000;
        let mut meter = Meter::new(rate);
        let half: Vec<f32> = (0..rate as usize).flat_map(|i| {
            let v = 0.5 * (2.0 * std::f32::consts::PI * 997.0 * i as f32 / rate as f32).sin();
            [v, v]
        }).collect();
        meter.add(&half);
        let m = meter.finish();
        assert!((m.peak_db + 6.02).abs() < 0.3, "{m:?}");
        let mut quiet = Meter::new(rate);
        quiet.add(&vec![0.0; rate as usize * 2]);
        let q = quiet.finish();
        assert_eq!(q.peak_db, -120.0);
        assert_eq!(q.gain_db(), 0.0);
    }

    #[test]
    fn measure_reads_a_whole_file() {
        let rate = 48_000u32;
        let frames = rate as usize * 4;
        let mut b = b"RIFF".to_vec();
        b.extend_from_slice(&(36 + frames as u32 * 4).to_le_bytes());
        b.extend_from_slice(b"WAVEfmt ");
        b.extend_from_slice(&16u32.to_le_bytes());
        b.extend_from_slice(&[1, 0, 2, 0]);
        b.extend_from_slice(&rate.to_le_bytes());
        b.extend_from_slice(&(rate * 4).to_le_bytes());
        b.extend_from_slice(&[4, 0, 16, 0]);
        b.extend_from_slice(b"data");
        b.extend_from_slice(&(frames as u32 * 4).to_le_bytes());
        for i in 0..frames {
            let v = (0.1 * 32767.0 * (2.0 * std::f64::consts::PI * 1000.0 * i as f64 / rate as f64).sin()) as i16;
            b.extend_from_slice(&v.to_le_bytes());
            b.extend_from_slice(&v.to_le_bytes());
        }
        let path = std::env::temp_dir().join(format!("pereliv-measure-{}.wav", std::process::id()));
        std::fs::write(&path, &b).unwrap();
        let m = measure(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        assert!((m.lufs + 20.0).abs() < 0.2, "{m:?}");
        assert_eq!(m.gain_db(), 2.0);
    }

    #[test]
    fn gain_follows_the_rule() {
        let m = |lufs, peak_db| Measurement { lufs, peak_db };
        assert_eq!(m(-8.0, -0.1).gain_db(), -10.0);
        assert_eq!(m(-30.0, -20.0).gain_db(), 12.0);
        // Тихий с резким пиком — до пика, не до цели
        assert_eq!(m(-30.0, -6.0).gain_db(), 5.0);
        assert_eq!(m(-45.0, -30.0).gain_db(), 15.0);
        assert_eq!(m(-24.0, -3.0).gain_db(), 2.0);
        assert_eq!(m(10.0, 0.0).gain_db(), -20.0);
        assert_eq!(m(-80.0, -90.0).gain_db(), 0.0);
        assert_eq!(m(f64::NAN, 0.0).gain_db(), 0.0);
    }

    #[test]
    fn tag_values_parse_like_the_old_player() {
        assert_eq!(parse_replay_gain("-3.20 dB"), Some(-3.2));
        assert_eq!(parse_replay_gain("+1,5 dB"), Some(1.5));
        assert_eq!(parse_replay_gain(" 0.00 dB"), Some(0.0));
        assert_eq!(parse_replay_gain("dB"), None);
        assert_eq!(parse_replay_gain("-99 dB"), None);
        assert_eq!(parse_replay_gain(&format_replay_gain(-4.0)), Some(-4.0));
        assert_eq!(format_replay_gain(2.5), "+2.50 dB");
        // Знак — только первым; вторая точка и хвост — конец числа
        assert_eq!(parse_replay_gain("3-4 dB"), Some(3.0));
        assert_eq!(parse_replay_gain("1.2.3"), Some(1.2));
        assert_eq!(parse_replay_gain("5. dB"), Some(5.0));
        assert_eq!(parse_replay_gain("gain: -2 dB"), Some(-2.0));
    }

    #[test]
    fn sine_measures_where_the_standard_says() {
        // Синус 1 кГц в −20 дБ — −20 LUFS (EBU Tech 3341)
        let rate = 48_000;
        let mut meter = Meter::new(rate);
        let samples: Vec<f32> = (0..rate as usize * 5)
            .flat_map(|i| {
                let v = 0.1 * (2.0 * std::f32::consts::PI * 1000.0 * i as f32 / rate as f32).sin();
                [v, v]
            })
            .collect();
        meter.add(&samples);
        let result = meter.finish();
        assert!((result.lufs + 20.0).abs() < 0.1, "{result:?}");
        assert!((result.peak_db + 20.0).abs() < 0.2, "{result:?}");
    }
}
