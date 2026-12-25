//! POSIX path helpers for remote paths, which are always "/"-separated.

use super::error::{HopError, Result};

pub fn join(base: &str, name: &str) -> String {
    if base.is_empty() {
        name.to_string()
    } else if base.ends_with('/') {
        format!("{base}{name}")
    } else {
        format!("{base}/{name}")
    }
}

pub fn parent(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rfind('/') {
        Some(0) | None => "/".to_string(),
        Some(i) => trimmed[..i].to_string(),
    }
}

pub fn file_name(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    trimmed.rsplit('/').next().filter(|s| !s.is_empty()).unwrap_or("/").to_string()
}

/// Rejects names that could escape the target folder or inject protocol commands.
/// Applied to every name that comes from a server before it touches the local disk.
pub fn validate_name(name: &str) -> Result<()> {
    if name.is_empty()
        || name == "."
        || name == ".."
        || name.contains('/')
        || name.contains('\\')
        || name.contains(['\r', '\n', '\0'])
    {
        return Err(HopError::InvalidName { name: name.to_string() });
    }
    Ok(())
}

/// Refuses to move something to where it is, or into itself.
pub fn check_move(from: &str, to: &str) -> Result<()> {
    let from = from.trim_end_matches('/');
    if to.trim_end_matches('/') == from {
        return Err(HopError::local(format!("“{}” is already there.", file_name(from))));
    }
    if to.starts_with(&format!("{from}/")) {
        return Err(HopError::local(format!("“{}” can't be moved into itself.", file_name(from))));
    }
    Ok(())
}

/// The error when a place is taken. Nothing is ever moved over something else.
pub fn taken(to: &str) -> HopError {
    HopError::remote(format!("“{}” already has something called “{}”.", file_name(&parent(to)), file_name(to)))
}

/// FTP sends paths inside text commands, so line breaks would inject commands.
pub fn validate_ftp_path(path: &str) -> Result<()> {
    if path.contains(['\r', '\n', '\0']) {
        return Err(HopError::InvalidName { name: path.to_string() });
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn joins_and_splits() {
        assert_eq!(join("/", "a"), "/a");
        assert_eq!(join("/a", "b"), "/a/b");
        assert_eq!(join("/a/", "b"), "/a/b");
        assert_eq!(parent("/a/b"), "/a");
        assert_eq!(parent("/a"), "/");
        assert_eq!(parent("/"), "/");
        assert_eq!(parent("/a/b/"), "/a");
        assert_eq!(file_name("/a/b"), "b");
        assert_eq!(file_name("/a/b/"), "b");
    }

    #[test]
    fn nothing_moves_into_itself() {
        for to in ["/a/b", "/a/b/", "/a/b/c", "/a/b/c/d"] {
            assert!(check_move("/a/b", to).is_err(), "{to}");
        }
        for to in ["/a/bc", "/b", "/a/c/b"] {
            assert!(check_move("/a/b", to).is_ok(), "{to}");
        }
    }

    #[test]
    fn rejects_dangerous_names() {
        for bad in ["", ".", "..", "a/b", "a\\b", "x\r\nDELE y", "nul\0"] {
            assert!(validate_name(bad).is_err(), "{bad:?}");
        }
        assert!(validate_name("ok name.txt").is_ok());
    }
}
