//! Своя обложка: картинка от человека → JPEG до 1000 точек по стороне.
//! Перекодирование убирает сведения о съёмке (место, дата, камера): в файл музыки они не попадают.

use crate::i18n::{self, tr};
use std::io::Cursor;

use image::codecs::jpeg::JpegEncoder;
use image::{DynamicImage, ImageDecoder, ImageFormat, ImageReader};

pub const MAX_BYTES: usize = 32 << 20;
pub const MAX_SIDE: u32 = 8192;

pub const SIDE: u32 = 1000;

/// `side`: для тега 1000, для Discord меньше.
pub fn shrink(bytes: &[u8], side: u32) -> Result<Vec<u8>, String> {
    if bytes.len() > MAX_BYTES {
        return Err(tr("картинка больше 32 МБ").into());
    }
    let reader = ImageReader::new(Cursor::new(bytes)).with_guessed_format().map_err(|e| e.to_string())?;
    if !matches!(reader.format(), Some(ImageFormat::Jpeg | ImageFormat::Png | ImageFormat::WebP)) {
        return Err(tr("годятся jpg, png и webp").into());
    }
    let mut decoder = reader.into_decoder().map_err(|e| format!("{}: {e}", tr("картинка не читается")))?;
    let (w, h) = decoder.dimensions();
    if w > MAX_SIDE || h > MAX_SIDE {
        return Err(i18n::picture_limit(MAX_SIDE));
    }
    // Снимок с телефона лежит боком, а поворот записан отдельно
    let orientation = decoder.orientation().map_err(|e| e.to_string())?;
    let mut picture = DynamicImage::from_decoder(decoder).map_err(|e| format!("{}: {e}", tr("картинка не читается")))?;
    picture.apply_orientation(orientation);
    // Огромное сперва грубо усредняется до двойной стороны (быстро), потом Lanczos
    if picture.width() > side * 2 || picture.height() > side * 2 {
        picture = picture.thumbnail(side * 2, side * 2);
    }
    if picture.width() > side || picture.height() > side {
        picture = picture.resize(side, side, image::imageops::FilterType::Lanczos3);
    }
    // Прозрачное — на белом: в JPEG прозрачности нет
    let rgb = if picture.color().has_alpha() {
        let rgba = picture.to_rgba8();
        image::RgbImage::from_fn(rgba.width(), rgba.height(), |x, y| {
            let [r, g, b, a] = rgba.get_pixel(x, y).0;
            let mix = |c: u8| ((c as u32 * a as u32 + 255 * (255 - a as u32)) / 255) as u8;
            image::Rgb([mix(r), mix(g), mix(b)])
        })
    } else {
        picture.to_rgb8()
    };
    let mut out = Vec::new();
    JpegEncoder::new_with_quality(&mut out, 90).encode_image(&rgb).map_err(|e| e.to_string())?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encode(img: DynamicImage, format: ImageFormat) -> Vec<u8> {
        let mut out = Cursor::new(Vec::new());
        img.write_to(&mut out, format).unwrap();
        out.into_inner()
    }

    #[test]
    fn picture_shrinks_to_its_side_and_small_keeps_its_size() {
        let png = encode(DynamicImage::new_rgba8(2400, 1200), ImageFormat::Png);
        let jpeg = shrink(&png, SIDE).unwrap();
        assert_eq!(&jpeg[..2], &[0xFF, 0xD8]);
        let back = image::load_from_memory(&jpeg).unwrap();
        assert_eq!((back.width(), back.height()), (1000, 500));
        assert_eq!(back.to_rgb8().get_pixel(10, 10).0, [255, 255, 255]);
        let jpeg = shrink(&encode(DynamicImage::new_rgb8(3000, 2000), ImageFormat::Png), 300).unwrap();
        let back = image::load_from_memory(&jpeg).unwrap();
        assert_eq!((back.width(), back.height()), (300, 200));
        let jpeg = shrink(&encode(DynamicImage::new_rgb8(300, 300), ImageFormat::Jpeg), SIDE).unwrap();
        let back = image::load_from_memory(&jpeg).unwrap();
        assert_eq!((back.width(), back.height()), (300, 300));
    }

    #[test]
    fn side_limit_and_exif_turn_are_kept() {
        let wide = encode(DynamicImage::new_rgb8(MAX_SIDE + 1, 1), ImageFormat::Png);
        assert!(shrink(&wide, SIDE).unwrap_err().contains("8192"));
        // Снимок боком: EXIF Orientation = 6 (повернуть на 90°) — стороны меняются местами
        let jpeg = encode(DynamicImage::new_rgb8(40, 20), ImageFormat::Jpeg);
        let mut tiff = b"Exif\0\0MM\0*".to_vec();
        tiff.extend_from_slice(&8u32.to_be_bytes());
        tiff.extend_from_slice(&1u16.to_be_bytes());
        tiff.extend_from_slice(&[0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0]);
        tiff.extend_from_slice(&0u32.to_be_bytes());
        let mut app1 = vec![0xFF, 0xE1];
        app1.extend_from_slice(&(tiff.len() as u16 + 2).to_be_bytes());
        app1.extend_from_slice(&tiff);
        let turned = [&jpeg[..2], &app1, &jpeg[2..]].concat();
        let back = image::load_from_memory(&shrink(&turned, SIDE).unwrap()).unwrap();
        assert_eq!((back.width(), back.height()), (20, 40));
    }

    #[test]
    fn wrong_things_are_refused_with_a_reason() {
        assert!(shrink(b"not a picture", SIDE).unwrap_err().contains("jpg"));
        assert!(shrink(b"GIF89a\x01\x00\x01\x00\x00\x00\x00", SIDE).is_err());
        assert!(shrink(&vec![0u8; MAX_BYTES + 1], SIDE).unwrap_err().contains("32 МБ"));
        // Обрезанный JPEG — ошибка или серый хвост, но не паника
        let jpeg = encode(DynamicImage::new_rgb8(64, 64), ImageFormat::Jpeg);
        let _ = shrink(&jpeg[..jpeg.len() / 3], SIDE);
    }
}
