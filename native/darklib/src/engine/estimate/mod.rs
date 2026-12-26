//! How large images will be once compressed, without compressing them.
//!
//! A lossy codec transforms small blocks, divides each coefficient by a step
//! the quality sets, and writes what is not zero. So an image's size follows
//! from how large its coefficients are, against that step. This module keeps
//! that one fact about an image, its [`Content`]: histograms of the
//! coefficients of up to [`content::BLOCKS`] blocks spread over it. They say
//! nothing of a codec or a quality, so one look at an image answers for every
//! target, and moving a quality slider costs no more reading.
//!
//! [`Model`] turns facts into bytes in two ways:
//! - from the image's [`Content`] ([`Model::from_content`]): a few percent off
//!   over a batch;
//! - from its size on disk and its dimensions alone ([`Model::from_facts`]):
//!   no file is opened, and it is some 20% off over a batch.
//!
//! [`batch::Batch`] joins them for thousands of images: the total is known at
//! once from the facts, and each image looked at corrects it.
//!
//! The numbers of the model are in `table.rs`, written by `size_bench
//! calibrate` from real encodes. Run it again whenever an encoder or its
//! settings change (docs/size-estimation-research/CALIBRATION.md).

pub mod batch;
pub mod content;
mod jpeg;
pub mod model;
mod table;

pub use batch::Batch;
pub use content::Content;
pub use model::{Estimate, Model, Output, SourceFacts};
