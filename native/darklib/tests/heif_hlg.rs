use darklib::engine::{codec::heif_hlg, color, metadata};

fn grid() -> Vec<u8> {
    // Exercise HLG layout with the existing HEIF grid. Remove the alpha link
    // and set the primaries and transfer on the container. PPM samples below
    // act as the decoder, so the original HEVC tile pixels are immaterial.
    let mut grid = include_bytes!("fixtures/apple_heic_alpha_grid.heic").to_vec();
    let alpha = grid.windows(4).position(|tag| tag == b"auxl").unwrap();
    grid[alpha..alpha + 4].copy_from_slice(b"free");
    let colour = grid.windows(8).position(|tag| tag == b"colrnclx").unwrap() + 8;
    grid[colour..colour + 4].copy_from_slice(&[0, 9, 0, 18]);
    grid
}

#[test]
fn hlg_sdr_grid_places_every_frame_and_crops_padding() {
    let grid = grid();
    let plan = heif_hlg::stream(&grid).unwrap();
    assert_eq!(plan.frames, 6);
    assert_eq!(plan.frame_pixels, 512 * 512);
    let mut decoded = Vec::new();
    for tile in 0..plan.frames as u8 {
        decoded.extend_from_slice(b"P6\n512 512\n255\n");
        decoded.extend(std::iter::repeat_n(tile, 512 * 512 * 3));
    }
    let png = heif_hlg::assemble(&grid, decoded.as_slice(), None).unwrap();
    let actual = image::load_from_memory(&png).unwrap().into_rgb8();
    assert_eq!(actual.dimensions(), (1280, 960));
    assert_eq!(
        metadata::extract(&png).icc,
        color::synthesize_from_cicp(1, 13)
    );
    for y in 0..2 {
        for x in 0..3 {
            assert_eq!(actual.get_pixel(x * 512, y * 512).0, [(y * 3 + x) as u8; 3]);
        }
    }
    assert_eq!(actual.get_pixel(1279, 959).0, [5; 3]);

    assert!(heif_hlg::assemble(&grid, &decoded[..decoded.len() - 1], None).is_err());
    decoded.push(0);
    assert!(heif_hlg::assemble(&grid, decoded.as_slice(), None).is_err());
    decoded[3] = b'4'; // The decoder reported 412x512 for the first tile.
    assert!(heif_hlg::assemble(&grid, decoded.as_slice(), None).is_err());
}
