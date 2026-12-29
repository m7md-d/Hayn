//! The limit is the process's, so it has a test program of its own (IMG-95).

use darklib::api::codec::limit_avif_side;
use darklib::engine::codec::{encode, Decoded, Target};
use darklib::engine::metadata::isobmff;

/// How many cells an opaque picture of `width` by 72 is written in; 0 for one item.
fn cells(width: u32) -> usize {
    let img = Decoded {
        width,
        height: 72,
        rgba: [90u8, 140, 200, 255].repeat(width as usize * 72),
    };
    let target = Target::Avif {
        quality: 80,
        depth: Some(8),
    };
    let avif = encode(&img, target).unwrap();
    let primary = isobmff::primary_item_id(&avif).unwrap();
    isobmff::read_grid(&avif, primary).map_or(0, |grid| grid.tiles.len())
}

#[test]
fn the_side_is_4096_until_the_app_lowers_it() {
    assert_eq!([2056, 4096, 4104].map(cells), [0, 0, 2]);
    limit_avif_side(2048);
    assert_eq!([2048, 2056, 4096, 4104].map(cells), [0, 2, 2, 3]);
}
