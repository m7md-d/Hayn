//! Runs the lossless video editor on a file, for checking its output with
//! independent players (tool/video_research/check_edit.sh, docs/27).
//! Usage: video_edit <in> <out> [trim <start_s> <end_s>] [clap|sps <x> <y> <w> <h>] [cover <jpeg>]
//!        video_edit <in>            (inspect only)

use std::fs::File;
use std::io::BufWriter;

use darkvid::{edit, inspect, CropMethod, CropRequest, EditPlan};

fn main() {
    let a: Vec<String> = std::env::args().skip(1).collect();
    let mut src = File::open(&a[0]).expect("open input");
    if a.len() == 1 {
        println!("{:?}", inspect(&mut src));
        return;
    }
    let mut plan = EditPlan::default();
    let mut i = 2;
    while i < a.len() {
        let n = |k: usize| a[i + k].parse::<f64>().expect("number");
        match a[i].as_str() {
            "trim" => {
                plan.trim = Some(((n(1) * 1e6) as i64, (n(2) * 1e6) as i64));
                i += 3;
            }
            m @ ("clap" | "sps") => {
                let method = if m == "clap" {
                    CropMethod::CleanAperture
                } else {
                    CropMethod::ParameterSets
                };
                plan.crop = Some(CropRequest {
                    x: n(1) as u32,
                    y: n(2) as u32,
                    w: n(3) as u32,
                    h: n(4) as u32,
                    method,
                });
                i += 5;
            }
            "cover" => {
                plan.cover = Some(std::fs::read(&a[i + 1]).expect("cover jpeg"));
                i += 2;
            }
            other => panic!("unknown argument {other}"),
        }
    }
    let mut dst = BufWriter::new(File::create(&a[1]).expect("create output"));
    match edit(&mut src, &mut dst, &plan, &mut |_| true) {
        Ok(r) => println!("{r:?}"),
        Err(e) => {
            drop(dst);
            let _ = std::fs::remove_file(&a[1]);
            eprintln!("error: {e}");
            std::process::exit(1);
        }
    }
}
