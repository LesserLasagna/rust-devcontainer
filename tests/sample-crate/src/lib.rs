//! A tiny strict crate that proves the gate passes.
//!
//! ```
//! assert_eq!(sample_crate::checked_add(2, 3), Some(5));
//! ```

use std::num::ParseIntError;

/// Adds two numbers, returning `None` when the sum overflows.
///
/// ```
/// assert_eq!(sample_crate::checked_add(u32::MAX, 1), None);
/// ```
#[must_use]
pub const fn checked_add(a: u32, b: u32) -> Option<u32> {
    a.checked_add(b)
}

/// Parses a decimal TCP port, ignoring surrounding whitespace.
///
/// # Errors
///
/// Returns the parse error when `text` is not a number from 0 to 65535.
pub fn parse_port(text: &str) -> Result<u16, ParseIntError> {
    text.trim().parse()
}

#[cfg(test)]
mod tests {
    use super::{checked_add, parse_port};

    #[test]
    fn adds_and_reports_overflow() {
        assert_eq!(checked_add(2, 3), Some(5));
        assert_eq!(checked_add(u32::MAX, 1), None);
    }

    #[test]
    fn parses_ports_and_rejects_garbage() {
        assert_eq!(parse_port(" 8080 ").unwrap(), 8080);
        assert!(parse_port("not a port").is_err());
        assert!(parse_port("70000").is_err());
    }
}
