//! The Tokio runtime all of Hop's work runs on. The library owns it, so
//! front ends never need a Rust runtime of their own.

use std::future::Future;
use std::sync::LazyLock;

use crate::domain::error::{HopError, Result};

static RUNTIME: LazyLock<tokio::runtime::Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .thread_name("hop-io")
        .enable_all()
        .build()
        .expect("failed to start the I/O runtime")
});

pub fn handle() -> tokio::runtime::Handle {
    RUNTIME.handle().clone()
}

/// Runs a future on Hop's runtime and awaits it from any executor.
pub async fn on_runtime<F, T>(f: F) -> Result<T>
where
    F: Future<Output = Result<T>> + Send + 'static,
    T: Send + 'static,
{
    RUNTIME.spawn(f).await.map_err(|e| HopError::local(format!("internal error: {e}")))?
}
