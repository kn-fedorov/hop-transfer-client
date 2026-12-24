//! One `FileSystem` for each kind of server, and one for this computer.

mod http;
pub mod ftp;
pub mod local;
pub mod s3;
pub mod sftp;
mod sftp_proto;
pub mod webdav;
mod xml;
