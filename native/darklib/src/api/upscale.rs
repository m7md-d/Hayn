//! Fallin Soft ×2 upscaling. DarkLib reads the image and cuts and joins the
//! model's tiles; Hayn runs the model on the phone's accelerator, one tile at
//! a time, reporting progress and stopping between tiles when cancelled.

use std::path::Path;
use std::sync::Mutex;

use crate::engine::upscale;

pub struct ImageUpscalePlan {
    pub platform_decode: bool,
    /// Above the limit: [`open_image_upscale`] needs an `output`.
    pub large: bool,
    /// At most 4 GiB - 1, for what would need more.
    pub working_bytes: u32,
}

/// `allow_large`: the user turned the size limit off.
pub fn plan_image_upscale(source: Vec<u8>, allow_large: bool) -> Result<ImageUpscalePlan, String> {
    let plan = upscale::plan(&source, allow_large).map_err(|failure| failure.code().to_owned())?;
    Ok(ImageUpscalePlan {
        platform_decode: plan.platform_decode,
        large: plan.large,
        working_bytes: u32::try_from(plan.working_bytes).unwrap_or(u32::MAX),
    })
}

/// The model's fixed tile side, in source pixels (input SIDE², output
/// (2·SIDE)², both 8-bit RGB).
#[flutter_rust_bridge::frb(sync)]
pub fn image_upscale_tile_side() -> u32 {
    upscale::SIDE
}

/// Decodes `source` (or the platform's upright sRGB PNG `normalized`, when
/// the plan asks for it) and cuts it into tiles. With `output`, for a `large`
/// plan, the source is read and the enlarged PNG written to that path a row
/// of tiles at a time, the tiles in order.
pub fn open_image_upscale(
    source: Vec<u8>,
    normalized: Option<Vec<u8>>,
    output: Option<String>,
) -> Result<ImageUpscaleJob, String> {
    let job = match output {
        None => {
            upscale::Job::open(&source, normalized.as_deref()).map(|job| Job::Whole(Box::new(job)))
        }
        Some(path) => upscale::strips::Job::open(&source, normalized.as_deref(), Path::new(&path))
            .map(|job| Job::Strips(Box::new(job))),
    };
    job.map(|job| ImageUpscaleJob {
        job: Mutex::new(Some(job)),
    })
    .map_err(|failure| failure.code().to_owned())
}

enum Job {
    Whole(Box<upscale::Job>),
    Strips(Box<upscale::strips::Job>),
}

#[flutter_rust_bridge::frb(opaque)]
pub struct ImageUpscaleJob {
    job: Mutex<Option<Job>>,
}

impl ImageUpscaleJob {
    fn with<T>(
        &self,
        f: impl FnOnce(&mut Job) -> Result<T, upscale::Failure>,
    ) -> Result<T, String> {
        let mut guard = self.job.lock().map_err(|_| "engine".to_owned())?;
        let job = guard.as_mut().ok_or_else(|| "engine".to_owned())?;
        f(job).map_err(|failure| failure.code().to_owned())
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn tile_count(&self) -> u32 {
        self.with(|job| {
            Ok(match job {
                Job::Whole(job) => job.tile_count(),
                Job::Strips(job) => job.tile_count(),
            })
        })
        .unwrap_or(0)
    }

    pub fn tile(&self, index: u32) -> Result<Vec<u8>, String> {
        self.with(|job| match job {
            Job::Whole(job) => job.tile(index),
            Job::Strips(job) => job.tile(index),
        })
    }

    pub fn put(&self, index: u32, enlarged: Vec<u8>) -> Result<(), String> {
        self.with(|job| match job {
            Job::Whole(job) => job.put(index, &enlarged),
            Job::Strips(job) => job.put(index, &enlarged),
        })
    }

    /// The enlarged PNG, empty when it went to a file; the job is empty
    /// afterwards.
    pub fn finish(&self) -> Result<Vec<u8>, String> {
        let job = self
            .job
            .lock()
            .map_err(|_| "engine".to_owned())?
            .take()
            .ok_or_else(|| "engine".to_owned())?;
        match job {
            Job::Whole(job) => job.finish(),
            Job::Strips(job) => job.finish().map(|()| Vec::new()),
        }
        .map_err(|failure| failure.code().to_owned())
    }
}
