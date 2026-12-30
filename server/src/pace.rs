//! How slow a connection may be. Slow is fine, standing still or dripping on purpose is not.
use std::time::Duration;

use axum::body::{Body, BodyDataStream};
use bytes::Bytes;
use futures_util::{StreamExt, stream, stream::BoxStream};
use tokio::time::{Instant, timeout_at};

/// Bytes per second on average, about 33 kbit/s. A part of 8 MiB may take 35 minutes.
const SLOWEST: u64 = 4 << 10;

#[derive(Debug, thiserror::Error)]
#[error("the request stalled")]
pub struct Stalled;

pub struct Incoming {
    chunks: BodyDataStream,
    idle: Duration,
    start: Instant,
    received: u64,
}

impl Incoming {
    /// Fails after `idle` without new bytes. After the first `idle` the average counts as well.
    pub fn new(body: Body, idle: Duration) -> Self {
        Self {
            chunks: body.into_data_stream(),
            idle,
            start: Instant::now(),
            received: 0,
        }
    }

    pub async fn next(&mut self) -> Result<Option<Result<Bytes, axum::Error>>, Stalled> {
        let average = self.start + self.idle + Duration::from_secs(self.received / SLOWEST);
        let deadline = average.min(Instant::now() + self.idle);
        let chunk = timeout_at(deadline, self.chunks.next())
            .await
            .map_err(|_| Stalled)?;
        if let Some(Ok(bytes)) = &chunk {
            self.received += u64::try_from(bytes.len()).unwrap_or_default();
        }
        Ok(chunk)
    }

    pub fn into_body(self) -> Body {
        Body::from_stream(stream::unfold(self, |mut incoming| async move {
            let chunk = match incoming.next().await {
                Ok(chunk) => chunk?.map_err(|error| error.into_inner()),
                Err(stalled) => Err(stalled.into()),
            };
            Some((chunk, incoming))
        }))
    }
}

/// Lets go of the file or the connection to S3 when nobody has read on for `idle`, or when the
/// average is too low. The answer then ends early and the client asks for the rest. `places` are
/// given back at the end.
pub fn outgoing(
    mut stream: BoxStream<'static, object_store::Result<Bytes>>,
    idle: Duration,
    places: impl Send + 'static,
) -> Body {
    let (sender, receiver) = tokio::sync::mpsc::channel(16);
    tokio::spawn(async move {
        let _places = places;
        let start = Instant::now();
        let mut sent = 0;
        while let Some(chunk) = stream.next().await {
            let length = chunk.as_ref().map(Bytes::len).ok();
            let average = start + idle + Duration::from_secs(sent / SLOWEST);
            let deadline = average.min(Instant::now() + idle);
            let taken = timeout_at(deadline, sender.send(chunk)).await;
            let (Some(length), Ok(Ok(()))) = (length, taken) else {
                break;
            };
            sent += u64::try_from(length).unwrap_or_default();
        }
    });
    Body::from_stream(stream::unfold(receiver, |mut receiver| async move {
        let chunk = receiver.recv().await?;
        Some((chunk, receiver))
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn a_reader_may_be_slow_but_not_gone() {
        const IDLE: Duration = Duration::from_secs(60);
        let body = |size: usize| {
            let chunk = Bytes::from(vec![0; size]);
            let chunks = (0..100).map(move |_| Ok(chunk.clone()));
            outgoing(stream::iter(chunks).boxed(), IDLE, ()).into_data_stream()
        };
        let mut slow = body(256 << 10);
        let mut received = 0;
        while let Some(chunk) = slow.next().await {
            received += chunk.unwrap().len();
            tokio::time::sleep(IDLE / 2).await;
        }
        assert_eq!(received, 100 * (256 << 10));
        let mut dripping = body(4);
        let mut received = 0;
        while dripping.next().await.is_some() {
            received += 1;
            tokio::time::sleep(IDLE / 2).await;
        }
        assert!(received < 30, "{received}");
        let mut gone = body(256 << 10);
        assert!(gone.next().await.is_some());
        tokio::time::sleep(IDLE * 2).await;
        assert!(gone.count().await < 99);
    }
}
