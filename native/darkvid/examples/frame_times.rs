//! Prints the frame times DarkVid reads from a file's tables, one per line in
//! microseconds, or `none` where it leaves them to a decoder
//! (tool/video_research/check_frame_times.py compares them with ffprobe).
//! Usage: frame_times <video>

use std::fs::File;

fn main() {
    let path = std::env::args().nth(1).expect("usage: frame_times <video>");
    let mut src = File::open(path).expect("open");
    match darkvid::frame_times(&mut src).expect("read") {
        Some(times) => times.iter().for_each(|t| println!("{t}")),
        None => println!("none"),
    }
}
