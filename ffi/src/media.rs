use std::sync::Arc;

use photo_client::*;

use crate::runtime::run;

/// A fixed view of the library. It is in memory, so all methods return at once. Open a new
/// one when `sync` reports a change.
#[derive(uniffi::Object)]
pub struct PhotoTimeline(pub(crate) Timeline);

#[uniffi::export]
impl PhotoTimeline {
    pub fn count(&self) -> u32 {
        self.0.count()
    }

    pub fn items(&self, offset: u32, limit: u32) -> Vec<TimelineItem> {
        self.0.items(offset, limit)
    }

    pub fn position(&self, file_id: String) -> Option<u32> {
        self.0.position(&file_id)
    }

    /// Groups by the local date where the photo was taken. Without a known offset it is
    /// `device_offset_min`.
    pub fn sections(&self, by: SectionBy, device_offset_min: i32) -> Vec<TimelineSection> {
        self.0.sections(by, device_offset_min)
    }
}

/// Random access to a decrypted file, for a resource loader or a data source of the
/// system's player. Several reads may run at the same time.
#[derive(uniffi::Object)]
pub struct PhotoReader(Arc<MediaReader>);

impl PhotoReader {
    pub(crate) fn new(reader: MediaReader) -> Arc<Self> {
        Arc::new(Self(Arc::new(reader)))
    }
}

#[uniffi::export]
impl PhotoReader {
    pub fn size(&self) -> u64 {
        self.0.size()
    }

    pub fn mime(&self) -> String {
        self.0.mime()
    }

    /// Up to `length` bytes from `offset`, less only at the end of the file. An empty answer
    /// means that `offset` is at or behind the end.
    pub async fn read(&self, offset: u64, length: u64) -> Result<Vec<u8>> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.read(offset, length).await }).await
    }

    /// Ends all running reads at once, and every later one, with `Network`. For a player that
    /// was closed.
    pub fn cancel(&self) {
        self.0.cancel()
    }
}
