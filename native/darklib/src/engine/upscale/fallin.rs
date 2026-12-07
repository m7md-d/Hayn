use std::sync::OnceLock;

use rten::Model;
use rten_tensor::{prelude::*, NdTensor};

use super::{Backend, Failure, Geometry, Result};

const MODEL: &[u8] = include_bytes!("../../../models/fallin-soft-x2.rten");
static LOADED: OnceLock<std::result::Result<Model, rten::ModelLoadError>> = OnceLock::new();

pub(super) struct FallinSoft;

impl Backend for FallinSoft {
    fn geometry(&self) -> Geometry {
        Geometry {
            scale: 2,
            tile: 128,
            overlap: 40,
            workspace_bytes: 176 * 1024 * 1024,
        }
    }

    fn upscale_rgb(&self, width: u32, height: u32, rgb: &[u8]) -> Result<Vec<u8>> {
        let model = LOADED
            .get_or_init(|| Model::load_static_slice(MODEL))
            .as_ref()
            .map_err(|_| Failure::Engine)?;
        let (width, height) = (width as usize, height as usize);
        // The graph downsamples twice and reflect-pads by 38 pixels internally.
        let padded_width = width.max(40).next_multiple_of(4);
        let padded_height = height.max(40).next_multiple_of(4);
        let area = padded_width * padded_height;
        let mut nchw = vec![0.0_f32; area * 3];
        for y in 0..padded_height {
            for x in 0..padded_width {
                let from = (reflect(y, height) * width + reflect(x, width)) * 3;
                for channel in 0..3 {
                    nchw[channel * area + y * padded_width + x] =
                        f32::from(rgb[from + channel]) / 255.0;
                }
            }
        }
        let input = NdTensor::from_data([1, 3, padded_height, padded_width], nchw);
        let output = model
            .run_one(input.view().into(), None)
            .map_err(|_| Failure::Engine)?
            .into_tensor::<f32>()
            .ok_or(Failure::Engine)?;
        let scale = self.geometry().scale as usize;
        if output.shape() != [1, 3, padded_height * scale, padded_width * scale] {
            return Err(Failure::Engine);
        }

        let mut rgb = Vec::with_capacity(width * height * scale * scale * 3);
        for y in 0..height * scale {
            for x in 0..width * scale {
                for channel in 0..3 {
                    let value = output[[0, channel, y, x]];
                    if !value.is_finite() {
                        return Err(Failure::Engine);
                    }
                    rgb.push((value.clamp(0.0, 1.0) * 255.0).round() as u8);
                }
            }
        }
        Ok(rgb)
    }
}

fn reflect(at: usize, size: usize) -> usize {
    if size == 1 {
        return 0;
    }
    let period = 2 * (size - 1);
    let index = at % period;
    index.min(period - index)
}
