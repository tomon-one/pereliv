//! APE и WMA. Дескриптор остаётся у Rust до освобождения AVIO.
use crate::decode::{ReadError, weights};
use crate::i18n::tr;
use std::ffi::{CStr, c_char, c_void};
use std::fs::File;
use std::os::fd::AsRawFd;
use std::ptr::NonNull;
use symphonia::core::audio::{Channels, Position};
use symphonia::core::common::FourCc;
use symphonia::core::meta::{MetadataBuilder, MetadataId, MetadataInfo, MetadataRevision, RawValue, StandardTag, StandardVisualKey, Tag, Visual};

type Source = *mut c_void;
unsafe extern "C" {
    fn legacy_open(fd: i32, ape: i32, rate: *mut u32, channels: *mut i32, frames: *mut i64, mask: *mut u64) -> Source;
    fn legacy_close(s: Source);
    fn legacy_read(s: Source, rate: u32, channels: i32, out: *mut f32, mix: *const [f32; 2]) -> i32;
    fn legacy_seek(s: Source, target: i64) -> i32;
    fn legacy_field(s: Source, key: *const c_char) -> *const c_char;
    fn legacy_cover(s: Source, len: *mut i32) -> *const u8;
}

pub struct Decoder {
    ptr: NonNull<c_void>,
    _file: File,
    mix: Vec<[f32; 2]>,
    pub rate: u32,
    pub frames: Option<u64>,
}

// Один владелец, только последовательный доступ к декодеру.
unsafe impl Send for Decoder {}
impl Drop for Decoder {
    fn drop(&mut self) { unsafe { legacy_close(self.ptr.as_ptr()) } }
}

fn broken() -> ReadError { ReadError::Broken(tr("ошибка чтения APE или WMA").into()) }

impl Decoder {
    pub fn open(file: File, ape: bool) -> Result<Self, ReadError> {
        let (mut rate, mut channels, mut frames, mut mask) = (0, 0, 0, 0);
        let source = unsafe { legacy_open(file.as_raw_fd(), ape.into(), &mut rate, &mut channels, &mut frames, &mut mask) };
        let ptr = NonNull::new(source).ok_or_else(|| ReadError::Unsupported(tr("не удалось открыть поток APE или WMA").into()))?;
        let mix = match channels {
            1 => vec![[1., 1.]],
            2 => vec![[1., 0.], [0., 1.]],
            _ => {
                let layout = Position::from_wave_channel_mask(mask as u32)
                    .filter(|_| mask.count_ones() == channels as u32 && mask <= u32::MAX as u64)
                    .map(Channels::Positioned).unwrap_or(Channels::Discrete(channels as u16));
                weights(&layout).into_iter().map(|(l,r)| [l,r]).collect()
            }
        };
        Ok(Self { ptr, _file: file, mix, rate, frames: frames.try_into().ok() })
    }

    pub fn channels(&self) -> usize { self.mix.len() }

    pub fn read(&mut self, out: &mut Vec<f32>) -> Result<bool, ReadError> {
        // legacy_read не пишет больше 2048 стереокадров и заполняет только возвращённую часть.
        out.reserve(2048 * 2);
        let n = unsafe { legacy_read(self.ptr.as_ptr(), self.rate, self.mix.len() as i32,
            out.spare_capacity_mut().as_mut_ptr().cast(), self.mix.as_ptr()) };
        if n == -2 { return Err(ReadError::Unsupported(tr("вариант кодека не поддерживается").into())); }
        if !(0..=2048).contains(&n) { return Err(broken()); }
        unsafe { out.set_len(out.len() + 2 * n as usize) };
        Ok(n > 0)
    }

    pub fn seek(&mut self, frame: u64) -> Result<(), ReadError> {
        let target = frame.min(self.frames.unwrap_or(i64::MAX as u64));
        if unsafe { legacy_seek(self.ptr.as_ptr(), target as i64) } < 0 { Err(broken()) } else { Ok(()) }
    }

    pub fn metadata(&self, ape: bool) -> MetadataRevision {
        use StandardTag::*;
        let mut meta = MetadataBuilder::new(MetadataInfo {
            metadata: MetadataId::new(FourCc::new(if ape { *b"APE2" } else { *b"ASF " })),
            short_name: if ape { "ape" } else { "asf" }, long_name: if ape { "APEv2" } else { "ASF" },
        });
        for (key, kind) in [(c"title", TrackTitle as fn(_) -> _), (c"artist", Artist),
            (c"album", Album), (c"album_artist", AlbumArtist), (c"Album Artist", AlbumArtist),
            (c"WM/Year", ReleaseDate), (c"date", ReleaseDate), (c"year", ReleaseDate),
            (c"genre", Genre), (c"REPLAYGAIN_TRACK_GAIN", ReplayGainTrackGain)] {
            let value = unsafe { legacy_field(self.ptr.as_ptr(), key.as_ptr()) };
            if value.is_null() { continue; }
            let value: std::sync::Arc<String> = unsafe { CStr::from_ptr(value) }.to_string_lossy().into_owned().into();
            meta.add_tag(Tag::new_from_parts(key.to_str().unwrap(), RawValue::String(value.clone()), Some(kind(value))));
        }
        let mut len = 0;
        let cover = unsafe { legacy_cover(self.ptr.as_ptr(), &mut len) };
        if !cover.is_null() && len > 0 {
            let data = unsafe { std::slice::from_raw_parts(cover, len as usize) };
            meta.add_visual(Visual { media_type: None, dimensions: None, color_mode: None,
                usage: Some(StandardVisualKey::FrontCover), tags: Vec::new(), data: data.into() });
        }
        meta.build()
    }
}
