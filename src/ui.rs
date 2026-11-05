//! Messages and errors. Every user-facing line starts with a coloured `[virtgpu-container]` tag; errors
//! travel up as `Error` and are printed once, in red, by `main`.

use std::fmt::Display;

pub fn log(msg: impl Display) {
    println!("\x1b[1;34m[virtgpu-container]\x1b[0m {msg}");
}

pub fn warn(msg: impl Display) {
    eprintln!("\x1b[1;33m[virtgpu-container]\x1b[0m {msg}");
}

pub fn print_error(msg: impl Display) {
    eprintln!("\x1b[1;31m[virtgpu-container]\x1b[0m {msg}");
}

/// A failure with a message meant for the user.
#[derive(Debug)]
pub struct Error(pub String);

impl Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

pub type Result<T> = std::result::Result<T, Error>;

/// Attach what was being done to a lower-level error.
pub trait Context<T> {
    fn ctx(self, what: impl Display) -> Result<T>;
}

impl<T, E: Display> Context<T> for std::result::Result<T, E> {
    fn ctx(self, what: impl Display) -> Result<T> {
        self.map_err(|e| Error(format!("{what}: {e}")))
    }
}

impl<T> Context<T> for Option<T> {
    fn ctx(self, what: impl Display) -> Result<T> {
        self.ok_or_else(|| Error(what.to_string()))
    }
}

/// `bail!("...")`: return an `Error` from the current function.
macro_rules! bail {
    ($($arg:tt)*) => {
        return Err($crate::ui::Error(format!($($arg)*)))
    };
}
pub(crate) use bail;

/// Guest-controlled text never reaches the terminal raw: keep tab, newline, CR and printable ASCII.
pub fn sanitize(text: &str) -> String {
    text.chars()
        .filter(|c| matches!(c, '\t' | '\n' | '\r' | ' '..='~'))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_drops_escapes() {
        assert_eq!(sanitize("a\x1b[31mb\tc\u{e9}\n"), "a[31mb\tc\n");
    }
}
