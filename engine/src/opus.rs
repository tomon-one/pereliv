//! Декодер Opus на libopus (`vendor/opus`): symphonia Opus не умеет, сюда приходят только пакеты звука.

use crate::i18n::{self, tr};
use std::ffi::{c_int, c_void};

unsafe extern "C" {
    fn opus_decoder_create(rate: i32, channels: c_int, error: *mut c_int) -> *mut c_void;
    fn opus_decode_float(decoder: *mut c_void, data: *const u8, len: i32, pcm: *mut f32, frames: c_int, fec: c_int) -> c_int;
    fn opus_decoder_ctl(decoder: *mut c_void, request: c_int, ...) -> c_int;
    fn opus_decoder_destroy(decoder: *mut c_void);
}

const RESET_STATE: c_int = 4028;
/// Самый длинный пакет — 120 мс при 48 кГц.
const MAX_FRAMES: usize = 5760;

pub struct Opus {
    handle: *mut c_void,
    pub channels: usize,
    /// Сколько кадров в начале выбросить (pre-skip из OpusHead).
    pub pre_skip: u64,
    gain: f32,
    pcm: Vec<f32>,
}

// Декодер живёт в одном потоке чтения и туда же переезжает целиком
unsafe impl Send for Opus {}

impl Opus {
    /// `head` — OpusHead (extra_data дорожки); больше двух каналов — `Err`.
    pub fn new(head: &[u8]) -> Result<Opus, String> {
        if head.len() < 19 || &head[..8] != b"OpusHead" {
            return Err(tr("нет заголовка Opus").into());
        }
        let channels = head[9] as usize;
        let pre_skip = u16::from_le_bytes([head[10], head[11]]) as u64;
        let gain_db = i16::from_le_bytes([head[16], head[17]]) as f32 / 256.0;
        if head[18] != 0 || !(1..=2).contains(&channels) {
            return Err(i18n::opus_channels(channels));
        }
        let mut error: c_int = 0;
        // SAFETY: создание декодера; ошибка — в `error`, указатель живёт на время вызова
        let handle = unsafe { opus_decoder_create(48_000, channels as c_int, &mut error) };
        if handle.is_null() || error != 0 {
            return Err(format!("{} ({error})", tr("libopus не открылся")));
        }
        let gain = 10f32.powf(gain_db / 20.0);
        Ok(Opus { handle, channels, pre_skip, gain, pcm: vec![0.0; MAX_FRAMES * channels] })
    }

    /// `false` — пакет битый.
    pub fn decode(&mut self, packet: &[u8], out: &mut Vec<f32>) -> bool {
        let (data, len, pcm) = (packet.as_ptr(), packet.len() as i32, self.pcm.as_mut_ptr());
        // SAFETY: буфер вмещает MAX_FRAMES кадров на все каналы; пакет живёт на время вызова
        let frames = unsafe { opus_decode_float(self.handle, data, len, pcm, MAX_FRAMES as c_int, 0) };
        if frames < 0 {
            return false;
        }
        let samples = &self.pcm[..frames as usize * self.channels];
        if self.gain == 1.0 {
            out.extend_from_slice(samples);
        } else {
            out.extend(samples.iter().map(|s| s * self.gain));
        }
        true
    }

    pub fn reset(&mut self) {
        // SAFETY: дескриптор открыт, пока жив `Opus`
        unsafe { opus_decoder_ctl(self.handle, RESET_STATE) };
    }
}

impl Drop for Opus {
    fn drop(&mut self) {
        // SAFETY: закрываем ровно один раз
        unsafe { opus_decoder_destroy(self.handle) }
    }
}

#[cfg(test)]
mod tests {
    use std::process::Command;

    use super::Opus;
    use crate::decode::Reader;

    #[test]
    fn output_gain_from_opus_head_is_applied() {
        let mut head = b"OpusHead".to_vec();
        head.extend_from_slice(&[1, 2]);
        head.extend_from_slice(&312u16.to_le_bytes());
        head.extend_from_slice(&48_000u32.to_le_bytes());
        head.extend_from_slice(&(-6i16 * 256).to_le_bytes());
        head.push(0);
        let opus = Opus::new(&head).unwrap();
        assert!((opus.gain - 0.501_187).abs() < 1e-4, "{}", opus.gain);
        assert_eq!(opus.pre_skip, 312);
    }

    #[test]
    fn opus_aiff_and_caf_play_to_the_exact_length() {
        let dir = std::env::temp_dir().join(format!("pereliv-opus-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        for (name, args) in [
            ("тон.opus", &["-ac", "2", "-c:a", "libopus"][..]),
            ("моно.opus", &["-ac", "1", "-c:a", "libopus"][..]),
            ("тон.aiff", &["-ac", "2", "-c:a", "pcm_s16be"][..]),
            ("тон.caf", &["-ac", "2", "-c:a", "alac"][..]),
        ] {
            let path = dir.join(name);
            let made = Command::new("ffmpeg")
                .args(["-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=2"])
                .args(args)
                .arg(&path)
                .status();
            if !made.is_ok_and(|s| s.success()) {
                crate::no_ffmpeg("Opus, AIFF, CAF");
                return;
            }
            let mut reader = Reader::open(&path).unwrap();
            let mut sound = Vec::new();
            while reader.read(&mut sound).unwrap() {}
            // Без разгона кодека в начале и тишины-добивки в конце
            assert_eq!((sound.len() / 2) as u64, 2 * reader.rate as u64, "{name}");
            assert_eq!(reader.frames, Some(2 * reader.rate as u64), "{name}");
            let peak = sound.iter().fold(0f32, |m, s| m.max(s.abs()));
            assert!(peak > 0.05, "{name}: тишина вместо звука");
        }
        let path = dir.join("объём.opus");
        let made = Command::new("ffmpeg")
            .args(["-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=1", "-ac", "6", "-c:a", "libopus"])
            .arg(&path)
            .status();
        if !made.is_ok_and(|s| s.success()) {
            return crate::no_ffmpeg("Opus 5.1");
        }
        assert!(Reader::open(&path).err().unwrap().to_string().contains("6 каналов"));
    }
}
