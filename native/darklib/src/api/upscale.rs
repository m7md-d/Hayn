//! Fallin Soft ×2 upscaling. DarkLib reads the image and cuts and joins the
//! model's tiles; Hayn runs the model on the phone's accelerator, one tile at
//! a time, reporting progress and stopping between tiles when cancelled.

use std::sync::Mutex;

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

/// The model's fixed tile side, in source pixels (input SIDE², output
/// (2·SIDE)², both 8-bit RGB).
#[flutter_rust_bridge::frb(sync)]
pub fn image_upscale_tile_side() -> u32 {
    upscale::SIDE
}

/// Decodes `source` (or the platform's upright sRGB PNG `normalized`, when
/// the plan asks for it) and cuts it into tiles.
pub fn open_image_upscale(
    source: Vec<u8>,
    normalized: Option<Vec<u8>>,
) -> Result<ImageUpscaleJob, String> {
    upscale::Job::open(&source, normalized.as_deref())
        .map(|job| ImageUpscaleJob {
            job: Mutex::new(Some(job)),
        })
        .map_err(|failure| failure.code().to_owned())
}

#[flutter_rust_bridge::frb(opaque)]
pub struct ImageUpscaleJob {
    job: Mutex<Option<upscale::Job>>,
}

impl ImageUpscaleJob {
    fn with<T>(
        &self,
        f: impl FnOnce(&mut upscale::Job) -> Result<T, upscale::Failure>,
    ) -> Result<T, String> {
        let mut guard = self.job.lock().map_err(|_| "engine".to_owned())?;
        let job = guard.as_mut().ok_or_else(|| "engine".to_owned())?;
        f(job).map_err(|failure| failure.code().to_owned())
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn tile_count(&self) -> u32 {
        self.with(|job| Ok(job.tile_count())).unwrap_or(0)
    }

    pub fn tile(&self, index: u32) -> Result<Vec<u8>, String> {
        self.with(|job| job.tile(index))
    }

    pub fn put(&self, index: u32, enlarged: Vec<u8>) -> Result<(), String> {
        self.with(|job| job.put(index, &enlarged))
    }

    /// The enlarged PNG; the job is empty afterwards.
    pub fn finish(&self) -> Result<Vec<u8>, String> {
        let job = self
            .job
            .lock()
            .map_err(|_| "engine".to_owned())?
            .take()
            .ok_or_else(|| "engine".to_owned())?;
        job.finish().map_err(|failure| failure.code().to_owned())
    }
}
