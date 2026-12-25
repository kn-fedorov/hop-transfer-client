//! The one error type every layer speaks.

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum HopError {
    #[error("{message}")]
    Connection { message: String },

    /// The server is there but can't do it right now; the same request may work in a moment.
    #[error("{message}")]
    Busy { message: String },

    /// The disk (here or on the server) is full.
    #[error("{message}")]
    NoSpace { message: String },

    #[error("Authentication failed: {message}")]
    Authentication { message: String },

    #[error("The host key for {host} ({fingerprint}) was not trusted.")]
    HostKeyRejected { host: String, fingerprint: String },

    #[error("WARNING: the host key for {host} has changed (now {fingerprint}). Someone may be intercepting the connection, so Hop refused to connect. If the change is expected, remove line {line} from {file}.")]
    HostKeyChanged { host: String, fingerprint: String, file: String, line: u64 },

    #[error("{message}")]
    Remote { message: String },

    #[error("{message}")]
    Local { message: String },

    /// Who may open a file can't be carried over to its copy, so the user has to decide.
    #[error("{message}")]
    Access { message: String },

    #[error("“{name}” is not a valid file name.")]
    InvalidName { name: String },

    #[error("Cancelled.")]
    Cancelled,
}

pub type Result<T> = std::result::Result<T, HopError>;

impl HopError {
    pub fn connection(m: impl ToString) -> Self { HopError::Connection { message: m.to_string() } }
    pub fn busy(m: impl ToString) -> Self { HopError::Busy { message: m.to_string() } }
    pub fn no_space(m: impl ToString) -> Self { HopError::NoSpace { message: m.to_string() } }
    pub fn auth(m: impl ToString) -> Self { HopError::Authentication { message: m.to_string() } }
    pub fn remote(m: impl ToString) -> Self { HopError::Remote { message: m.to_string() } }
    pub fn access(m: impl ToString) -> Self { HopError::Access { message: m.to_string() } }
    pub fn local(m: impl ToString) -> Self { HopError::Local { message: m.to_string() } }

    /// Errors after which the connection should be thrown away rather than reused.
    pub fn is_connection_lost(&self) -> bool {
        matches!(self, HopError::Connection { .. })
    }

    /// Errors that may pass by themselves, so a transfer tries again.
    pub fn may_pass(&self) -> bool {
        matches!(self, HopError::Connection { .. } | HopError::Busy { .. })
    }

    /// Errors about one file. The rest of a folder can still be copied.
    pub fn is_about_one_file(&self) -> bool {
        matches!(self, HopError::Remote { .. } | HopError::Local { .. } | HopError::InvalidName { .. })
    }
}

impl From<std::io::Error> for HopError {
    fn from(e: std::io::Error) -> Self {
        use std::io::ErrorKind::*;
        match e.kind() {
            StorageFull | QuotaExceeded => HopError::no_space("There is no space left on this computer's disk."),
            PermissionDenied => HopError::local("This computer doesn't allow access to the file or folder."),
            ReadOnlyFilesystem => HopError::local("The disk on this computer is read-only."),
            NotFound => HopError::local("The file or folder is no longer on this computer."),
            _ => HopError::local(e),
        }
    }
}
