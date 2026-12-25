//! DarkVid — lossless video edits on MP4/MOV (Hayn docs/27-VIDEO-RESEARCH.md): trimming the
//! start and end, and cropping the edges, without re-encoding a sample.
//!
//! * **Trim** keeps every sample from the sync sample before the start up to
//!   the last one shown before the end, and an edit list (`elst`) hides the
//!   extra frames, so the cut is exact to the frame.
//! * **Crop** is metadata only, one method per platform (user decision
//!   2026-12-02): the QuickTime clean aperture (`clap`), which Apple players
//!   apply, or the crop window in the sequence parameter set, which Android
//!   and most decoders apply. Never both: ffmpeg applies both on top of each
//!   other.
//!
//! The movie header is rebuilt in memory; sample data is copied from the
//! source in its stored order, and the output puts `moov` before `mdat`.

pub mod boxes;
pub mod compress;
mod edit;
mod error;
mod fragments;
pub mod sps;
pub mod tables;
pub mod upscale;

pub use edit::{
    edit, frame_times, inspect, unsaid_bt709, CropMethod, CropRequest, EditPlan, EditReport,
    VideoInfo,
};
pub use error::{Error, Result};
