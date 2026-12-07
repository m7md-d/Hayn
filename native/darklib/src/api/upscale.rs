use std::sync::atomic::{AtomicBool, Ordering};

use crate::engine::upscale;

pub struct ImageUpscalePlan {
    pub platform_decode: bool,
    pub working_bytes: u32,
}

pub fn plan_image_upscale(source: Vec<u8>) -> Result<ImageUpscalePlan, String> {
    let plan = upscale::plan(&source).map_err(|failure| failure.code().to_owned())?;
    Ok(ImageUpscalePlan {
        platform_decode: plan.platform_decode,
        working_bytes: plan.working_bytes as u32,
    })
}

#[flutter_rust_bridge::frb(opaque)]
pub struct ImageUpscaleJob {
    cancelled: AtomicBool,
}

impl Default for ImageUpscaleJob {
    fn default() -> Self {
        Self {
            cancelled: AtomicBool::new(false),
        }
    }
}

impl ImageUpscaleJob {
    #[flutter_rust_bridge::frb(sync)]
    pub fn new() -> Self {
        Self::default()
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Relaxed);
    }

    pub fn process(&self, source: Vec<u8>, normalized: Option<Vec<u8>>) -> Result<Vec<u8>, String> {
        upscale::run(&source, normalized.as_deref(), &self.cancelled)
            .map_err(|failure| failure.code().to_owned())
    }
}
