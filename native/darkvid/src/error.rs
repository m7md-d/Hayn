//! Result + error type for DarkVid.

use std::fmt;

/// Errors from DarkVid operations, small and `Clone` so a bridge can pass
/// them on as plain strings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// A valid file this editor does not take (discontinuous fragments,
    /// an edit list with several segments, …), with the reason.
    Unsupported(&'static str),
    /// The bytes are malformed.
    Malformed(&'static str),
    /// A movie header too large to be a phone video's.
    TooLarge,
    /// The caller cancelled the copy.
    Cancelled,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Unsupported(why) => write!(f, "unsupported:{why}"),
            Error::Malformed(why) => write!(f, "malformed video: {why}"),
            Error::TooLarge => write!(f, "too_large"),
            Error::Cancelled => write!(f, "cancelled"),
        }
    }
}

impl std::error::Error for Error {}

pub type Result<T> = std::result::Result<T, Error>;
