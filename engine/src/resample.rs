//! Поток трека с частотой выхода: два трека сводятся в один поток,
//! поэтому частота у обоих — карты, а не файла.

use crate::i18n::tr;
use std::path::Path;

use rubato::audioadapter_buffers::direct::InterleavedSlice;
use rubato::{Fft, FixedSync, Indexing, Resampler};

use crate::decode::{ReadError, Reader};

const CHUNK: usize = 1024;

pub struct Stream {
    reader: Reader,
    resampler: Option<Fft<f32>>,
    input: Vec<f32>,
    ready: Vec<f32>,
    ready_at: usize,
    /// Сколько первых кадров выхода — задержка самой смены частоты.
    delay_left: usize,
    in_frames: u64,
    out_frames: u64,
    ratio: f64,
    source_done: bool,
    done: bool,
    scratch_out: Vec<f32>,
    pub frames: Option<u64>,
}

impl Stream {
    pub fn open_at(path: &Path, rate: u32, seconds: f64) -> Result<Stream, ReadError> {
        let mut reader = Reader::open(path)?;
        if seconds > 0.0 {
            reader.seek(seconds)?;
        }
        // Длина — от начала файла; сколько осталось, решает тот, кто знает место перемотки
        Stream::from_reader(reader, rate)
    }

    pub fn from_reader(reader: Reader, rate: u32) -> Result<Stream, ReadError> {
        let ratio = rate as f64 / reader.rate as f64;
        let resampler = (reader.rate != rate)
            .then(|| Fft::<f32>::new(reader.rate as usize, rate as usize, CHUNK, 2, FixedSync::Input))
            .transpose()
            .map_err(|e| ReadError::Unsupported(format!("{} {}: {e}", tr("частота"), reader.rate)))?;
        let delay_left = resampler.as_ref().map_or(0, |r| r.output_delay());
        let scratch_len = resampler.as_ref().map_or(0, |r| r.output_frames_max() * 2);
        let frames = reader.frames.map(|f| (f as f64 * ratio).round() as u64);
        Ok(Stream {
            reader,
            resampler,
            input: Vec::with_capacity(CHUNK * 4),
            ready: Vec::with_capacity(CHUNK * 4),
            ready_at: 0,
            delay_left,
            in_frames: 0,
            out_frames: 0,
            ratio,
            source_done: false,
            done: false,
            scratch_out: vec![0.0; scratch_len],
            frames,
        })
    }

    /// Меньше запрошенного — только в конце трека.
    pub fn fill(&mut self, out: &mut [f32]) -> Result<usize, ReadError> {
        let want = out.len() / 2;
        let mut written = 0;
        while written < want {
            let available = (self.ready.len() - self.ready_at) / 2;
            if available == 0 {
                if self.done {
                    break;
                }
                self.ready.clear();
                self.ready_at = 0;
                self.produce()?;
                continue;
            }
            let take = available.min(want - written);
            let from = self.ready_at;
            out[written * 2..(written + take) * 2].copy_from_slice(&self.ready[from..from + take * 2]);
            self.ready_at += take * 2;
            written += take;
        }
        Ok(written)
    }

    fn produce(&mut self) -> Result<(), ReadError> {
        let Some(resampler) = self.resampler.as_mut() else {
            if !self.reader.read(&mut self.ready)? {
                self.done = true;
            }
            return Ok(());
        };

        while !self.source_done && self.input.len() / 2 < resampler.input_frames_next() {
            let before = self.input.len();
            if !self.reader.read(&mut self.input)? {
                self.source_done = true;
            }
            self.in_frames += ((self.input.len() - before) / 2) as u64;
        }

        let need = resampler.input_frames_next();
        let have = self.input.len() / 2;
        let mut indexing = Indexing::new();
        if have < need {
            // Тишиной выталкиваем задержку смены частоты
            indexing.partial_len = Some(have);
        }
        let used_input = have.min(need);
        let input = InterleavedSlice::new(&self.input[..], 2, have)
            .expect("вход смены частоты: длина кратна двум каналам");
        let out_capacity = self.scratch_out.len() / 2;
        let mut output = InterleavedSlice::new_mut(&mut self.scratch_out[..], 2, out_capacity)
            .expect("выход смены частоты: длина кратна двум каналам");
        let (_, produced) = resampler
            .process_into_buffer(&input, &mut output, Some(&indexing))
            .map_err(|e| ReadError::Broken(format!("{}: {e}", tr("смена частоты"))))?;
        self.input.drain(..used_input * 2);

        let mut frames = &self.scratch_out[..produced * 2];
        if self.delay_left > 0 {
            let skip = self.delay_left.min(produced);
            self.delay_left -= skip;
            frames = &frames[skip * 2..];
        }
        // Хвост тишины от смены частоты не выпускаем, иначе стык не сойдётся
        let mut count = (frames.len() / 2) as u64;
        if self.source_done && self.input.is_empty() {
            let expected = (self.in_frames as f64 * self.ratio).round() as u64;
            let room = expected.saturating_sub(self.out_frames);
            if count >= room {
                count = room;
                self.done = true;
            }
        }
        self.ready.extend_from_slice(&frames[..count as usize * 2]);
        self.out_frames += count;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wav::write_wav;

    #[test]
    fn length_and_level_survive_the_rate_change() {
        let dir = std::env::temp_dir().join(format!("pereliv-resample-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("dc.wav");
        write_wav(&path, 44_100, &vec![0.5; 44_100 * 3 / 2 * 2]);
        let mut stream = Stream::open_at(&path, 48_000, 0.0).unwrap();
        let mut all = Vec::new();
        let mut buf = vec![0.0; 777 * 2];
        // С верхней границей: источник кончился, а fill всё отдаёт — это ошибка, а не вечный цикл
        for _ in 0..1000 {
            let n = stream.fill(&mut buf).unwrap();
            all.extend_from_slice(&buf[..n * 2]);
            if n < 777 {
                break;
            }
        }
        assert_eq!(all.len() / 2, 72_000, "1,5 с при 48 000 — ровно 72 000 кадров");
        let middle = &all[30_000 * 2..40_000 * 2];
        assert!(middle.iter().all(|v| (v - 0.5).abs() < 0.01));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn rate_change_does_not_shift_sound_in_time() {
        let dir = std::env::temp_dir().join(format!("pereliv-step-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("step.wav");
        // Полсекунды тишины, потом ступенька: после смены частоты она там же, задержка фильтра срезана
        let samples: Vec<f32> = (0..44_100).flat_map(|i| if i < 22_050 { [0.0, 0.0] } else { [0.5, 0.5] }).collect();
        write_wav(&path, 44_100, &samples);
        let mut stream = Stream::open_at(&path, 48_000, 0.0).unwrap();
        let mut all = Vec::new();
        let mut buf = vec![0.0; 1000 * 2];
        for _ in 0..1000 {
            let n = stream.fill(&mut buf).unwrap();
            all.extend_from_slice(&buf[..n * 2]);
            if n < 1000 {
                break;
            }
        }
        let step = all.chunks(2).position(|f| f[0] > 0.25).unwrap();
        assert!(step.abs_diff(24_000) < 8, "ступенька на кадре {step}, а не 24 000");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn same_rate_passes_through_untouched() {
        let dir = std::env::temp_dir().join(format!("pereliv-same-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("ramp.wav");
        let samples: Vec<f32> = (0..2000).map(|i| (i as f32 / 4000.0) - 0.25).collect();
        write_wav(&path, 48_000, &samples);
        let mut stream = Stream::open_at(&path, 48_000, 0.0).unwrap();
        let mut buf = vec![0.0; 4000];
        let n = stream.fill(&mut buf).unwrap();
        assert_eq!(n, 1000);
        for (got, want) in buf[..2000].iter().zip(&samples) {
            assert!((got - want).abs() < 1e-4);
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
