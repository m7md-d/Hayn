//! Assemble full-canvas stills with independent durations. libwebp owns RIFF
//! framing, including alpha, padding and the animation loop count.
use libwebp_sys as wp;

pub fn mux_photo_webp(
    frames: Vec<Vec<u8>>,
    delays_ms: Vec<i32>,
    loop_count: i32,
) -> Result<Vec<u8>, String> {
    if frames.len() < 2
        || !(0..=65535).contains(&loop_count)
        || frames.len() != delays_ms.len()
        || delays_ms.iter().any(|&d| !(1..=0xffffff).contains(&d))
    {
        return Err("Invalid WebP frame timeline".into());
    }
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
    // SAFETY: Every borrowed frame lives through assembly (copy_data=0).
    // Assemble allocates a separate result; copy it before WebPDataClear.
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
        let bytes = std::slice::from_raw_parts(out.bytes, out.size).to_vec();
        wp::WebPDataClear(&mut out);
        Ok(bytes)
    }
}
