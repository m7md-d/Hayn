//! Assemble full-canvas stills with independent durations. libwebp owns RIFF
//! framing, including alpha, padding and the animation loop count.
use libwebp_sys as wp;

/// The stills are read here from their files and the animation written to
/// `out_path`, so the frames never cross the bridge (M2). They stay in
/// memory here until the result is written: about twice their size.
pub fn mux_photo_webp(
    frame_paths: Vec<String>,
    delays_ms: Vec<i32>,
    loop_count: i32,
    out_path: String,
) -> Result<(), String> {
    if frame_paths.len() < 2
        || !(0..=65535).contains(&loop_count)
        || frame_paths.len() != delays_ms.len()
        || delays_ms.iter().any(|&d| !(1..=0xffffff).contains(&d))
    {
        return Err("Invalid WebP frame timeline".into());
    }
    let frames = frame_paths
        .iter()
        .map(std::fs::read)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("WebP frame read: {}", e.kind()))?;
    struct Mux(*mut wp::WebPMux);
    impl Drop for Mux {
        fn drop(&mut self) {
            // SAFETY: Mux exclusively owns the allocation from WebPMuxNew.
            unsafe { wp::WebPMuxDelete(self.0) }
        }
    }
    fn check(result: wp::WebPMuxError) -> Result<(), String> {
        if result == wp::WebPMuxError::WEBP_MUX_OK {
            Ok(())
        } else {
            Err(format!("WebPMux: {result:?}"))
        }
    }
    let mux = Mux(wp::WebPMuxNew());
    if mux.0.is_null() {
        return Err("WebPMux allocation failed".into());
    }
    let params = wp::WebPMuxAnimParams {
        bgcolor: 0,
        loop_count,
    };
    // SAFETY: Every borrowed frame lives through assembly (copy_data=0):
    // `frames` is dropped after `mux` (declared before it). Assemble
    // allocates a separate result; it is written out before WebPDataClear.
    unsafe {
        check(wp::WebPMuxSetAnimationParams(mux.0, &params))?;
        for (bytes, duration) in frames.iter().zip(delays_ms) {
            let frame = wp::WebPMuxFrameInfo {
                bitstream: wp::WebPData {
                    bytes: bytes.as_ptr(),
                    size: bytes.len(),
                },
                x_offset: 0,
                y_offset: 0,
                duration,
                id: wp::WebPChunkId::WEBP_CHUNK_ANMF,
                dispose_method: wp::WebPMuxAnimDispose::WEBP_MUX_DISPOSE_NONE,
                blend_method: wp::WebPMuxAnimBlend::WEBP_MUX_NO_BLEND,
                pad: [0],
            };
            check(wp::WebPMuxPushFrame(mux.0, &frame, 0))?;
        }
        let mut out = wp::WebPData::default();
        check(wp::WebPMuxAssemble(mux.0, &mut out))?;
        let written = std::fs::write(&out_path, std::slice::from_raw_parts(out.bytes, out.size));
        wp::WebPDataClear(&mut out);
        written.map_err(|e| {
            let _ = std::fs::remove_file(&out_path);
            format!("WebP write: {}", e.kind())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("darklib-m2-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    /// Three 4×2 stills, the middle one half transparent, from their files.
    fn stills(d: &std::path::Path) -> Vec<String> {
        (0..3u8)
            .map(|i| {
                let mut px = Vec::new();
                for p in 0..8u8 {
                    px.extend([i * 80, p * 30, 200, if i == 1 && p < 4 { 0 } else { 255 }]);
                }
                let webp = webp::Encoder::from_rgba(&px, 4, 2).encode_lossless();
                let path = d.join(format!("{i}.webp"));
                std::fs::write(&path, &*webp).unwrap();
                path.to_string_lossy().into_owned()
            })
            .collect()
    }

    #[test]
    fn frames_from_files_keep_order_timing_alpha_and_loop() {
        let d = dir("ok");
        let out = d.join("out.webp");
        mux_photo_webp(
            stills(&d),
            vec![40, 120, 1000],
            3,
            out.to_string_lossy().into(),
        )
        .unwrap();
        let bytes = std::fs::read(&out).unwrap();
        let anim = webp::AnimDecoder::new(&bytes).decode().unwrap();
        assert_eq!(anim.loop_count, 3);
        let frames: Vec<_> = anim.into_iter().collect();
        assert_eq!(frames.len(), 3);
        // Timestamps are each frame's end.
        let ends: Vec<i32> = frames.iter().map(|f| f.get_time_ms()).collect();
        assert_eq!(ends, [40, 160, 1160]);
        // NO_BLEND: the transparent half of the middle frame stays clear.
        let middle = frames[1].get_image();
        assert_eq!(middle[3], 0);
        assert_eq!(middle[4 * 4 + 3], 255);
        assert_eq!(frames[2].get_image()[0], 160);
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_missing_frame_or_unwritable_result_leaves_no_file() {
        let d = dir("fail");
        let mut paths = stills(&d);
        let out = d.join("out.webp");
        paths[1] = d.join("gone.webp").to_string_lossy().into();
        assert!(mux_photo_webp(paths, vec![40; 3], 0, out.to_string_lossy().into()).is_err());
        assert!(!out.exists());
        // A not-WebP frame: libwebp refuses it at push.
        let paths = stills(&d);
        std::fs::write(&paths[2], b"not webp").unwrap();
        assert!(mux_photo_webp(paths, vec![40; 3], 0, out.to_string_lossy().into()).is_err());
        assert!(!out.exists());
        // Unwritable destination (a directory).
        let blocked = d.join("blocked");
        std::fs::create_dir(&blocked).unwrap();
        assert!(
            mux_photo_webp(stills(&d), vec![40; 3], 0, blocked.to_string_lossy().into()).is_err()
        );
        std::fs::remove_dir_all(&d).unwrap();
    }
}
