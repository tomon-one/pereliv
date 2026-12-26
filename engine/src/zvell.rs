//! Потоковый декодер ZVLG v6 через C API ZVELL.
use crate::i18n::tr;
use std::fs::File;
use std::io;
use std::os::fd::IntoRawFd;
use std::ptr::{self, NonNull};

use libc::{FILE, c_void};
use symphonia::core::io::BufReader;
use symphonia::core::meta::{MetadataBuilder, MetadataRevision};
use symphonia::default::meta::embedded::flac::{
    FLAC_METADATA_INFO, read_flac_comment_block, read_flac_picture_block,
};

use crate::decode::{MAX_RATE, MIN_RATE, ReadError};

// Верхняя граница проверяется по заголовку подключённой библиотеки в build.rs.
const BLOCK: usize = 3968;

#[repr(C)]
struct Info {
    rate: u32,
    bits: u32,
    channels: u32,
    frames: u64,
    metadata: *const u8,
    metadata_size: u32,
}

unsafe extern "C" {
    fn zvell_decoder(file: *mut FILE, info: *mut Info) -> *mut c_void;
    fn zvell_decoder_audio(file: *mut FILE, info: *mut Info) -> *mut c_void;
    fn zvell_read(stream: *mut c_void, pcm: *mut i32, capacity: u32) -> i32;
    fn zvell_seek(stream: *mut c_void, frame: u64) -> i32;
    fn zvell_release_metadata(stream: *mut c_void);
    fn zvell_free(stream: *mut c_void);
}

pub(crate) struct Decoder {
    stream: Option<NonNull<c_void>>,
    file: NonNull<FILE>,
    pcm: Vec<i32>,
    scale: f32,
}

// Один владелец, один FILE и отдельное состояние декодера. Все вызовы требуют &mut.
unsafe impl Send for Decoder {}

impl Drop for Decoder {
    fn drop(&mut self) {
        unsafe {
            if let Some(stream) = self.stream { zvell_free(stream.as_ptr()); }
            libc::fclose(self.file.as_ptr());
        }
    }
}

impl Decoder {
    pub fn open(file: File, with_metadata: bool) -> Result<(Self, u32, u64, Option<MetadataRevision>), ReadError> {
        let fd = file.into_raw_fd();
        let file = match NonNull::new(unsafe { libc::fdopen(fd, c"rb".as_ptr()) }) {
            Some(file) => file,
            None => {
                let error = io::Error::last_os_error();
                unsafe { libc::close(fd) };
                return Err(ReadError::Open(error));
            }
        };
        let mut decoder = Self { file, stream: None, pcm: Vec::new(), scale: 0.0 };
        let mut info = Info { rate: 0, bits: 0, channels: 0, frames: 0, metadata: ptr::null(), metadata_size: 0 };
        let stream = unsafe {
            if with_metadata { zvell_decoder(file.as_ptr(), &mut info) }
            else { zvell_decoder_audio(file.as_ptr(), &mut info) }
        };
        let Some(stream) = NonNull::new(stream) else {
            return Err(ReadError::Broken(tr("не читается заголовок ZVLG v6").into()));
        };
        decoder.stream = Some(stream);
        if info.channels != 2 || !matches!(info.bits, 16 | 24) || !(MIN_RATE..=MAX_RATE).contains(&info.rate) {
            return Err(ReadError::Unsupported(tr("параметры ZVLG").into()));
        }
        decoder.scale = 1.0 / (1u32 << (info.bits - 1)) as f32;
        let metadata = if info.metadata_size == 0 { None } else {
            let bytes = unsafe { std::slice::from_raw_parts(info.metadata, info.metadata_size as usize) };
            let result = read_metadata(bytes);
            unsafe { zvell_release_metadata(stream.as_ptr()) };
            Some(result?)
        };
        Ok((decoder, info.rate, info.frames, metadata))
    }

    pub fn read(&mut self, out: &mut Vec<f32>) -> Result<bool, ReadError> {
        self.pcm.resize(BLOCK * 2, 0);
        let count = unsafe { zvell_read(self.stream.unwrap().as_ptr(), self.pcm.as_mut_ptr(), BLOCK as u32) };
        if !(0..=BLOCK as i32).contains(&count) {
            return Err(ReadError::Broken(tr("не читается блок ZVLG").into()));
        }
        out.extend(self.pcm[..count as usize * 2].iter().map(|&sample| sample as f32 * self.scale));
        Ok(count != 0)
    }

    pub fn seek(&mut self, frame: u64) -> Result<(), ReadError> {
        if unsafe { zvell_seek(self.stream.unwrap().as_ptr(), frame) } == 1 { Ok(()) }
        else { Err(ReadError::Broken(tr("не удалось перемотать ZVLG").into())) }
    }
}

fn read_metadata(mut bytes: &[u8]) -> Result<MetadataRevision, ReadError> {
    let bad = || ReadError::Broken(tr("неверный блок метаданных ZVLG").into());
    let mut metadata = MetadataBuilder::new(FLAC_METADATA_INFO);
    while !bytes.is_empty() {
        let header: [u8; 4] = bytes.get(..4).ok_or_else(bad)?.try_into().unwrap();
        let len = (u32::from_be_bytes(header) & 0x00ff_ffff) as usize;
        let body = bytes.get(4..4 + len).ok_or_else(bad)?;
        match header[0] & 127 {
            4 => read_flac_comment_block(&mut BufReader::new(body), &mut metadata).map_err(|e| ReadError::Broken(e.to_string()))?,
            6 => { metadata.add_visual(read_flac_picture_block(&mut BufReader::new(body)).map_err(|e| ReadError::Broken(e.to_string()))?); }
            _ => {}
        }
        bytes = &bytes[4 + len..];
    }
    Ok(metadata.build())
}

/// CRC-32C заголовка и блоков метаданных ZVLG v6, до финальной инверсии.
pub(crate) fn crc(mut state: u32, bytes: &[u8]) -> u32 {
    const TABLE: [u32; 256] = {
        let mut table = [0; 256];
        let mut i = 0;
        while i < 256 {
            let mut value = i as u32;
            let mut bit = 0;
            while bit < 8 {
                value = (value >> 1) ^ if value & 1 == 0 { 0 } else { 0x82f63b78 };
                bit += 1;
            }
            table[i] = value;
            i += 1;
        }
        table
    };
    for &byte in bytes {
        state = (state >> 8) ^ TABLE[(state as u8 ^ byte) as usize];
    }
    state
}
