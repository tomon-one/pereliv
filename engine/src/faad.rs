//! Запасной декодер AAC на FAAD2 (`vendor/faad2`) для HE-AAC, которого symphonia не умеет;
//! файл по-прежнему разбирает symphonia, сюда приходят только пакеты звука.

use std::ffi::{c_char, c_long, c_uchar, c_ulong, c_void};

#[repr(C)]
struct Config {
    def_object_type: c_uchar,
    def_sample_rate: c_ulong,
    output_format: c_uchar,
    down_matrix: c_uchar,
    use_old_adts_format: c_uchar,
    dont_up_sample_implicit_sbr: c_uchar,
}

#[repr(C)]
struct FrameInfo {
    bytes_consumed: c_ulong,
    samples: c_ulong,
    channels: c_uchar,
    error: c_uchar,
    sample_rate: c_ulong,
    sbr: c_uchar,
    object_type: c_uchar,
    header_type: c_uchar,
    num_front_channels: c_uchar,
    num_side_channels: c_uchar,
    num_back_channels: c_uchar,
    num_lfe_channels: c_uchar,
    channel_position: [c_uchar; 64],
    ps: c_uchar,
}

const FMT_FLOAT: c_uchar = 4;

unsafe extern "C" {
    fn NeAACDecOpen() -> *mut c_void;
    fn NeAACDecGetCurrentConfiguration(handle: *mut c_void) -> *mut Config;
    fn NeAACDecSetConfiguration(handle: *mut c_void, config: *mut Config) -> c_uchar;
    fn NeAACDecInit2(
        handle: *mut c_void,
        config: *mut c_uchar,
        size: c_ulong,
        rate: *mut c_ulong,
        channels: *mut c_uchar,
    ) -> c_char;
    fn NeAACDecDecode(handle: *mut c_void, info: *mut FrameInfo, buffer: *mut c_uchar, size: c_ulong) -> *mut c_void;
    fn NeAACDecPostSeekReset(handle: *mut c_void, frame: c_long);
    fn NeAACDecClose(handle: *mut c_void);
}

pub struct Faad {
    handle: *mut c_void,
    /// С SBR — удвоенная частота ядра.
    pub rate: u32,
    /// Больше двух каналов FAAD2 сводит сам.
    pub channels: usize,
}

// Декодер живёт в одном потоке чтения и туда же переезжает целиком
unsafe impl Send for Faad {}

impl Faad {
    pub fn new(config: &[u8]) -> Option<Faad> {
        // SAFETY: порядок FAAD2: открыть, настроить, начать с конфигурации; указатели живут на время вызова
        unsafe {
            let handle = NeAACDecOpen();
            if handle.is_null() {
                return None;
            }
            let settings = NeAACDecGetCurrentConfiguration(handle);
            (*settings).output_format = FMT_FLOAT;
            (*settings).down_matrix = 1;
            NeAACDecSetConfiguration(handle, settings);
            let mut bytes = config.to_vec();
            let mut rate: c_ulong = 0;
            let mut channels: c_uchar = 0;
            if NeAACDecInit2(handle, bytes.as_mut_ptr(), bytes.len() as c_ulong, &mut rate, &mut channels) != 0 {
                NeAACDecClose(handle);
                return None;
            }
            // При frame=0 FAAD2 сам выкидывает первый блок. Начало по edit list
            // уже обрезает Reader, которому нужны все кадры с их исходными PTS.
            NeAACDecPostSeekReset(handle, 1);
            Some(Faad { handle, rate: rate as u32, channels: channels.max(1) as usize })
        }
    }

    pub fn decode(&mut self, packet: &[u8], out: &mut Vec<f32>) -> bool {
        let mut data = packet.to_vec();
        // SAFETY: нули допустимы; выход — буфер FAAD2 до следующего вызова, читаем сразу
        unsafe {
            let mut info: FrameInfo = std::mem::zeroed();
            let pcm = NeAACDecDecode(self.handle, &mut info, data.as_mut_ptr(), data.len() as c_ulong) as *const f32;
            if info.error != 0 || pcm.is_null() {
                return false;
            }
            let channels = (info.channels as usize).max(1);
            let samples = std::slice::from_raw_parts(pcm, info.samples as usize);
            out.reserve(samples.len() / channels * 2);
            for frame in samples.chunks_exact(channels) {
                let left = frame[0];
                let right = if channels > 1 { frame[1] } else { left };
                out.push(left);
                out.push(right);
            }
        }
        true
    }

    pub fn reset(&mut self) {
        // SAFETY: дескриптор открыт, пока жив `Faad`
        unsafe { NeAACDecPostSeekReset(self.handle, -1) }
    }
}

impl Drop for Faad {
    fn drop(&mut self) {
        // SAFETY: закрываем ровно один раз
        unsafe { NeAACDecClose(self.handle) }
    }
}
