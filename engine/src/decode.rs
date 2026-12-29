//! Чтение файла: из любого известного формата — в стерео f32 с частотой файла.

use crate::i18n::tr;
use std::fs::{self, File};
use std::hash::{DefaultHasher, Hasher};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use symphonia::core::codecs::audio::well_known::{CODEC_ID_AAC, CODEC_ID_ADPCM_IMA_WAV, CODEC_ID_ADPCM_MS, CODEC_ID_FLAC, CODEC_ID_MP3, CODEC_ID_OPUS};
use symphonia::core::audio::{Channels, Position};
use symphonia::core::codecs::audio::{AudioDecoder, AudioDecoderOptions};
use symphonia::core::errors::Error as SymError;
use symphonia::core::formats::probe::Hint;
use symphonia::core::formats::well_known::{FORMAT_ID_CAF, FORMAT_ID_OGG, FORMAT_ID_WAVE};
use symphonia::core::packet::Packet;
use symphonia::core::formats::{FormatOptions, FormatReader, SeekMode, SeekTo, TrackType};
use symphonia::core::io::{MediaSource, MediaSourceStream};
use symphonia::core::meta::{MetadataOptions, MetadataRevision, RawValue, StandardTag};
use symphonia::core::units::{Time, TimeBase};

use crate::faad::Faad;
use crate::opus::Opus;
use crate::resample::Stream;
use crate::loudness::parse_replay_gain;
use crate::tags::id3;

#[derive(Debug)]
pub enum ReadError {
    Open(std::io::Error),
    Unsupported(String),
    Broken(String),
}

impl std::fmt::Display for ReadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ReadError::Open(e) => write!(f, "{}: {e}", tr("файл не открылся")),
            ReadError::Unsupported(e) => write!(f, "{}: {e}", tr("формат не поддерживается")),
            ReadError::Broken(e) => write!(f, "{}: {e}", tr("файл испорчен")),
        }
    }
}

pub const ZVELL_ENABLED: bool = cfg!(feature = "zvell");

enum Codec {
    Legacy(crate::legacy::Decoder),
    WavPack(crate::wavpack::Decoder),
    #[cfg(feature = "zvell")]
    Zvell(crate::zvell::Decoder),
    Symphonia(Box<dyn AudioDecoder>),
    /// HE-AAC: symphonia его не умеет.
    Faad(Faad),
    /// Opus: symphonia разбирает Ogg, но не сам звук.
    Opus(Opus),
}

pub struct Reader {
    format: Option<Box<dyn FormatReader>>,
    first_packet: Option<Box<Packet>>,
    decoder: Codec,
    track_id: u32,
    time_base: Option<TimeBase>,
    pub rate: u32,
    /// Сколько каналов в файле (отдаём всегда два).
    pub channels: usize,
    /// Длина в кадрах по заголовку файла; у некоторых mp3 её нет или она неточна.
    pub frames: Option<u64>,
    pub tag_gain_db: Option<f64>,
    revision: Option<MetadataRevision>,
    skip: u64,
    /// Куда перемотали, в единицах [`Reader::time_base`]: пропуск считается от первого пакета со звуком —
    /// Vorbis после сброса первым пакетом звука не даёт, счёт от места перемотки терял его длину.
    aim: Option<i64>,
    /// На сколько метки пакетов позже времени звука, в единицах [`Reader::time_base`]: pre-skip Opus, правка начала m4a.
    lead: i64,
    /// Ogg: может быть склейкой, перемотка дальше первой части — чтением подряд.
    ogg: bool,
    /// Сколько кадров выхода ещё отбросить: перемотка чтением, после обрезки каждой части.
    drop: u64,
    /// Кадров ещё отдать: Opus добивает последний пакет тишиной. None — до конца файла.
    left: Option<u64>,
    scratch: Vec<f32>,
    ended: bool,
    /// mp3: откуда читает этот читатель; формат сменился посреди файла — symphonia молча кончает, дальше [`Reader::rest`].
    mp3: Option<(PathBuf, u64)>,
    rest: Option<Box<Stream>>,
    cut: Arc<AtomicBool>,
}

pub(crate) const MIN_RATE: u32 = 4_000;
pub(crate) const MAX_RATE: u32 = 768_000;

// FFmpeg может упаковать в CAF только кадры FLAC. Для декодера восстанавливаем
// STREAMINFO из описания дорожки и разрядности первого кадра. Размеры блоков
// переменные, поэтому достаточно разрешённых FLAC границ.
fn caf_flac_info(rate: u32, channels: usize, bits: u32, frame: &[u8]) -> Result<Box<[u8]>, ReadError> {
    let bits = match frame.get(3).map(|byte| (byte >> 1) & 7) {
        Some(0) => bits,
        Some(code) => [0, 8, 12, 0, 16, 20, 24, 32][code as usize],
        None => 0,
    };
    if !(1..=8).contains(&channels) || !(4..=32).contains(&bits) {
        return Err(ReadError::Broken(tr("неизвестны параметры FLAC в CAF").into()));
    }
    let mut info = Box::new([0; 34]);
    info[0..2].copy_from_slice(&16u16.to_be_bytes());
    info[2..4].copy_from_slice(&u16::MAX.to_be_bytes());
    let format = (rate << 12) | ((channels as u32 - 1) << 9) | ((bits - 1) << 4);
    info[10..14].copy_from_slice(&format.to_be_bytes());
    Ok(info)
}

impl Reader {
    pub fn open(path: &Path) -> Result<Reader, ReadError> {
        Self::open_from(path, path, 0, false)
    }

    /// При сканировании нужны также теги и обложки ZVELL и WavPack.
    pub fn open_metadata(path: &Path) -> Result<Reader, ReadError> {
        Self::open_from(path, path, 0, true)
    }

    fn open_from(path: &Path, original: &Path, start: u64, with_metadata: bool) -> Result<Reader, ReadError> {
        use std::io::{Read, Seek};
        let mut file = crate::media_file(path).map_err(ReadError::Open)?;
        if start == 0 {
            let mut head = [0u8; 10];
            let read = file.read(&mut head).map_err(ReadError::Open)?;
            file.rewind().map_err(ReadError::Open)?;
            // Временная копия редактора и копия MediaStore не имеют расширения трека.
            if &head[..4] == b"MAC " || head[..4] == [0x30, 0x26, 0xb2, 0x75] {
                let ape = &head[..4] == b"MAC ";
                let decoder = crate::legacy::Decoder::open(file, ape)?;
                let revision = with_metadata.then(|| decoder.metadata(ape));
                return Ok(Self::block(decoder.rate, decoder.channels(), decoder.frames, revision, Codec::Legacy(decoder)));
            }
            if &head[..4] == b"wvpk" {
                let revision = if with_metadata { crate::wavpack::metadata(crate::media_file(path).map_err(ReadError::Open)?) } else { None };
                let decoder = crate::wavpack::Decoder::open(file, original)?;
                return Ok(Self::block(decoder.rate, decoder.channels, decoder.frames, revision, Codec::WavPack(decoder)));
            }
            #[cfg(feature = "zvell")]
            if &head[..4] == b"ZVLG" {
                let (decoder, rate, frames, revision) = crate::zvell::Decoder::open(file, with_metadata)?;
                return Ok(Self::block(rate, 2, Some(frames), revision, Codec::Zvell(decoder)));
            }
            if read == head.len() && &head[..3] == b"ID3" {
                refuse_deep_chapters(&mut file, &head)?;
            }
        }
        let cut = Arc::new(AtomicBool::new(false));
        let real = file.metadata().map_err(ReadError::Open)?.len();
        let source: Box<dyn MediaSource> = match mp4_cut_at(path) {
            Some((real, whole)) => Box::new(Padded { file, base: 0, real, whole, at: 0, past: cut.clone() }),
            None if start > 0 => {
                std::io::Seek::seek(&mut file, std::io::SeekFrom::Start(start)).map_err(ReadError::Open)?;
                Box::new(Padded { file, base: start, real: real - start, whole: real - start, at: 0, past: cut.clone() })
            }
            // mp3: длину демуксеру не говорить — без Xing он оценивал число кадров по первым 16 и обрезал хвост
            // по этой оценке (VBR — до 10 с из 60). Длину считаем сами по заголовкам кадров ([`mp3_length`])
            None if is_mp3(path) => Box::new(NoLength(file)),
            None => Box::new(file),
        };
        let stream = MediaSourceStream::new(source, Default::default());
        let mut hint = Hint::new();
        if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
            hint.with_extension(ext);
        }
        let mut format = symphonia::default::get_probe()
            .probe(&hint, stream, FormatOptions::default(), MetadataOptions::default())
            .map_err(|e| ReadError::Unsupported(e.to_string()))?;
        let track = format
            .default_track(TrackType::Audio)
            .ok_or_else(|| ReadError::Unsupported(tr("в файле нет звука").into()))?;
        let mut params = track
            .codec_params
            .as_ref()
            .and_then(|p| p.audio())
            .ok_or_else(|| ReadError::Unsupported(tr("в файле нет звука").into()))?
            .clone();
        let track_id = track.id;
        let mut time_base = track.time_base;
        let mut frames = track.num_frames;
        let mut rate = params
            .sample_rate
            .ok_or_else(|| ReadError::Unsupported(tr("частота не указана").into()))?;
        // Испорченный заголовок: передискретизация такой частоты просит гигабайты
        if !(MIN_RATE..=MAX_RATE).contains(&rate) {
            return Err(ReadError::Unsupported(format!("{} {rate} {}", tr("частота"), tr("Гц"))));
        }
        let mut channels = params.channels.as_ref().map(|c| c.count()).unwrap_or(2);
        let caf = format.format_info().format == FORMAT_ID_CAF;
        if caf && time_base.is_none() {
            time_base = TimeBase::try_new(1, rate);
        }
        let caf_mp3 = caf && params.codec == CODEC_ID_MP3;
        let mut skip = if caf_mp3 { u64::from(track.delay.unwrap_or(0)) } else { 0 };
        let mut first_packet = None;
        if caf && params.codec == CODEC_ID_FLAC && params.extra_data.is_none() {
            let first = format.next_packet().map_err(|e| ReadError::Broken(e.to_string()))?
                .ok_or_else(|| ReadError::Broken(tr("нет кадров FLAC в CAF").into()))?;
            params.extra_data = Some(caf_flac_info(rate, channels, params.bits_per_sample.unwrap_or(0), &first.data)?);
            first_packet = Some(Box::new(first));
        }
        let made = symphonia::default::get_codecs().make_audio_decoder(&params, &AudioDecoderOptions::default());
        let decoder = match made {
            Ok(decoder) => Codec::Symphonia(decoder),
            Err(_) if params.codec == CODEC_ID_OPUS => {
                let opus = Opus::new(params.extra_data.as_deref().unwrap_or_default()).map_err(ReadError::Unsupported)?;
                channels = opus.channels;
                skip = opus.pre_skip;
                frames = frames.map(|f| f.saturating_sub(opus.pre_skip));
                Codec::Opus(opus)
            }
            Err(e) => {
                let faad = (params.codec == CODEC_ID_AAC)
                    .then(|| params.extra_data.as_deref().and_then(Faad::new))
                    .flatten()
                    .ok_or_else(|| ReadError::Unsupported(e.to_string()))?;
                frames = frames.map(|f| f * faad.rate as u64 / rate as u64);
                rate = faad.rate;
                channels = faad.channels;
                Codec::Faad(faad)
            }
        };

        if frames.is_none() && is_mp3(path) {
            frames = mp3_length(path, start);
        }
        // У m4a, записанного кусками, symphonia берёт длину первого куска; полная — в mdhd
        let mut lead = 0;
        // CAF уже учитывает разгон в PTS, а в num_frames хранит длину без добивки.
        let mut trimmed = caf_mp3;
        if let Some((seconds, start)) = is_mp4(path).then(|| mp4_timing(path)).flatten() {
            frames = Some((seconds * rate as f64).round() as u64);
            // Последний AAC-блок дополнен до целого и при отсутствии edit list.
            trimmed = params.codec == CODEC_ID_AAC;
            // Разгон кодера в начале не играем, хвост — по длине правки (как ffmpeg)
            if start > 0
                && let Some(base) = time_base
            {
                lead = start;
                skip += (start as f64 * base.numer.get() as f64 / base.denom.get() as f64 * rate as f64).round() as u64;
                trimmed = true;
            }
        }
        if let Codec::Opus(opus) = &decoder {
            lead = opus.pre_skip as i64;
        }

        let left = if matches!(decoder, Codec::Opus(_)) || trimmed { frames } else { None };
        // Во FLAC внутри Ogg каждый блок (включая каждую картинку) приходит
        // отдельной ревизией. Последняя картинка не должна вытеснять текст.
        let ogg_flac = params.codec == CODEC_ID_FLAC && format.format_info().format == FORMAT_ID_OGG;
        let mut metadata = format.metadata();
        let mut revision = if ogg_flac && !metadata.is_latest() {
            let mut merged = metadata.pop().unwrap();
            while let Some(next) = metadata.current() {
                merged.media.tags.extend_from_slice(&next.media.tags);
                merged.media.visuals.extend_from_slice(&next.media.visuals);
                if metadata.pop().is_none() { break; }
            }
            Some(merged)
        } else {
            metadata.skip_to_latest().cloned()
        };
        // Теги WAV — в блоке ID3 (пишет и «Перелив»), symphonia его не читает.
        // Формат — по заголовку: проверка записи читает копию с другим расширением.
        if let Some(id3) = wav_id3(path) {
            revision = Some(id3);
        }
        let tag_gain_db = revision.as_ref().and_then(track_gain);
        // Разбор заголовков заглядывал в конец файла: это ещё не конец звука
        cut.store(false, Ordering::Relaxed);

        Ok(Reader {
            format: Some(format),
            first_packet,
            decoder,
            track_id,
            time_base,
            rate,
            channels,
            frames,
            tag_gain_db,
            revision,
            skip,
            aim: None,
            lead,
            ogg: is_ogg(path),
            drop: 0,
            left,
            scratch: Vec::new(),
            ended: false,
            mp3: path.extension().is_some_and(|e| e.eq_ignore_ascii_case("mp3")).then(|| (path.to_path_buf(), start)),
            rest: None,
            cut,
        })
    }

    fn block(rate: u32, channels: usize, frames: Option<u64>, revision: Option<MetadataRevision>, decoder: Codec) -> Self {
        Self {
            format: None, first_packet: None, decoder, track_id: 0, time_base: None, rate, channels, frames,
            tag_gain_db: revision.as_ref().and_then(track_gain), revision, skip: 0, aim: None, lead: 0,
            ogg: false, drop: 0, left: None, scratch: Vec::new(), ended: false, mp3: None, rest: None,
            cut: Arc::new(AtomicBool::new(false)),
        }
    }

    /// `false` — файл кончился.
    pub fn read(&mut self, out: &mut Vec<f32>) -> Result<bool, ReadError> {
        if let Codec::Legacy(decoder) = &mut self.decoder { return decoder.read(out); }
        if let Codec::WavPack(decoder) = &mut self.decoder { return decoder.read(out); }
        #[cfg(feature = "zvell")]
        if let Codec::Zvell(decoder) = &mut self.decoder {
            return decoder.read(out);
        }
        if let Some(rest) = &mut self.rest {
            let mut block = [0.0; 2048];
            let frames = rest.fill(&mut block)?;
            out.extend_from_slice(&block[..frames * 2]);
            return Ok(frames > 0);
        }
        while !self.ended {
            let next = match self.first_packet.take() {
                Some(packet) => Ok(Some(*packet)),
                None => self.format.as_mut().expect("контейнер пакетного декодера").next_packet(),
            };
            let packet = match next {
                Ok(Some(packet)) => packet,
                // Склеенный Ogg: дальше новая запись — со своим декодером
                Err(SymError::ResetRequired) if self.next_link() => continue,
                Ok(None) | Err(SymError::ResetRequired) => {
                    self.ended = true;
                    break;
                }
                // Обрыв в конце файла — это конец, а не поломка
                Err(SymError::IoError(e)) if e.kind() == std::io::ErrorKind::UnexpectedEof => {
                    self.ended = true;
                    break;
                }
                Err(e) => return Err(ReadError::Broken(e.to_string())),
            };
            if self.cut.load(Ordering::Relaxed) {
                self.ended = true;
                break;
            }
            if packet.track_id != self.track_id {
                continue;
            }
            let channels = match &mut self.decoder {
                #[cfg(feature = "zvell")]
                Codec::Zvell(_) => unreachable!("ZVLG читается блоками"),
                Codec::WavPack(_) | Codec::Legacy(_) => unreachable!("Аудиопоток читается блоками"),
                Codec::Symphonia(decoder) => match decoder.decode(&packet) {
                    Ok(buffer) => {
                        buffer.copy_to_vec_interleaved(&mut self.scratch);
                        let layout = buffer.spec().channels();
                        let count = layout.count().max(1);
                        if count > 2 {
                            downmix(&mut self.scratch, &weights(layout));
                            2
                        } else {
                            count
                        }
                    }
                    // Битый пакет пропускаем: щелчок лучше остановки
                    Err(SymError::DecodeError(_) | SymError::IoError(_)) => continue,
                    Err(SymError::ResetRequired) => {
                        if self.next_link() {
                            continue;
                        }
                        self.ended = true;
                        break;
                    }
                    Err(e) => return Err(ReadError::Broken(e.to_string())),
                },
                Codec::Faad(faad) => {
                    self.scratch.clear();
                    if !faad.decode(&packet.data, &mut self.scratch) {
                        continue;
                    }
                    2
                }
                Codec::Opus(opus) => {
                    self.scratch.clear();
                    if !opus.decode(&packet.data, &mut self.scratch) {
                        continue;
                    }
                    opus.channels
                }
            };
            let total = self.scratch.len() / channels;
            if total > 0
                && let (Some(aim), Some(base)) = (self.aim.take(), self.time_base)
            {
                let early = (aim + self.lead - packet.pts.get()).max(0);
                let seconds = early as f64 * base.numer.get() as f64 / base.denom.get() as f64;
                self.skip += (seconds * self.rate as f64).round() as u64;
            }
            let start = (self.skip as usize).min(total);
            self.skip -= start as u64;
            let mut frames = total - start;
            if let Some(left) = &mut self.left {
                frames = frames.min(*left as usize);
                // Дальше файла может быть следующая часть склейки: конец — у формата
                *left -= frames as u64;
            }
            let dropped = (self.drop as usize).min(frames);
            self.drop -= dropped as u64;
            frames -= dropped;
            if frames == 0 {
                continue;
            }
            out.reserve(frames * 2);
            for frame in self.scratch.chunks_exact(channels).skip(start + dropped).take(frames) {
                // Испорченный пакет даёт NaN: дальше он заразил бы весь выход
                let clean = |v: f32| if v.is_finite() { v } else { 0.0 };
                let left = clean(frame[0]);
                let right = if channels > 1 { clean(frame[1]) } else { left };
                out.push(left);
                out.push(right);
            }
            return Ok(true);
        }
        // Файл читается целиком: огромный mp3 (часы записи) не ищется, а то память заняла бы его размер
        if let Some((path, start)) = self.mp3.take()
            && fs::metadata(&path).is_ok_and(|m| m.len() <= MP3_SEARCH_MAX)
            && let Some(at) = fs::read(&path).ok().and_then(|file| mp3_format_change(&file, start as usize))
            && let Ok(stream) = Reader::open_from(&path, &path, at as u64, false).and_then(|r| Stream::from_reader(r, self.rate))
        {
            self.mp3 = Some((path, start));
            self.rest = Some(Box::new(stream));
            return self.read(out);
        }
        Ok(false)
    }

    /// Следующая часть склеенного Ogg; другая частота или каналы — чтение кончается здесь.
    fn next_link(&mut self) -> bool {
        let Some(track) = self.format.as_ref().and_then(|format| format.default_track(TrackType::Audio)) else { return false };
        let Some(params) = track.codec_params.as_ref().and_then(|p| p.audio()).cloned() else { return false };
        let (id, frames) = (track.id, track.num_frames);
        if params.sample_rate != Some(self.rate) {
            return false;
        }
        match &self.decoder {
            Codec::Symphonia(_) => {
                let options = AudioDecoderOptions::default();
                let Ok(decoder) = symphonia::default::get_codecs().make_audio_decoder(&params, &options) else {
                    return false;
                };
                if params.channels.as_ref().is_some_and(|c| c.count() != self.channels) {
                    return false;
                }
                self.decoder = Codec::Symphonia(decoder);
            }
            Codec::Opus(_) => {
                let Ok(opus) = Opus::new(params.extra_data.as_deref().unwrap_or_default()) else { return false };
                if opus.channels != self.channels {
                    return false;
                }
                self.skip = opus.pre_skip;
                self.lead = opus.pre_skip as i64;
                self.left = frames.map(|f| f.saturating_sub(opus.pre_skip));
                self.decoder = Codec::Opus(opus);
            }
            Codec::Faad(_) | Codec::WavPack(_) | Codec::Legacy(_) => return false,
            #[cfg(feature = "zvell")]
            Codec::Zvell(_) => return false,
        }
        self.track_id = id;
        true
    }

    pub fn metadata(&self) -> Option<&MetadataRevision> {
        self.revision.as_ref()
    }

    pub fn seek(&mut self, seconds: f64) -> Result<(), ReadError> {
        let time = Time::try_from_secs_f64(seconds.max(0.0))
            .ok_or_else(|| ReadError::Broken(tr("место перемотки вне файла").into()))?;
        #[cfg(feature = "zvell")]
        if let Codec::Zvell(decoder) = &mut self.decoder {
            let frame = (seconds.max(0.0) * self.rate as f64).round() as u64;
            return decoder.seek(frame.min(self.frames.unwrap_or(0)));
        }
        if let Codec::Legacy(decoder) = &mut self.decoder {
            return decoder.seek((seconds.max(0.0) * self.rate as f64).round() as u64);
        }
        if let Codec::WavPack(decoder) = &mut self.decoder {
            return decoder.seek((seconds.max(0.0) * self.rate as f64).round() as u64);
        }
        let format = self.format.as_mut().expect("контейнер пакетного декодера");
        // В RIFF 0.6.1 смещение вычисляется как кадр × размер блока.
        // В ADPCM блок содержит много кадров. Пропускаем целые пакеты без декодирования.
        let adpcm = format.format_info().format == FORMAT_ID_WAVE
            && matches!(&self.decoder, Codec::Symphonia(d)
                if matches!(d.codec_params().codec, CODEC_ID_ADPCM_IMA_WAV | CODEC_ID_ADPCM_MS));
        let target = if adpcm {
            SeekTo::Time { time: Time::ZERO, track_id: Some(self.track_id) }
        } else if format.format_info().format == FORMAT_ID_CAF {
            let ts = self.time_base.and_then(|base| base.calc_timestamp(time))
                .ok_or_else(|| ReadError::Broken(tr("место перемотки вне файла").into()))?;
            SeekTo::Timestamp { ts, track_id: self.track_id }
        } else {
            SeekTo::Time { time, track_id: Some(self.track_id) }
        };
        let seeked = match format.seek(SeekMode::Accurate, target) {
            Ok(seeked) => seeked,
            // Перемотка в самый конец (или длина в заголовке больше настоящей) — конец трека
            // Склеенный Ogg: symphonia перематывает только в первой части — дальше читаем подряд и отбрасываем
            Err(SymError::SeekError(_)) if self.ogg && self.drop == 0 => {
                self.drop = (seconds * self.rate as f64).round() as u64;
                return self.seek(0.0);
            }
            Err(SymError::SeekError(_)) | Err(SymError::IoError(_)) => {
                self.ended = true;
                return Ok(());
            }
            Err(e) => return Err(ReadError::Broken(e.to_string())),
        };
        match &mut self.decoder {
            Codec::Symphonia(decoder) => decoder.reset(),
            Codec::WavPack(_) | Codec::Legacy(_) => unreachable!("Аудиопоток перематывается по кадрам"),
            Codec::Faad(faad) => faad.reset(),
            Codec::Opus(opus) => opus.reset(),
            #[cfg(feature = "zvell")]
            Codec::Zvell(_) => unreachable!("ZVLG перематывается по кадрам"),
        }
        self.ended = false;
        self.first_packet = None;
        self.rest = None;
        self.cut.store(false, Ordering::Relaxed);
        self.skip = 0;
        self.aim = Some(seeked.required_ts.get());
        if adpcm {
            self.aim = None;
            self.skip = (seconds.max(0.0) * self.rate as f64).round() as u64;
            while self.skip > 0 {
                let Some(packet) = format.next_packet().map_err(|e| ReadError::Broken(e.to_string()))? else {
                    self.ended = true;
                    break;
                };
                if self.skip < packet.dur.get() {
                    self.first_packet = Some(Box::new(packet));
                    break;
                }
                self.skip -= packet.dur.get();
            }
        }
        if let (Some(left), Some(total)) = (&mut self.left, self.frames) {
            *left = total.saturating_sub((seconds.max(0.0) * self.rate as f64).round() as u64);
        }
        Ok(())
    }
}

#[derive(Default)]
pub struct Fingerprint {
    hasher: DefaultHasher,
    count: u64,
}

impl Fingerprint {
    pub(crate) fn add(&mut self, chunk: &[f32]) {
        self.count += chunk.len() as u64;
        for sample in chunk {
            self.hasher.write_u32(sample.to_bits());
        }
    }

    pub(crate) fn finish(self) -> (u64, u64) {
        (self.count, self.hasher.finish())
    }
}

pub fn fingerprint(path: &Path) -> Result<(u64, u64), ReadError> {
    fingerprint_while(path, &|| true).map(|result| result.expect("проверка без отмены"))
}

pub(crate) fn fingerprint_while(path: &Path, active: &dyn Fn() -> bool) -> Result<Option<(u64, u64)>, ReadError> {
    fingerprint_copy(path, path, active)
}

pub(crate) fn fingerprint_copy(path: &Path, original: &Path, active: &dyn Fn() -> bool) -> Result<Option<(u64, u64)>, ReadError> {
    let mut reader = Reader::open_from(path, original, 0, false)?;
    let mut sound = Fingerprint::default();
    let mut chunk = Vec::new();
    while active() {
        chunk.clear();
        if !reader.read(&mut chunk)? {
            return Ok(Some(sound.finish()));
        }
        sound.add(&chunk);
    }
    Ok(None)
}

/// Глубже не бывает: symphonia разбирает вложенные главы рекурсией, около тысячи уровней роняли процесс.
const MAX_CHAPTER_DEPTH: usize = 32;

/// Тег ID3 в начале файла с главами, вложенными друг в друга без меры, — порча, до symphonia не доходит.
fn refuse_deep_chapters(file: &mut File, head: &[u8; 10]) -> Result<(), ReadError> {
    use std::io::{Read, Seek, SeekFrom};
    let len = id3::syncsafe(&head[6..10]);
    let mut tag = Vec::new();
    file.take(len as u64).read_to_end(&mut tag).map_err(ReadError::Open)?;
    file.seek(SeekFrom::Start(0)).map_err(ReadError::Open)?;
    if chapters_too_deep(&tag, head[3] < 4) {
        return Err(ReadError::Broken(tr("главы в теге ID3 вложены друг в друга слишком глубоко").into()));
    }
    // symphonia держит каждый кадр отдельно, с запасом: 2 млн TXXX в 88 МБ брали 2 ГБ памяти на чтении тегов
    if id3_frames(&tag, head[3] < 4) > MAX_ID3_FRAMES {
        return Err(ReadError::Broken(tr("в теге ID3 слишком много кадров").into()));
    }
    Ok(())
}

/// Настоящие теги — десятки кадров, с текстами и главами — сотни.
const MAX_ID3_FRAMES: usize = 20_000;

/// Сколько кадров в теге подряд от начала (до запаса нулями или первого негодного заголовка).
fn id3_frames(tag: &[u8], plain: bool) -> usize {
    let (mut at, mut count) = (0usize, 0usize);
    while tag.len().saturating_sub(at) >= 10 && id3::valid_frame_id(&tag[at..at + 4]) {
        let size = id3::frame_size(&tag[at + 4..at + 8], plain);
        at = (at + 10).saturating_add(size);
        count += 1;
    }
    count
}

/// Сколько кадров CHAP и CTOC лежат друг в друге. Без разбора тега: кадр — промежуток от имени до конца
/// по размеру из заголовка, глубина — сколько промежутков накрывают одно место. Без рекурсии.
fn chapters_too_deep(tag: &[u8], plain: bool) -> bool {
    let mut open: Vec<usize> = Vec::new();
    let mut at = 0;
    while at + 10 <= tag.len() {
        let id = &tag[at..at + 4];
        if id != b"CHAP" && id != b"CTOC" {
            at += 1;
            continue;
        }
        let size = id3::frame_size(&tag[at + 4..at + 8], plain);
        let end = (at + 10).saturating_add(size);
        open.retain(|&e| e > at);
        open.push(end);
        if open.len() > MAX_CHAPTER_DEPTH {
            return true;
        }
        at += 4;
    }
    false
}

/// Теги из блока ID3 WAV; блоки обходятся по заголовкам.
fn wav_id3(path: &Path) -> Option<MetadataRevision> {
    use std::io::{Read, Seek, SeekFrom};
    use symphonia::core::meta::MetadataReader;
    let mut file = File::open(path).ok()?;
    let mut head = [0u8; 12];
    file.read_exact(&mut head).ok()?;
    if &head[..4] != b"RIFF" || &head[8..] != b"WAVE" {
        return None;
    }
    loop {
        let mut chunk = [0u8; 8];
        file.read_exact(&mut chunk).ok()?;
        let len = u32::from_le_bytes(chunk[4..].try_into().ok()?) as u64;
        if !chunk[..4].eq_ignore_ascii_case(b"id3 ") {
            file.seek(SeekFrom::Current((len + len % 2) as i64)).ok()?;
            continue;
        }
        // Больше 64 МБ тега не бывает — это порча
        if len > 64 << 20 {
            return None;
        }
        let mut tag = vec![0u8; len as usize];
        file.read_exact(&mut tag).ok()?;
        if tag.len() > 10 && (chapters_too_deep(&tag[10..], tag[3] < 4) || id3_frames(&tag[10..], tag[3] < 4) > MAX_ID3_FRAMES) {
            return None;
        }
        let stream = MediaSourceStream::new(Box::new(std::io::Cursor::new(tag)), Default::default());
        let mut reader = symphonia::default::meta::Id3v2Reader::try_new(stream, MetadataOptions::default()).ok()?;
        return Some(reader.read_all().ok()?.revision);
    }
}

fn is_mp3(path: &Path) -> bool {
    path.extension().is_some_and(|e| e.eq_ignore_ascii_case("mp3"))
}

/// Файл без длины для демуксера: см. [`Reader::open_from`].
struct NoLength(File);

impl std::io::Read for NoLength {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        self.0.read(buf)
    }
}

impl std::io::Seek for NoLength {
    fn seek(&mut self, to: std::io::SeekFrom) -> std::io::Result<u64> {
        self.0.seek(to)
    }
}

impl MediaSource for NoLength {
    fn is_seekable(&self) -> bool {
        true
    }

    fn byte_len(&self) -> Option<u64> {
        None
    }
}

/// Кадров звука в mp3 без заголовка Xing/Info/VBRI: обход по заголовкам кадров от [start] (после тега ID3).
/// Сбой синхронизации — поиск следующего кадра, как у декодера.
fn mp3_length(path: &Path, start: u64) -> Option<u64> {
    use std::io::{BufReader, Read, Seek, SeekFrom};
    // По заголовкам кадров, кусками: аудиокнигу на сотни МБ в память целиком не брать
    let mut file = BufReader::with_capacity(1 << 16, File::open(path).ok()?);
    let mut at = start;
    if at == 0 {
        let mut head = [0u8; 10];
        if file.read_exact(&mut head).is_ok() && &head[..3] == b"ID3" {
            let size = id3::syncsafe(&head[6..10]) as u64;
            at = 10 + size + if head[5] & 0x10 != 0 { 10 } else { 0 };
        }
    }
    file.seek(SeekFrom::Start(at)).ok()?;
    let mut frames = 0u64;
    let mut head = [0u8; 4];
    while file.read_exact(&mut head).is_ok() {
        match mp3_frame(&head) {
            Some((length, (version, _, _))) if length > 4 => {
                frames += if version == 3 { 1152 } else { 576 };
                file.seek_relative(length as i64 - 4).ok()?;
            }
            _ => file.seek_relative(-3).ok()?,
        }
    }
    (frames > 0).then_some(frames)
}

fn mp3_frame(b: &[u8]) -> Option<(usize, (u8, u8, bool))> {
    const V1: [u32; 14] = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320];
    const V2: [u32; 14] = [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160];
    let &[a, b1, b2, b3, ..] = b else { return None };
    let (version, layer, bits, rate) = ((b1 >> 3) & 3, (b1 >> 1) & 3, b2 >> 4, (b2 >> 2) & 3);
    if a != 0xFF || b1 & 0xE0 != 0xE0 || version == 1 || layer != 1 || bits == 0 || bits == 15 || rate == 3 {
        return None;
    }
    let base = [44_100, 48_000, 32_000][rate as usize];
    let (hz, table, factor) = match version {
        3 => (base, &V1, 144),
        2 => (base / 2, &V2, 72),
        _ => (base / 4, &V2, 72),
    };
    let length = factor * table[bits as usize - 1] * 1000 / hz + ((b2 >> 1) & 1) as u32;
    Some((length as usize, (version, rate, b3 >> 6 == 3)))
}

/// С какого байта формат mp3 отличается от первого кадра. Кадр настоящий, если за ним идёт следующий.
/// Больше этого смена формата посреди mp3 не ищется.
const MP3_SEARCH_MAX: u64 = 256 << 20;

fn mp3_format_change(file: &[u8], start: usize) -> Option<usize> {
    let mut at = start;
    if start == 0 && file.starts_with(b"ID3") && file.len() > 10 {
        at = 10 + id3::syncsafe(&file[6..10]);
    }
    let frame_at = |i: usize| {
        let (length, kind) = mp3_frame(file.get(i..)?)?;
        mp3_frame(file.get(i + length..)?)?;
        Some((length, kind))
    };
    let mut first = None;
    while at < file.len() {
        let Some((length, kind)) = frame_at(at) else {
            at += 1;
            continue;
        };
        match first {
            None => first = Some(kind),
            Some(was) if was != kind => return Some(at),
            _ => {}
        }
        at += length;
    }
    None
}

/// Файл, дополненный нулями до объявленной длины: symphonia не открывает m4a с оборванной коробкой звука.
/// [`Reader::read`] кончает трек по `past`.
struct Padded {
    file: File,
    base: u64,
    real: u64,
    whole: u64,
    at: u64,
    past: Arc<AtomicBool>,
}

impl std::io::Read for Padded {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.at >= self.whole {
            return Ok(0);
        }
        let n = if self.at < self.real {
            let room = buf.len().min((self.real - self.at) as usize);
            self.file.read(&mut buf[..room])?
        } else {
            self.past.store(true, Ordering::Relaxed);
            let n = buf.len().min((self.whole - self.at) as usize);
            buf[..n].fill(0);
            n
        };
        self.at += n as u64;
        Ok(n)
    }
}

impl std::io::Seek for Padded {
    fn seek(&mut self, to: std::io::SeekFrom) -> std::io::Result<u64> {
        use std::io::SeekFrom;
        let at = match to {
            SeekFrom::Start(n) => n as i128,
            SeekFrom::End(n) => self.whole as i128 + n as i128,
            SeekFrom::Current(n) => self.at as i128 + n as i128,
        };
        let at = u64::try_from(at).map_err(|_| std::io::Error::from(std::io::ErrorKind::InvalidInput))?;
        self.file.seek(SeekFrom::Start(self.base + at.min(self.real)))?;
        self.at = at;
        Ok(at)
    }
}

impl MediaSource for Padded {
    fn is_seekable(&self) -> bool {
        true
    }

    fn byte_len(&self) -> Option<u64> {
        Some(self.whole)
    }
}

/// Вклад каждого канала в левый и правый (как ffmpeg -ac 2): центр и тыл — на −3 дБ, LFE не слышен.
/// Без этого из 5.1 звучали только первые два канала, а запись с одним центром была тишиной.
pub(crate) fn weights(layout: &Channels) -> Vec<(f32, f32)> {
    const HALF: f32 = std::f32::consts::FRAC_1_SQRT_2;
    let mut out: Vec<(f32, f32)> = match layout {
        Channels::Positioned(set) => set
            .iter()
            .map(|p| match p {
                Position::FRONT_LEFT | Position::FRONT_LEFT_CENTER | Position::FRONT_LEFT_WIDE => (1.0, 0.0),
                Position::FRONT_RIGHT | Position::FRONT_RIGHT_CENTER | Position::FRONT_RIGHT_WIDE => (0.0, 1.0),
                Position::FRONT_CENTER => (HALF, HALF),
                Position::REAR_LEFT | Position::SIDE_LEFT => (HALF, 0.0),
                Position::REAR_RIGHT | Position::SIDE_RIGHT => (0.0, HALF),
                Position::LFE1 | Position::LFE2 => (0.0, 0.0),
                _ => (0.5, 0.5),
            })
            .collect(),
        // Каналы без мест: первые два — пара, прочие — поровну в оба
        _ => (0..layout.count()).map(|i| [(1.0, 0.0), (0.0, 1.0)].get(i).copied().unwrap_or((0.5, 0.5))).collect(),
    };
    // Громче исходного не выходит: сумма вкладов в сторону не больше единицы
    let most = out.iter().fold((0f32, 0f32), |(l, r), &(a, b)| (l + a, r + b));
    let most = most.0.max(most.1).max(1.0);
    for w in &mut out {
        *w = (w.0 / most, w.1 / most);
    }
    out
}

fn downmix(samples: &mut Vec<f32>, weights: &[(f32, f32)]) {
    let n = weights.len();
    let frames = samples.len() / n;
    for f in 0..frames {
        let frame = &samples[f * n..(f + 1) * n];
        let (mut l, mut r) = (0.0, 0.0);
        for (v, (a, b)) in frame.iter().zip(weights) {
            l += v * a;
            r += v * b;
        }
        samples[2 * f] = l;
        samples[2 * f + 1] = r;
    }
    samples.truncate(frames * 2);
}

fn is_ogg(path: &Path) -> bool {
    use std::io::Read;
    let mut head = [0u8; 4];
    File::open(path).and_then(|mut f| f.read_exact(&mut head)).is_ok() && &head == b"OggS"
}

/// По расширению или по заголовку: проверка записи тегов читает копию без расширения, а длина и правка начала должны совпасть.
fn is_mp4(path: &Path) -> bool {
    use std::io::Read;
    if path.extension().and_then(|e| e.to_str()).is_some_and(|e| matches!(e.to_ascii_lowercase().as_str(), "m4a" | "mp4" | "m4b")) {
        return true;
    }
    let mut head = [0u8; 8];
    File::open(path).and_then(|mut f| f.read_exact(&mut head)).is_ok() && &head[4..8] == b"ftyp"
}

fn mp4_cut_at(path: &Path) -> Option<(u64, u64)> {
    use std::io::{Read, Seek, SeekFrom};
    if !is_mp4(path) {
        return None;
    }
    let mut file = File::open(path).ok()?;
    let real = file.metadata().ok()?.len();
    let mut at = 0u64;
    while at + 8 <= real {
        file.seek(SeekFrom::Start(at)).ok()?;
        let mut head = [0u8; 16];
        file.read_exact(&mut head[..8]).ok()?;
        let mut size = u32::from_be_bytes(head[..4].try_into().ok()?) as u64;
        if size == 1 {
            file.read_exact(&mut head[8..]).ok()?;
            size = u64::from_be_bytes(head[8..].try_into().ok()?);
        }
        if size < 8 {
            return None;
        }
        let end = at.checked_add(size)?;
        if end > real {
            // Дописывается нулями только оборванный звук (mdat). Другой атом длиннее файла — порча: ftyp на 2^30
            // в файле из 20 байт symphonia читала в память целиком, гигабайты и секунды на простом обходе папки
            return (&head[4..8] == b"mdat").then_some((real, end));
        }
        at = end;
    }
    None
}

/// Длина звука в секундах и начало по правке (edit list), в единицах mdhd: кодер кладёт в начало разгон (1024 у ffmpeg, 2112 у Apple).
fn mp4_timing(path: &Path) -> Option<(f64, i64)> {
    use std::io::{Read, Seek, SeekFrom};
    let mut file = File::open(path).ok()?;
    let file_len = file.metadata().ok()?.len();
    let mut at = 0u64;
    let moov = loop {
        if at + 8 > file_len {
            return None;
        }
        file.seek(SeekFrom::Start(at)).ok()?;
        let mut head = [0u8; 16];
        file.read_exact(&mut head[..8]).ok()?;
        let mut size = u32::from_be_bytes(head[..4].try_into().ok()?) as u64;
        let mut header = 8;
        if size == 1 {
            file.read_exact(&mut head[8..]).ok()?;
            size = u64::from_be_bytes(head[8..].try_into().ok()?);
            header = 16;
        } else if size == 0 {
            size = file_len - at;
        }
        if size < header {
            return None;
        }
        if &head[4..8] == b"moov" {
            // Больше 64 МБ заголовка у музыки не бывает — это порча
            if size > 64 << 20 {
                return None;
            }
            let mut body = vec![0u8; (size - header) as usize];
            file.read_exact(&mut body).ok()?;
            break body;
        }
        at += size;
    };
    for trak in boxes(&moov).filter(|(kind, _)| kind == b"trak") {
        let Some((_, mdia)) = boxes(trak.1).find(|(kind, _)| kind == b"mdia") else { continue };
        let sound = boxes(mdia).any(|(kind, body)| &kind == b"hdlr" && body.get(8..12) == Some(&b"soun"[..]));
        let Some((_, mdhd)) = boxes(mdia).find(|(kind, _)| kind == b"mdhd") else { continue };
        if !sound {
            continue;
        }
        let (scale, duration) = match mdhd.first()? {
            0 => (
                u32::from_be_bytes(mdhd.get(12..16)?.try_into().ok()?) as u64,
                u32::from_be_bytes(mdhd.get(16..20)?.try_into().ok()?) as u64,
            ),
            _ => (
                u32::from_be_bytes(mdhd.get(20..24)?.try_into().ok()?) as u64,
                u64::from_be_bytes(mdhd.get(24..32)?.try_into().ok()?),
            ),
        };
        if scale == 0 || duration == 0 {
            return None;
        }
        let seconds = duration as f64 / scale as f64;
        let Some((lead, span)) = elst(trak.1) else { return Some((seconds, 0)) };
        let movie = boxes(&moov).find(|(kind, _)| kind == b"mvhd").and_then(|(_, mvhd)| match mvhd.first()? {
            0 => Some(u32::from_be_bytes(mvhd.get(12..16)?.try_into().ok()?) as u64),
            _ => Some(u32::from_be_bytes(mvhd.get(20..24)?.try_into().ok()?) as u64),
        });
        let shown = match movie {
            Some(movie) if movie > 0 && span > 0 => span as f64 / movie as f64,
            _ => (duration as f64 - lead as f64) / scale as f64,
        };
        // Правка больше самого звука — порча, а не правка
        if lead as u64 >= duration || shown <= 0.0 || shown > seconds {
            return Some((seconds, 0));
        }
        return Some((shown, lead));
    }
    None
}

/// Первая непустая правка: (откуда в звуке, единицы mdhd; сколько, единицы mvhd). Пустые (−1) — пауза до звука, её не играем.
fn elst(trak: &[u8]) -> Option<(i64, u64)> {
    let (_, edts) = boxes(trak).find(|(kind, _)| kind == b"edts")?;
    let (_, elst) = boxes(edts).find(|(kind, _)| kind == b"elst")?;
    let wide = *elst.first()? != 0;
    let count = u32::from_be_bytes(elst.get(4..8)?.try_into().ok()?) as usize;
    let step = if wide { 20 } else { 12 };
    for i in 0..count.min(64) {
        let e = elst.get(8 + i * step..8 + (i + 1) * step)?;
        let (span, lead) = if wide {
            (u64::from_be_bytes(e[..8].try_into().ok()?), i64::from_be_bytes(e[8..16].try_into().ok()?))
        } else {
            (u32::from_be_bytes(e[..4].try_into().ok()?) as u64, i32::from_be_bytes(e[4..8].try_into().ok()?) as i64)
        };
        if lead >= 0 {
            return Some((lead, span));
        }
    }
    None
}

fn boxes(data: &[u8]) -> impl Iterator<Item = ([u8; 4], &[u8])> {
    let mut at = 0usize;
    std::iter::from_fn(move || {
        let head = data.get(at..at + 8)?;
        let size = u32::from_be_bytes(head[..4].try_into().ok()?) as usize;
        let kind: [u8; 4] = head[4..8].try_into().ok()?;
        if size < 8 {
            return None;
        }
        let body = data.get(at + 8..at + size)?;
        at += size;
        Some((kind, body))
    })
}

fn track_gain(revision: &MetadataRevision) -> Option<f64> {
    let tags = revision
        .media
        .tags
        .iter()
        .chain(revision.per_track.iter().flat_map(|t| t.metadata.tags.iter()));
    let mut r128 = None;
    for tag in tags {
        // Opus: R128_TRACK_GAIN в 1/256 дБ от −23 LUFS, у нас −18 (+5 дБ); если ReplayGain нет
        if tag.raw.key.eq_ignore_ascii_case("R128_TRACK_GAIN")
            && let RawValue::String(value) = &tag.raw.value
            && let Ok(q) = value.trim().parse::<i32>()
        {
            r128 = Some(q as f64 / 256.0 + 5.0);
        }
        if let Some(StandardTag::ReplayGainTrackGain(value)) = &tag.std
            && let Some(db) = parse_replay_gain(value.as_str()) {
                return Some(db);
            }
        // Запасной путь: тег записан, но не узнан как стандартный
        if tag.raw.key.to_ascii_lowercase().ends_with("replaygain_track_gain")
            && let RawValue::String(value) = &tag.raw.value
                && let Some(db) = parse_replay_gain(value.as_str()) {
                    return Some(db);
                }
    }
    r128
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Seek, SeekFrom};

    fn chap(inner: &[u8]) -> Vec<u8> {
        let mut payload = b"ch\0".to_vec();
        payload.extend_from_slice(&[0; 16]);
        payload.extend_from_slice(inner);
        let mut frame = b"CHAP".to_vec();
        frame.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        frame.extend_from_slice(&[0, 0]);
        frame.extend_from_slice(&payload);
        frame
    }

    /// Файл тона через ffmpeg; нет его — [crate::no_ffmpeg].
    fn tone(name: &str, seconds: u32, args: &[&str]) -> Option<std::path::PathBuf> {
        let dir = std::env::temp_dir().join(format!("pereliv-decode-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(name);
        let ok = std::process::Command::new("ffmpeg")
            .args(["-v", "error", "-y", "-f", "lavfi", "-i", &format!("sine=frequency=440:duration={seconds}"), "-ac", "2"])
            .args(args)
            .arg(&path)
            .status()
            .is_ok_and(|s| s.success());
        if !ok {
            crate::no_ffmpeg(name);
            return None;
        }
        Some(path)
    }

    fn read_all(reader: &mut Reader) -> Vec<f32> {
        let mut sound = Vec::new();
        while reader.read(&mut sound).unwrap() {}
        sound
    }

    #[test]
    fn wav_adpcm_seek_keeps_the_exact_tail() {
        for codec in ["adpcm_ima_wav", "adpcm_ms"] {
            let Some(path) = tone(&format!("{codec}.wav"), 2, &["-c:a", codec]) else { return };
            let mut reader = Reader::open(&path).unwrap();
            let all = read_all(&mut reader);
            for ms in [650, 200, 870, 0] {
                reader.seek(ms as f64 / 1000.).unwrap();
                let tail = read_all(&mut reader);
                let from = ms * reader.rate as usize / 1000 * 2;
                assert!(tail == all[from..], "{codec}, {ms} ms");
            }
        }
    }

    #[test]
    fn aiff_artist_and_title_before_and_after_sound() {
        let Some(path) = tone("auth.aiff", 1, &["-c:a", "pcm_s16be"]) else { return };
        let original = std::fs::read(&path).unwrap();
        let audio = original.windows(4).position(|w| w == b"SSND").unwrap();
        for at in [audio, original.len()] {
            let mut bytes = original.clone();
            bytes.splice(at..at, *b"NAME\0\0\0\x04SeedAUTH\0\0\0\x03Duo\0");
            let size = (bytes.len() as u32 - 8).to_be_bytes();
            bytes[4..8].copy_from_slice(&size);
            std::fs::write(&path, bytes).unwrap();
            let tags = crate::info::read_info(&path).unwrap();
            assert_eq!(tags.title.as_deref(), Some("Seed"));
            assert_eq!(tags.artist.as_deref(), Some("Duo"));
        }
    }

    #[test]
    fn seek_lands_where_asked() {
        let Some(path) = tone("перемотка.flac", 3, &[]) else { return };
        let mut reader = Reader::open(&path).unwrap();
        reader.seek(2.0).unwrap();
        let left = read_all(&mut reader).len() / 2;
        let rate = reader.rate as usize;
        assert!(left.abs_diff(rate) < rate / 20, "после перемотки на 2 с из 3 осталось {left} кадров");
    }

    /// Сдвиг звука после перемотки против полного декода, кадров: >0 — начало пропущено, <0 — отдано раньше нужного места.
    fn seek_shift(path: &std::path::Path, seconds: f64) -> (i64, i64) {
        let mut reader = Reader::open(path).unwrap();
        let whole = read_all(&mut reader);
        let rate = reader.rate as f64;
        let mut reader = Reader::open(path).unwrap();
        reader.seek(seconds).unwrap();
        let after = read_all(&mut reader);
        let at = (seconds * rate).round() as i64;
        // Окно подальше от места перемотки: декодеру с потерями нужно сойтись
        let (from, len, reach) = (4096usize, 8192usize, 6000i64);
        let best = (-reach..=reach)
            .min_by(|&a, &b| {
                let err = |shift: i64| -> f64 {
                    (0..len)
                        .map(|i| {
                            let w = (at + shift + (from + i) as i64) as usize;
                            let d = after[2 * (from + i)] - whole[2 * w];
                            (d * d) as f64
                        })
                        .sum()
                };
                err(a).total_cmp(&err(b))
            })
            .unwrap();
        let lost = (whole.len() / 2) as i64 - at - (after.len() / 2) as i64;
        (best, lost)
    }

    #[test]
    fn seek_gives_the_same_sound_as_playing_through() {
        let noise = |name: &str, codec: &[&str]| {
            let dir = std::env::temp_dir().join(format!("pereliv-decode-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            let path = dir.join(name);
            let ok = std::process::Command::new("ffmpeg")
                .args(["-v", "error", "-y", "-f", "lavfi", "-i", "anoisesrc=d=6:c=pink:r=48000:a=0.3:s=7", "-ac", "2"])
                .args(codec)
                .arg(&path)
                .status()
                .is_ok_and(|s| s.success());
            if !ok {
                crate::no_ffmpeg(name);
            }
            ok.then_some(path)
        };
        for (name, codec) in [
            ("шум.flac", &["-c:a", "flac"][..]),
            ("шум.ogg", &["-c:a", "libvorbis"][..]),
            ("шум.opus", &["-c:a", "libopus"][..]),
            ("шум.mp3", &["-c:a", "libmp3lame", "-q:a", "2"][..]),
            ("шум.m4a", &["-c:a", "aac"][..]),
            ("шум.wav", &[][..]),
        ] {
            let Some(path) = noise(name, codec) else { return };
            for seconds in [1.0, 2.37, 4.5] {
                let (shift, lost) = seek_shift(&path, seconds);
                assert!(shift.abs() <= 2 && lost.abs() <= 2, "{name} на {seconds} с: сдвиг {shift}, потеряно {lost}");
            }
        }
    }

    fn ffmpeg_stereo(path: &Path) -> Vec<f32> {
        let out = std::process::Command::new("ffmpeg")
            .args(["-v", "error", "-i"])
            .arg(path)
            .args(["-f", "f32le", "-ac", "2", "-"])
            .output()
            .unwrap();
        assert!(out.status.success(), "ffmpeg: {}", String::from_utf8_lossy(&out.stderr));
        assert!(!out.stdout.is_empty(), "пустой эталон");
        assert_eq!(out.stdout.len() % 8, 0, "неполный стереокадр");
        out.stdout.as_chunks::<4>().0.iter().map(|b| f32::from_le_bytes(*b)).collect()
    }

    #[test]
    fn mp3_without_xing_plays_to_the_end_and_seeks() {
        let Some(path) = tone("без-xing.mp3", 30, &["-c:a", "libmp3lame", "-q:a", "6", "-write_xing", "0"]) else { return };
        let whole = ffmpeg_stereo(&path).len() / 2;
        let mut reader = Reader::open(&path).unwrap();
        let length = reader.frames.unwrap() as usize;
        let played = read_all(&mut reader).len() / 2;
        assert!(played.abs_diff(whole) <= 1152, "сыграно {played}, у ffmpeg {whole}");
        assert!(length.abs_diff(whole) <= 1152, "длина {length}, у ffmpeg {whole}");
        let mut reader = Reader::open(&path).unwrap();
        reader.seek(20.0).unwrap();
        let rate = reader.rate as usize;
        let left = read_all(&mut reader).len() / 2;
        assert!(left.abs_diff(whole - 20 * rate) < rate / 10, "после перемотки на 20 с осталось {left}");
    }

    #[test]
    fn chained_ogg_plays_both_links() {
        let (Some(a), Some(b)) = (tone("звено-1.ogg", 1, &["-c:a", "libvorbis"]), tone("звено-2.ogg", 1, &["-c:a", "libvorbis"]))
        else {
            return;
        };
        let chain = a.with_file_name("цепь.ogg");
        std::fs::write(&chain, [std::fs::read(&a).unwrap(), std::fs::read(&b).unwrap()].concat()).unwrap();
        let mut reader = Reader::open(&chain).unwrap();
        let frames = read_all(&mut reader).len() / 2;
        let rate = reader.rate as usize;
        assert!(frames.abs_diff(2 * rate) < rate / 20, "склейка двух секунд дала {frames} кадров");
    }

    #[test]
    fn chained_ogg_seek_keeps_the_later_links() {
        for (ext, codec) in [("ogg", "libvorbis"), ("opus", "libopus")] {
            let (Some(a), Some(b)) =
                (tone(&format!("звено-a.{ext}"), 2, &["-c:a", codec]), tone(&format!("звено-b.{ext}"), 2, &["-c:a", codec]))
            else {
                return;
            };
            let chain = a.with_file_name(format!("цепь-перемотка.{ext}"));
            std::fs::write(&chain, [std::fs::read(&a).unwrap(), std::fs::read(&b).unwrap()].concat()).unwrap();
            for seconds in [0.5, 3.0] {
                let mut reader = Reader::open(&chain).unwrap();
                reader.seek(seconds).unwrap();
                let rate = reader.rate as f64;
                let left = read_all(&mut reader).len() as f64 / 2.0 / rate;
                assert!((left - (4.0 - seconds)).abs() < 0.05, "{ext}: после перемотки на {seconds} с осталось {left:.3} с из 4");
            }
        }
    }

    #[test]
    fn m4a_edit_list_trims_encoder_start_like_ffmpeg() {
        let Some(path) = tone("правка.m4a", 3, &["-c:a", "aac"]) else { return };
        let ours = read_all(&mut Reader::open(&path).unwrap());
        let theirs = ffmpeg_stereo(&path);
        assert!(theirs.len() >= ours.len(), "короткий эталон AAC");
        // Длина — по правке (3 с, как ffprobe); ffmpeg при декоде хвост правки не срезает, сверка — по началу
        assert_eq!(ours.len() / 2, 3 * 44_100, "длина по правке");
        let worst = ours.iter().zip(&theirs).fold(0f32, |m, (a, b)| m.max((a - b).abs()));
        assert!(worst < 1e-3, "звук сдвинут против ffmpeg: расхождение {worst}");
    }

    #[test]
    fn aac_without_edit_list_keeps_the_first_frame_and_trims_padding() {
        let Some(path) = tone("без-правки.m4a", 1, &["-ac", "6", "-ar", "48000", "-c:a", "aac", "-use_editlist", "0"])
        else { return };
        let mut reader = Reader::open(&path).unwrap();
        let samples = read_all(&mut reader);
        assert!(samples.len() >= 48_000 * 2);
        assert_eq!(Some(samples.len() as u64 / 2), reader.frames);
    }

    #[test]
    fn caf_and_surround_preserve_timing_and_signal() {
        let dir = std::env::temp_dir().join(format!("pereliv-decode-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        for (name, codec, layout, side) in [
            ("flac.caf", "flac", "stereo|FL=c0|FR=c0", 0),
            ("mp3.caf", "libmp3lame", "mono|c0=c0", 0),
            ("центр.m4a", "aac", "5.1|FC=c0", 0),
            ("тыл.ogg", "libvorbis", "5.1|BR=c0", 1),
        ] {
            let path = dir.join(name);
            let input = format!("aevalsrc=0.35*cos(2*PI*(357+1093*t)*t):s=48000:d=1,pan={layout}");
            let made = std::process::Command::new("ffmpeg")
                .args(["-v", "error", "-y", "-f", "lavfi", "-i", &input, "-c:a", codec])
                .arg(&path).status();
            if !made.is_ok_and(|s| s.success()) { return crate::no_ffmpeg(name); }
            let reference = ffmpeg_stereo(&path);
            let mut reader = Reader::open(&path).unwrap();
            let sound = read_all(&mut reader);
            assert_eq!(sound.len(), 48_000 * 2, "{name}");
            // Усиление при сведении разное. Сверяем форму сигнала в средней части.
            let mut cross = 0.0;
            let mut ours = 0.0;
            let mut theirs = 0.0;
            for frame in 4800..43_200 {
                let a = f64::from(sound[2 * frame + side]);
                let b = f64::from(reference[2 * frame + side]);
                cross += a * b;
                ours += a * a;
                theirs += b * b;
            }
            let correlation = cross / (ours * theirs).sqrt();
            assert!(correlation > 0.999, "{name}: {correlation}");
            if name.ends_with(".caf") {
                let mut reader = Reader::open(&path).unwrap();
                reader.seek(0.5).unwrap();
                assert_eq!(read_all(&mut reader).len(), 24_000 * 2, "{name}");
            }
        }
    }

    #[test]
    fn surround_is_mixed_into_two_like_ffmpeg() {
        let dir = std::env::temp_dir().join(format!("pereliv-decode-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        for (name, filter) in [
            // Звук только в центре: раньше — тишина
            ("центр.flac", "sine=f=440:d=2,pan=5.1|FC=c0"),
            ("шум51.flac", "anoisesrc=d=2:c=pink:s=3,pan=5.1|FL=c0|FR=0.9*c0|FC=0.5*c0|LFE=0.1*c0|BL=0.5*c0|BR=0.4*c0"),
        ] {
            let path = dir.join(name);
            let ok = std::process::Command::new("ffmpeg")
                .args(["-v", "error", "-y", "-f", "lavfi", "-i", filter, "-ar", "48000"])
                .arg(&path)
                .status()
                .is_ok_and(|s| s.success());
            if !ok {
                return crate::no_ffmpeg(name);
            }
            let ours = read_all(&mut Reader::open(&path).unwrap());
            let theirs = ffmpeg_stereo(&path);
            // ffmpeg не нормирует (сумма вкладов 1 + 2·0,707 может клиппить), у нас она — единица; уровень выравнивает поправка
            let most = 1.0 + std::f32::consts::SQRT_2;
            let theirs: Vec<f32> = theirs.iter().map(|b| b / most).collect();
            assert_eq!(ours.len(), theirs.len(), "{name}");
            let rms = |v: &[f32]| (v.iter().map(|x| x * x).sum::<f32>() / v.len() as f32).sqrt();
            let diff: Vec<f32> = ours.iter().zip(&theirs).map(|(a, b)| a - b).collect();
            assert!(rms(&ours) > 0.005, "{name}: тишина");
            assert!(rms(&diff) < rms(&theirs) / 100.0, "{name}: не как ffmpeg: {} против {}", rms(&diff), rms(&theirs));
        }
    }

    /// HE-AAC (путь FAAD2) здесь не задать: fdk-aac Fedora собран без SBR, родной кодер ffmpeg его не пишет.
    #[test]
    fn m4a_length_comes_from_mdhd_and_sound_is_whole() {
        let Some(path) = tone("lc.m4a", 3, &["-c:a", "aac"]) else { return };
        let mut reader = Reader::open(&path).unwrap();
        let rate = reader.rate as u64;
        let length = reader.frames.expect("длина m4a из mdhd");
        assert!(length.abs_diff(3 * rate) < rate / 10, "длина {length} при частоте {rate}");
        let sound = read_all(&mut reader);
        let peak = sound.iter().fold(0f32, |m, s| m.max(s.abs()));
        assert!(peak > 0.05, "AAC без звука");
        assert!(sound.iter().all(|s| s.is_finite()));
        assert!(((sound.len() / 2) as u64).abs_diff(3 * rate) < rate / 10);
    }

    #[test]
    fn id3_with_millions_of_frames_is_refused_ordinary_is_not() {
        let frame = |text: &[u8]| {
            let mut f = b"TXXX".to_vec();
            f.extend_from_slice(&(text.len() as u32 + 1).to_be_bytes());
            f.extend_from_slice(&[0, 0, 0]);
            f.extend_from_slice(text);
            f
        };
        let many: Vec<u8> = (0..MAX_ID3_FRAMES + 1).flat_map(|_| frame(b"a\0b")).collect();
        assert!(id3_frames(&many, true) > MAX_ID3_FRAMES);
        let few: Vec<u8> = [frame(b"x\0y"), frame(b"z\0w"), vec![0; 100]].concat();
        assert_eq!(id3_frames(&few, true), 2);
    }

    #[test]
    fn mp4_atom_longer_than_the_file_is_padded_only_for_sound() {
        let dir = std::env::temp_dir().join(format!("pereliv-pad-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let ftyp = dir.join("ftyp.m4a");
        let mut b = (1u32 << 30).to_be_bytes().to_vec();
        b.extend_from_slice(b"ftypM4A \0\0\0\0isom");
        std::fs::write(&ftyp, &b).unwrap();
        assert_eq!(mp4_cut_at(&ftyp), None);
        let started = std::time::Instant::now();
        assert!(Reader::open(&ftyp).is_err());
        assert!(started.elapsed() < std::time::Duration::from_secs(1));
        let mdat = dir.join("mdat.m4a");
        let mut b = 16u32.to_be_bytes().to_vec();
        b.extend_from_slice(b"ftypM4A \0\0\0\0");
        b.extend_from_slice(&1000u32.to_be_bytes());
        b.extend_from_slice(b"mdat\0\0");
        std::fs::write(&mdat, &b).unwrap();
        assert_eq!(mp4_cut_at(&mdat), Some((b.len() as u64, 16 + 1000)));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn chapters_nested_without_measure_are_refused_flat_ones_are_not() {
        let mut nested = Vec::new();
        for _ in 0..2000 {
            nested = chap(&nested);
        }
        assert!(chapters_too_deep(&nested, true));
        let flat: Vec<u8> = (0..500).flat_map(|_| chap(&chap(&[]))).collect();
        assert!(!chapters_too_deep(&flat, true));
    }

    #[test]
    fn impossible_rate_is_refused_at_open() {
        for rate in [1u32, 50_000_017] {
            let path = std::env::temp_dir().join(format!("pereliv-rate-{rate}-{}.wav", std::process::id()));
            let data = [0u8; 400];
            let mut b = b"RIFF".to_vec();
            b.extend_from_slice(&(36 + data.len() as u32).to_le_bytes());
            b.extend_from_slice(b"WAVEfmt ");
            b.extend_from_slice(&16u32.to_le_bytes());
            b.extend_from_slice(&[1, 0, 1, 0]);
            b.extend_from_slice(&rate.to_le_bytes());
            b.extend_from_slice(&rate.wrapping_mul(2).to_le_bytes());
            b.extend_from_slice(&[2, 0, 16, 0]);
            b.extend_from_slice(b"data");
            b.extend_from_slice(&(data.len() as u32).to_le_bytes());
            b.extend_from_slice(&data);
            std::fs::write(&path, b).unwrap();
            assert!(matches!(Reader::open(&path), Err(ReadError::Unsupported(_))), "{rate}");
            std::fs::remove_file(&path).unwrap();
        }
    }

    #[test]
    fn cut_m4a_is_padded_up_to_the_declared_end() {
        let path = std::env::temp_dir().join(format!("pereliv-cut-{}.m4a", std::process::id()));
        let mut bytes = Vec::new();
        bytes.extend_from_slice(&16u32.to_be_bytes());
        bytes.extend_from_slice(b"ftypM4A ....");
        bytes.extend_from_slice(&1000u32.to_be_bytes());
        bytes.extend_from_slice(b"mdatzvuk");
        fs_write(&path, &bytes);
        let real = bytes.len() as u64;
        assert_eq!(mp4_cut_at(&path), Some((real, 1016)));

        let past = Arc::new(AtomicBool::new(false));
        let mut padded = Padded { file: File::open(&path).unwrap(), base: 0, real, whole: 1016, at: 0, past: past.clone() };
        let mut all = Vec::new();
        padded.by_ref().take(real).read_to_end(&mut all).unwrap();
        assert_eq!(all, bytes);
        assert!(!past.load(Ordering::Relaxed));
        padded.seek(SeekFrom::Start(1000)).unwrap();
        let mut tail = [1u8; 32];
        assert_eq!(padded.read(&mut tail).unwrap(), 16);
        assert_eq!(tail[..16], [0u8; 16]);
        assert!(past.load(Ordering::Relaxed));
        assert_eq!(padded.read(&mut tail).unwrap(), 0);

        bytes.truncate(16);
        fs_write(&path, &bytes);
        assert_eq!(mp4_cut_at(&path), None);
        std::fs::remove_file(&path).unwrap();
    }

    #[test]
    fn mp3_format_change_is_found_only_between_real_frames() {
        let frame = |b2: u8| {
            let mut f = vec![0u8; mp3_frame(&[0xFF, 0xFB, b2, 0]).unwrap().0];
            f[..4].copy_from_slice(&[0xFF, 0xFB, b2, 0]);
            f
        };
        let (low, high) = (frame(0x90), frame(0x94));
        let same = [low.clone(), low.clone(), low.clone()].concat();
        assert_eq!(mp3_format_change(&same, 0), None);
        let mixed = [low.clone(), low.clone(), high.clone(), high.clone(), high.clone()].concat();
        assert_eq!(mp3_format_change(&mixed, 0), Some(low.len() * 2));
        let junk = [low.clone(), low.clone(), high[..4].to_vec(), vec![0; 40]].concat();
        assert_eq!(mp3_format_change(&junk, 0), None);
    }

    fn fs_write(path: &Path, bytes: &[u8]) {
        std::fs::write(path, bytes).unwrap();
    }
}
