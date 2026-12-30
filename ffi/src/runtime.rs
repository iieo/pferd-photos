//! Runs everything on threads of its own, whichever thread the app calls from.

use std::{
    pin::Pin,
    sync::{Arc, OnceLock},
    task::{Context, Poll},
};

use photo_client::{ClientError, Progress, Result};
use tokio::{runtime::Runtime, task::JoinHandle};

fn runtime() -> Result<&'static Runtime> {
    static RUNTIME: OnceLock<Option<Runtime>> = OnceLock::new();
    RUNTIME
        .get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(4)
                .thread_name("photos")
                .enable_all()
                .build()
                .ok()
        })
        .as_ref()
        .ok_or_else(stopped)
}

fn stopped() -> ClientError {
    ClientError::File {
        detail: "background work stopped".to_owned(),
    }
}

/// Cancelling the call in the app also ends the work.
struct Task<T>(JoinHandle<T>);

impl<T> Drop for Task<T> {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl<T> Future for Task<Result<T>> {
    type Output = Result<T>;

    fn poll(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        Pin::new(&mut self.0)
            .poll(context)
            .map(|joined| joined.unwrap_or_else(|_| Err(stopped())))
    }
}

pub async fn run<T: Send + 'static>(
    work: impl Future<Output = Result<T>> + Send + 'static,
) -> Result<T> {
    Task(runtime()?.spawn(work)).await
}

/// For the database and files, which would block a thread of the runtime.
pub async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T> + Send + 'static,
) -> Result<T> {
    Task(runtime()?.spawn_blocking(work)).await
}

/// Called from a background thread, several times per second.
#[uniffi::export(with_foreign)]
pub trait ProgressListener: Send + Sync {
    fn on_progress(&self, done_bytes: u64, total_bytes: u64);
}

struct Adapter(Arc<dyn ProgressListener>);

impl Progress for Adapter {
    fn on_progress(&self, done_bytes: u64, total_bytes: u64) {
        self.0.on_progress(done_bytes, total_bytes);
    }
}

pub fn progress(listener: Option<Arc<dyn ProgressListener>>) -> Option<Arc<dyn Progress>> {
    listener.map(|listener| Arc::new(Adapter(listener)) as Arc<dyn Progress>)
}
