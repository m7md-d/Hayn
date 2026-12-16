//! Damaged AVIF files must be refused, never end the process (Hayn IMG-54).
//! rav1d 1.1.0 panicked inside its C entry point when a picture's tiles were
//! unreadable, which aborts: there is nothing to catch, so a regression here
//! kills this test binary rather than failing an assertion.

use std::path::{Path, PathBuf};

use darklib::engine::codec::{self, region::AvifRegion};

/// Every AVIF fixture: single items, grids, alpha, 8 and 10 bits.
fn fixtures() -> Vec<PathBuf> {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    let mut files: Vec<_> = std::fs::read_dir(dir)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "avif"))
        .collect();
    files.sort();
    assert!(!files.is_empty());
    files
}

/// `file` with its coded data from `percent` on replaced by `fill`, as an
/// unfinished download or copy leaves it: the container stays whole.
fn damaged(file: &[u8], percent: usize, fill: u8) -> Option<Vec<u8>> {
    let data = file.windows(4).position(|w| w == b"mdat")? + 4;
    let mut out = file.to_vec();
    out[data + (file.len() - data) * percent / 100..].fill(fill);
    Some(out)
}

#[test]
fn damaged_files_return_instead_of_aborting() {
    let cache = Path::new(env!("CARGO_TARGET_TMPDIR")).join("damaged_avif");
    std::fs::create_dir_all(&cache).unwrap();
    let mut refused = 0;
    for path in fixtures() {
        let file = std::fs::read(&path).unwrap();
        for percent in [0, 2, 10, 25, 50, 75, 90] {
            for fill in [0x00, 0xff] {
                let Some(bytes) = damaged(&file, percent, fill) else {
                    continue;
                };
                refused += usize::from(codec::decode(&bytes, None).is_err());
                // The viewer's way in.
                let _ = AvifRegion::open(bytes, &cache);
            }
        }
    }
    // Reaching this line is the point; most of the damage is also noticed.
    assert!(refused > 0);
}

/// Hayn IMG-55: ImageIO answers these with a black picture, so the app asks
/// first. No fixture as it is may be called damaged, whatever `decode`
/// supports of it (PQ, a clean aperture, alpha per tile, a sequence).
#[test]
fn damage_is_told_apart_from_what_is_not_supported() {
    for path in fixtures() {
        let file = std::fs::read(&path).unwrap();
        assert!(!codec::avif_damaged(&file), "{}", path.display());
        let data = file.windows(4).position(|w| w == b"mdat").unwrap() + 4;
        // Later cuts can fall after the image, which is then whole.
        for percent in [0, 10] {
            let cut = &file[..data + (file.len() - data) * percent / 100];
            assert!(codec::avif_damaged(cut), "{} cut", path.display());
        }
        // A trailer some cameras append is not a cut file.
        let mut trailer = file.clone();
        trailer.extend_from_slice(b"\x7f\0\0\0junkSEFT");
        assert!(!codec::avif_damaged(&trailer), "{}", path.display());
        let zeroed = damaged(&file, 0, 0).unwrap();
        assert!(codec::avif_damaged(&zeroed), "{}", path.display());
    }
    assert!(!codec::avif_damaged(b"not an image"));
}

/// A file that ends before its last `mdat` says it does, with every byte of
/// the picture there, is sound: ImageIO and libavif show it (Hayn IMG-55).
#[test]
fn a_short_box_around_a_whole_picture_is_not_damage() {
    for path in fixtures() {
        let file = std::fs::read(&path).unwrap();
        let mut tail = file.clone();
        tail.extend_from_slice(&5000u32.to_be_bytes());
        tail.extend_from_slice(b"mdat");
        tail.extend_from_slice(&[0; 100]);
        assert!(!codec::avif_damaged(&tail), "{} tail", path.display());

        let at = file.windows(4).position(|w| w == b"mdat").unwrap() - 4;
        let size = u32::from_be_bytes(file[at..at + 4].try_into().unwrap()) as usize;
        if at + size == file.len() {
            let mut long = file.clone();
            long[at..at + 4].copy_from_slice(&(size as u32 + 100).to_be_bytes());
            assert!(!codec::avif_damaged(&long), "{} size", path.display());
        }
    }
}
