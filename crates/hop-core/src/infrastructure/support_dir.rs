//! The folder Hop keeps its own files in.

use std::io::Write;
use std::path::{Path, PathBuf};

/// ~/Library/Application Support/Hop on macOS, %APPDATA%\Hop on Windows,
/// ~/.local/share/Hop on Linux. `HOP_HOME` overrides it (tests, portable installs).
pub fn support_dir() -> PathBuf {
    if let Some(custom) = std::env::var_os("HOP_HOME") {
        return PathBuf::from(custom);
    }
    dirs::data_dir()
        .or_else(|| dirs::home_dir().map(|h| h.join(".hop")))
        .unwrap_or_else(std::env::temp_dir)
        .join("Hop")
}

/// Creates a folder only its owner can open. One that is there already is left as it
/// is, except Hop's own, which is closed to others again if something opened it.
pub fn ensure_private(dir: &Path) {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
        builder.mode(0o700);
        let open = std::fs::symlink_metadata(dir).is_ok_and(|m| m.is_dir() && m.permissions().mode() & 0o077 != 0);
        if open && dir.file_name().is_some_and(|n| n == "Hop") {
            let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
        }
    }
    let _ = builder.create(dir);
}

/// Replaces a file in one step, so a crash never leaves half of it. Only the owner
/// can read it, from the first byte on.
pub fn write_private(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let tmp = path.with_file_name(format!(".{name}.{:016x}.tmp", rand::random::<u64>()));
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let written = options.open(&tmp).and_then(|mut f| {
        f.write_all(bytes)?;
        f.sync_all()
    });
    let result = written.and_then(|()| std::fs::rename(&tmp, path));
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn only_the_owner_gets_in() {
        let dir = tempfile::tempdir().unwrap();
        let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
        let ours = dir.path().join("a/Hop");
        ensure_private(&ours);
        assert_eq!(mode(&ours), 0o700);
        std::fs::set_permissions(&ours, std::fs::Permissions::from_mode(0o755)).unwrap();
        ensure_private(&ours);
        assert_eq!(mode(&ours), 0o700, "closed again");

        let file = ours.join("f");
        std::fs::write(&file, "old").unwrap();
        write_private(&file, b"new").unwrap();
        assert_eq!((std::fs::read(&file).unwrap(), mode(&file)), (b"new".to_vec(), 0o600));
        assert!(write_private(&ours.join("no/f"), b"x").is_err());
        assert_eq!(std::fs::read_dir(&ours).unwrap().count(), 1, "nothing left over");
    }
}
