use std::io::{self, Cursor};

pub const WIDTH: u32 = 1920;
pub const HEIGHT: u32 = 1080;
pub const LIMIT: usize = 12 * 1024 * 1024;

/// Fit PNG, JPEG or SVG on an opaque white 1080p canvas without cropping.
/// Mermaid and Graphviz use the conversation's existing SVG renderer first.
pub fn render(bytes: &[u8]) -> io::Result<Vec<u8>> {
    if bytes.len() > LIMIT {
        return Err(io::Error::other("Image exceeds 12 MiB"));
    }
    let mut canvas = resvg::tiny_skia::Pixmap::new(WIDTH, HEIGHT).unwrap();
    canvas.fill(resvg::tiny_skia::Color::WHITE);
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") || bytes.starts_with(b"\xff\xd8") {
        let mut reader = image::ImageReader::new(Cursor::new(bytes)).with_guessed_format()?;
        let mut limits = image::Limits::default();
        limits.max_image_width = Some(16384);
        limits.max_image_height = Some(16384);
        limits.max_alloc = Some(256 * 1024 * 1024);
        reader.limits(limits);
        let img = reader.decode().map_err(io::Error::other)?;
        let img = img
            .resize(WIDTH, HEIGHT, image::imageops::FilterType::Lanczos3)
            .to_rgba8();
        let x = (WIDTH - img.width()) / 2;
        let y = (HEIGHT - img.height()) / 2;
        for (ix, iy, pixel) in img.enumerate_pixels() {
            let i = (((y + iy) * WIDTH + x + ix) * 4) as usize;
            let alpha = u32::from(pixel[3]);
            for c in 0..3 {
                canvas.data_mut()[i + c] =
                    ((u32::from(pixel[c]) * alpha + 255 * (255 - alpha) + 127) / 255) as u8;
            }
        }
    } else {
        let mut options = resvg::usvg::Options::default();
        options.fontdb_mut().load_system_fonts();
        // SVG must be self-contained: never read local files referenced by an image.
        options.image_href_resolver.resolve_string = Box::new(|_, _| None);
        let tree = resvg::usvg::Tree::from_data(bytes, &options).map_err(io::Error::other)?;
        let size = tree.size();
        let scale = (WIDTH as f32 / size.width()).min(HEIGHT as f32 / size.height());
        let transform = resvg::tiny_skia::Transform::from_row(
            scale,
            0.,
            0.,
            scale,
            (WIDTH as f32 - size.width() * scale) / 2.,
            (HEIGHT as f32 - size.height() * scale) / 2.,
        );
        resvg::render(&tree, transform, &mut canvas.as_mut());
    }
    Ok(canvas.take())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fits_svg_and_composites_transparency() {
        let frame = render(br##"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10" fill="red" opacity="0.5"/></svg>"##).unwrap();
        assert_eq!(&frame[..4], &[255, 255, 255, 255]);
        let center = ((HEIGHT / 2 * WIDTH + WIDTH / 2) * 4) as usize;
        assert_eq!(&frame[center..center + 4], &[255, 128, 128, 255]);
    }

    #[test]
    fn png_is_decoded_and_fitted() {
        let img = image::RgbaImage::from_pixel(2, 1, image::Rgba([0, 0, 255, 128]));
        let mut png = Cursor::new(Vec::new());
        img.write_to(&mut png, image::ImageFormat::Png).unwrap();
        let frame = render(png.get_ref()).unwrap();
        assert_eq!(&frame[..4], &[255; 4]);
        let center = ((HEIGHT / 2 * WIDTH + WIDTH / 2) * 4) as usize;
        assert_eq!(&frame[center..center + 4], &[127, 127, 255, 255]);
    }

    #[test]
    fn rejects_invalid_and_oversized_data() {
        assert!(render(b"not an image").is_err());
        assert!(render(&vec![0; LIMIT + 1]).is_err());
    }
}
