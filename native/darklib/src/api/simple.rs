//! DarkLib FFI smoke surface (Stage 0).
//!
//! The real image/metadata API lands in sibling modules under `crate::api`
//! (see docs/10-DARKLIB.md). These two functions exist only to prove the
//! Dart -> Rust -> Dart round-trip and the version handshake build & link on
//! every target.

/// Round-trips a string across the FFI boundary. Used by the smoke test.
#[flutter_rust_bridge::frb(sync)]
pub fn greet(name: String) -> String {
    format!("Hello, {name}!")
}

/// The DarkLib core version (the crate's Cargo version), so the Dart side can
/// assert the bundled native library matches the bindings it was generated for.
#[flutter_rust_bridge::frb(sync)]
pub fn darklib_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    // FRB's defaults, but the console logger only at warnings outside debug
    // builds: its default, Trace, sent every dependency's debug lines (rav1e
    // writes one per frame) to logcat and os_log in release too.
    flutter_rust_bridge::setup_log_to_console(log_level());
    flutter_rust_bridge::setup_backtrace();
}

/// What [init_app] logs: everything in debug builds, warnings and errors
/// otherwise (release and profile, which build Rust in release).
fn log_level() -> log::LevelFilter {
    if cfg!(debug_assertions) {
        log::LevelFilter::Trace
    } else {
        log::LevelFilter::Warn
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn greet_round_trips() {
        assert_eq!(greet("DarkLib".to_string()), "Hello, DarkLib!");
    }

    #[test]
    fn version_matches_cargo() {
        assert_eq!(darklib_version(), env!("CARGO_PKG_VERSION"));
    }
}
