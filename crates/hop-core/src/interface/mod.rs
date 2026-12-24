//! Ways in. `ffi` is what front ends call; `composition` is the one place
//! that picks which adapter sits behind each port.

mod composition;
pub mod ffi;
