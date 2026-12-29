//! WavPack 5.9.0. Один контекст на деку, PCM читается небольшими блоками.
use crate::decode::{ReadError, MIN_RATE, MAX_RATE, weights};
use crate::i18n::tr;
use std::ffi::{c_char, c_void, CStr};
use std::fs::File;
use std::io::{self, Seek, SeekFrom};
use std::os::fd::IntoRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::ptr::NonNull;
use symphonia::core::audio::{Channels, Position};
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::{MetadataReader, MetadataRevision};

type Wv = *mut c_void;
unsafe extern "C" {
    fn pereliv_wv_open(fd: i32, fix: i32, edit: i32) -> Wv;
    fn WavpackCloseFile(ctx: Wv) -> Wv;
    fn WavpackGetNumChannels(ctx: Wv) -> i32;
    fn WavpackGetChannelMask(ctx: Wv) -> i32;
    fn WavpackGetMode(ctx: Wv) -> i32;
    fn WavpackGetSampleRate(ctx: Wv) -> u32;
    fn WavpackGetNumSamples64(ctx: Wv) -> i64;
    fn WavpackGetBytesPerSample(ctx: Wv) -> i32;
    fn WavpackUnpackSamples(ctx: Wv, pcm: *mut i32, frames: u32) -> u32;
    fn WavpackGetNumErrors(ctx: Wv) -> i32;
    fn WavpackSeekSample64(ctx: Wv, frame: i64) -> i32;
    fn WavpackAppendTagItem(ctx: Wv, key: *const c_char, data: *const u8, size: i32) -> i32;
    fn WavpackAppendBinaryTagItem(ctx: Wv, key: *const c_char, data: *const u8, size: i32) -> i32;
    fn WavpackGetNumBinaryTagItems(ctx: Wv) -> i32;
    fn WavpackGetBinaryTagItemIndexed(ctx: Wv, index: i32, key: *mut c_char, size: i32) -> i32;
    fn WavpackDeleteTagItem(ctx: Wv, key: *const c_char) -> i32;
    fn WavpackWriteTag(ctx: Wv) -> i32;
}

pub(crate) struct Context(NonNull<c_void>);
// Владение передаётся вместе с декой. Доступ к контексту только через &mut.
unsafe impl Send for Context {}

impl Drop for Context {
    fn drop(&mut self) { unsafe { WavpackCloseFile(self.0.as_ptr()); } }
}

fn broken() -> ReadError { ReadError::Broken(tr("повреждён поток WavPack").into()) }

fn correction(path: &Path) -> io::Result<Option<File>> {
    if !path.extension().is_some_and(|s| s.eq_ignore_ascii_case("wv")) { return Ok(None); }
    for extension in ["wvc", "WVC"] {
        let sibling = path.with_extension(extension);
        let file = File::options().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(&sibling);
        #[cfg(target_os = "android")]
        let file = match file {
            Err(e) if matches!(e.kind(), io::ErrorKind::NotFound | io::ErrorKind::PermissionDenied)
                && let Some(open) = crate::DOCUMENT_READER.get() => open(&sibling),
            result => result,
        };
        match file {
            Ok(f) if f.metadata()?.is_file() => return Ok(Some(f)),
            Ok(_) => continue,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(None)
}

impl Context {
    fn new(file: File, fix: Option<File>, edit: bool) -> Result<Self, ReadError> {
        let ptr = unsafe { pereliv_wv_open(file.into_raw_fd(), fix.map_or(-1, IntoRawFd::into_raw_fd), edit.into()) };
        NonNull::new(ptr).map(Self).ok_or_else(broken)
    }

    pub fn edit(file: File) -> Result<Self, ReadError> { Self::new(file, None, true) }

    pub fn set(&mut self, key: &CStr, value: &[u8], binary: bool) -> bool {
        let ptr = self.0.as_ptr();
        if value.is_empty() {
            unsafe { while WavpackDeleteTagItem(ptr, key.as_ptr()) != 0 {} }
            return true;
        }
        let Ok(len) = value.len().try_into() else { return false };
        let append = if binary { WavpackAppendBinaryTagItem } else { WavpackAppendTagItem };
        unsafe { append(ptr, key.as_ptr(), value.as_ptr(), len) != 0 }
    }

    pub fn remove_pictures(&mut self) -> bool {
        let ptr = self.0.as_ptr();
        // В APEv2 до 255 байт в имени. Удаляем с конца, чтобы индексы не сдвигались.
        for index in (0..unsafe { WavpackGetNumBinaryTagItems(ptr) }).rev() {
            let mut buf = [0u8; 256];
            let n = unsafe { WavpackGetBinaryTagItemIndexed(ptr, index, buf.as_mut_ptr().cast(), 256) };
            if n <= 0 { return false; }
            let Ok(key) = CStr::from_bytes_until_nul(&buf) else { return false };
            if key.to_bytes().get(..11).is_some_and(|s| s.eq_ignore_ascii_case(b"cover art ("))
                && !self.set(key, &[], true) { return false; }
        }
        true
    }

    pub fn save(&mut self) -> bool { unsafe { WavpackWriteTag(self.0.as_ptr()) != 0 } }
}

pub struct Decoder {
    ctx: Context,
    pub rate: u32,
    pub channels: usize,
    pub frames: Option<u64>,
    pos: u64,
    scale: Option<f32>,
    mix: Vec<(f32, f32)>,
    pcm: Vec<i32>,
}

impl Decoder {
    pub fn open(file: File, original: &Path) -> Result<Self, ReadError> {
        let fix = correction(original).map_err(ReadError::Open)?;
        let paired = fix.is_some();
        let ctx = Context::new(file, fix, false)?;
        let p = ctx.0.as_ptr();
        let (rate, channels, len, mode, bytes, mask) = unsafe {
            (WavpackGetSampleRate(p), WavpackGetNumChannels(p), WavpackGetNumSamples64(p),
             WavpackGetMode(p), WavpackGetBytesPerSample(p), WavpackGetChannelMask(p))
        };
        const MODE_WVC: i32 = 1;
        const MODE_HYBRID: i32 = 4;
        const MODE_FLOAT: i32 = 8;
        if !(MIN_RATE..=MAX_RATE).contains(&rate) || !(1..=32).contains(&channels)
            || !(1..=4).contains(&bytes) || len == 0
            || paired && mode & MODE_HYBRID != 0 && mode & MODE_WVC == 0 {
            return Err(broken());
        }
        let scale = (mode & MODE_FLOAT == 0).then(|| 1.0 / (1u32 << (8 * bytes - 1)) as f32);
        let mix = if channels > 2 {
            let layout = Position::from_wave_channel_mask(mask as u32)
                .filter(|_| mask.count_ones() == channels as u32)
                .map(Channels::Positioned).unwrap_or(Channels::Discrete(channels as u16));
            weights(&layout)
        } else { Vec::new() };
        Ok(Self { ctx, rate, channels: channels as usize, frames: len.try_into().ok(),
            pos: 0, scale, mix, pcm: Vec::new() })
    }

    pub fn read(&mut self, out: &mut Vec<f32>) -> Result<bool, ReadError> {
        const BLOCK: usize = 2048;
        if self.frames == Some(self.pos) { return Ok(false); }
        self.pcm.resize(BLOCK * self.channels, 0);
        let ptr = self.ctx.0.as_ptr();
        let n = unsafe { WavpackUnpackSamples(ptr, self.pcm.as_mut_ptr(), BLOCK as u32) } as usize;
        if unsafe { WavpackGetNumErrors(ptr) } != 0 || n > BLOCK || (n == 0 && self.frames.is_some()) {
            return Err(broken());
        }
        self.pos += n as u64;
        let sample = |v: i32| match self.scale {
            Some(scale) => v as f32 * scale,
            None => f32::from_bits(v as u32),
        };
        out.reserve(2 * n);
        for frame in self.pcm[..n * self.channels].chunks_exact(self.channels) {
            let pair = match frame {
                [v] => [sample(*v); 2],
                [l, r] => [sample(*l), sample(*r)],
                _ => frame.iter().zip(&self.mix).fold([0., 0.], |[l, r], (&v, &(a, b))| {
                    let v = sample(v);
                    [l + a * v, r + b * v]
                }),
            };
            if !pair[0].is_finite() || !pair[1].is_finite() { return Err(broken()); }
            out.extend_from_slice(&pair);
        }
        Ok(n != 0)
    }

    pub fn seek(&mut self, frame: u64) -> Result<(), ReadError> {
        let target = frame.min(self.frames.unwrap_or(i64::MAX as u64));
        if self.frames != Some(target) && unsafe { WavpackSeekSample64(self.ctx.0.as_ptr(), target as i64) } == 0 {
            return Err(ReadError::Broken(tr("ошибка перемотки WavPack").into()));
        }
        self.pos = target;
        Ok(())
    }
}

pub fn metadata(file: File) -> Option<MetadataRevision> {
    let mut stream = MediaSourceStream::new(Box::new(file), Default::default());
    stream.seek(SeekFrom::End(-32)).ok()?;
    let mut reader = symphonia::default::meta::ApeReader::try_new(stream, Default::default()).ok()?;
    Some(reader.read_all().ok()?.revision)
}
