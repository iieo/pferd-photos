use std::{path::PathBuf, sync::Arc, time::Duration};

use bytes::Bytes;
use futures_util::{StreamExt, TryStreamExt, stream::BoxStream};
use object_store::{
    ClientOptions, GetOptions, GetRange, MultipartUpload, ObjectMeta, ObjectStore, ObjectStoreExt,
    PutPayload, aws::AmazonS3Builder, local::LocalFileSystem, path::Path, prefix::PrefixStore,
};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use tokio::sync::{OwnedRwLockReadGuard, RwLock};

use crate::{
    account::StorageRecord,
    config::StorageConfig,
    error::{Error, Result},
    types::{BlobKind, Bytes32, Id, MINUTE, SealedKey, SealedMetadata, SealedRecord},
};

pub const PARALLEL: usize = 16;
pub const PART_SIZE: i64 = 8 << 20;
/// The largest object S3 copies in one request.
const MAX_COPY: i64 = 5 << 30;
/// For one request to S3, which carries at most one part or copies one object.
const SLOWEST_WRITE: Duration = Duration::from_secs(30 * 60);
/// Names like `data#1` are writes that have not ended. After this time they never will.
const UNFINISHED: Duration = Duration::from_secs(2 * 24 * 3600);

/// Everything below `accounts/` can be read back by `server recover`. Folder writes go to a
/// temporary file that is then renamed, S3 writes are atomic anyway.
#[derive(Clone)]
pub struct Store {
    inner: Arc<dyn ObjectStore>,
    /// The same place. For S3 with more patience, because its time limit for reads would also
    /// end a write over a slow line or a long copy.
    writer: Arc<dyn ObjectStore>,
    copy_limit: i64,
    /// Only for a folder: its root, and who may create or remove directories in it. A write
    /// that creates its directories fails if one of them is removed at the same moment.
    folder: Option<(PathBuf, Arc<RwLock<()>>)>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct AccountFile {
    pub v: u8,
    pub storage_record: StorageRecord,
    pub created_at: i64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredBlob {
    pub kind: BlobKind,
    pub blob_id: Id,
    pub size: i64,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct FileFile {
    pub v: u8,
    pub id: Id,
    pub revision: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_id: Option<Bytes32>,
    pub sealed_key: SealedKey,
    pub sealed_metadata: SealedMetadata,
    pub blobs: Vec<StoredBlob>,
    pub created_at: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub trashed_at: Option<i64>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct StoredMember {
    pub account_id: Id,
    pub role: String,
    pub shared_key: SealedKey,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct AlbumFile {
    pub v: u8,
    pub id: Id,
    pub revision: i64,
    /// Selects the key in each entry. Writing this file is what completes a key change.
    pub key_id: Id,
    pub key_revision: i64,
    pub sealed_key: SealedKey,
    pub sealed_metadata: SealedMetadata,
    pub members: Vec<StoredMember>,
    pub created_at: i64,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct EntryKey {
    pub key_id: Id,
    pub sealed_file_key: SealedKey,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct EntryFile {
    pub v: u8,
    pub file_id: Id,
    pub added_at: i64,
    /// Newest first. The last one was valid when this was written.
    pub keys: Vec<EntryKey>,
}

impl EntryFile {
    /// The key that matches the album. An entry that a key change left out, because its file
    /// was in someone's trash, still has an older one, which the album metadata can open.
    pub fn current_key(self, album_key: Id) -> Option<SealedKey> {
        let mut keys = self.keys;
        let index = keys
            .iter()
            .position(|key| key.key_id == album_key)
            .or_else(|| keys.len().checked_sub(1))?;
        Some(keys.swap_remove(index).sealed_file_key)
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub struct RecordFile {
    pub v: u8,
    pub id: Id,
    pub author_id: Id,
    pub revision: i64,
    pub sealed: SealedRecord,
}

// Only typed IDs become part of a path, so no input can leave the storage folder.
pub fn account_dir(account: Id) -> String {
    format!("accounts/{account}")
}

pub fn account_path(account: Id) -> String {
    format!("accounts/{account}/account.json")
}

pub fn file_dir(owner: Id, file: Id) -> String {
    format!("accounts/{owner}/files/{file}")
}

pub fn file_path(owner: Id, file: Id) -> String {
    format!("accounts/{owner}/files/{file}/file.json")
}

pub fn blob_path(owner: Id, file: Id, kind: BlobKind, blob: Id) -> String {
    format!("accounts/{owner}/files/{file}/{}-{blob}", kind.name())
}

pub fn album_dir(owner: Id, album: Id) -> String {
    format!("accounts/{owner}/albums/{album}")
}

pub fn album_path(owner: Id, album: Id) -> String {
    format!("accounts/{owner}/albums/{album}/album.json")
}

pub fn entry_path(owner: Id, album: Id, file: Id) -> String {
    format!("accounts/{owner}/albums/{album}/entries/{file}.json")
}

pub fn album_record_path(owner: Id, album: Id, record: Id) -> String {
    format!("accounts/{owner}/albums/{album}/records/{record}.json")
}

pub fn record_path(owner: Id, record: Id) -> String {
    format!("accounts/{owner}/records/{record}.json")
}

pub fn upload_dir(account: Id, upload: Id) -> String {
    format!("uploads/{account}/{upload}")
}

pub fn part_path(account: Id, upload: Id, n: i32) -> String {
    format!("uploads/{account}/{upload}/{n}")
}

pub fn upload_path(account: Id, upload: Id) -> String {
    format!("uploads/{account}/{upload}/data")
}

pub fn part_count(size: i64) -> i32 {
    i32::try_from(size.div_euclid(PART_SIZE) + i64::from(size % PART_SIZE != 0)).unwrap_or(i32::MAX)
}

impl Store {
    pub fn open(config: &StorageConfig) -> Result<Self> {
        match config {
            StorageConfig::Folder { path, fsync } => {
                std::fs::create_dir_all(path).map_err(|error| {
                    Error::internal(format!("cannot create {}: {error}", path.display()))
                })?;
                let inner = LocalFileSystem::new_with_prefix(path)?.with_fsync(*fsync);
                let inner = Arc::new(inner);
                Ok(Self {
                    writer: inner.clone(),
                    inner,
                    copy_limit: i64::MAX,
                    folder: Some((path.clone(), Arc::default())),
                })
            }
            StorageConfig::S3 {
                bucket,
                prefix,
                endpoint,
                region,
                access_key,
                secret_key,
                virtual_hosted,
            } => {
                let mut builder = AmazonS3Builder::new()
                    .with_bucket_name(bucket)
                    .with_region(region)
                    .with_access_key_id(access_key)
                    .with_secret_access_key(secret_key)
                    .with_virtual_hosted_style_request(*virtual_hosted);
                if let Some(endpoint) = endpoint {
                    builder = builder.with_endpoint(endpoint.trim_end_matches('/'));
                }
                let allow_http = endpoint
                    .as_ref()
                    .is_some_and(|endpoint| endpoint.starts_with("http://"));
                let build = |options: ClientOptions| -> Result<Arc<dyn ObjectStore>> {
                    let options = options.with_allow_http(allow_http);
                    let store = builder.clone().with_client_options(options).build()?;
                    Ok(if prefix.is_empty() {
                        Arc::new(store)
                    } else {
                        Arc::new(PrefixStore::new(store, prefix.as_str()))
                    })
                };
                // Not by the total time, because a slow device may read for many minutes.
                let reads = ClientOptions::new()
                    .with_timeout_disabled()
                    .with_read_timeout(Duration::from_secs(60));
                Ok(Self {
                    inner: build(reads)?,
                    writer: build(ClientOptions::new().with_timeout(SLOWEST_WRITE))?,
                    copy_limit: MAX_COPY,
                    folder: None,
                })
            }
        }
    }

    async fn keep_directories(&self) -> Option<OwnedRwLockReadGuard<()>> {
        match &self.folder {
            Some((_, lock)) => Some(lock.clone().read_owned().await),
            None => None,
        }
    }

    pub async fn put(&self, path: &str, bytes: Bytes) -> Result<()> {
        let (store, path) = (self.clone(), Path::from(path));
        // A task of its own, because the write goes on even if nobody waits for it any more.
        tokio::spawn(async move {
            let _guard = store.keep_directories().await;
            store.writer.put(&path, PutPayload::from(bytes)).await
        })
        .await
        .map_err(Error::internal)??;
        Ok(())
    }

    /// Removes empty directories, `dir` included, and what interrupted writes have left. Only a
    /// folder has any.
    pub async fn prune(&self, dir: &str) -> Result<()> {
        // `list` does not show these.
        fn is_unfinished(name: &std::ffi::OsStr) -> bool {
            name.to_str()
                .and_then(|name| name.rsplit_once('#'))
                .is_some_and(|(_, n)| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
        }
        fn empty_out(dir: &std::path::Path, lock: &RwLock<()>) -> std::io::Result<()> {
            for entry in std::fs::read_dir(dir)? {
                let entry = entry?;
                if entry.file_type()?.is_dir() {
                    empty_out(&entry.path(), lock)?;
                } else if is_unfinished(&entry.file_name())
                    && entry.metadata()?.modified()?.elapsed().unwrap_or_default() > UNFINISHED
                {
                    std::fs::remove_file(entry.path())?;
                }
            }
            if std::fs::read_dir(dir)?.next().is_none() {
                let _guard = lock.blocking_write();
                match std::fs::remove_dir(dir) {
                    Err(error) if error.kind() != std::io::ErrorKind::DirectoryNotEmpty => {
                        return Err(error);
                    }
                    _ => {}
                }
            }
            Ok(())
        }
        let Some((root, lock)) = self.folder.clone() else {
            return Ok(());
        };
        let dir = root.join(dir);
        tokio::task::spawn_blocking(move || match empty_out(&dir, &lock) {
            // Another clean-up was faster. The next one finds what is left.
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            result => result,
        })
        .await
        .map_err(Error::internal)?
        .map_err(Error::internal)
    }

    pub async fn put_json<T: Serialize + Sync>(&self, path: &str, value: &T) -> Result<()> {
        let bytes = serde_json::to_vec(value).map_err(Error::internal)?;
        self.put(path, bytes.into()).await
    }

    pub async fn put_all<T: Serialize + Sync>(&self, items: &[(String, T)]) -> Result<()> {
        let mut writes = Vec::with_capacity(items.len());
        for (path, value) in items {
            let bytes = serde_json::to_vec(value).map_err(Error::internal)?;
            writes.push((self.clone(), path.clone(), bytes));
        }
        futures_util::stream::iter(writes)
            .map(|(store, path, bytes)| async move { store.put(&path, bytes.into()).await })
            .buffer_unordered(PARALLEL)
            .try_collect()
            .await
    }

    pub async fn get(&self, path: &str) -> Result<Option<Bytes>> {
        match self.inner.get(&Path::from(path)).await {
            Ok(found) => Ok(Some(found.bytes().await?)),
            Err(object_store::Error::NotFound { .. }) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    pub async fn get_json<T: DeserializeOwned>(&self, path: &str) -> Result<Option<T>> {
        self.get(path)
            .await?
            .map(|bytes| {
                serde_json::from_slice(&bytes)
                    .map_err(|_| Error::internal(format!("{path} is damaged")))
            })
            .transpose()
    }

    pub async fn read(
        &self,
        path: &str,
        range: Option<std::ops::Range<u64>>,
    ) -> Result<BoxStream<'static, object_store::Result<Bytes>>> {
        let options = GetOptions {
            range: range.map(GetRange::Bounded),
            ..GetOptions::default()
        };
        match self.inner.get_opts(&Path::from(path), options).await {
            Ok(found) => Ok(found.into_stream()),
            Err(object_store::Error::NotFound { .. }) => Err(Error::NotFound),
            Err(error) => Err(error.into()),
        }
    }

    pub async fn modified(&self, path: &str) -> Result<Option<i64>> {
        match self.inner.head(&Path::from(path)).await {
            Ok(meta) => Ok(Some(meta.last_modified.timestamp_millis())),
            Err(object_store::Error::NotFound { .. }) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    /// How far the times of this storage and of the server may be apart, in milliseconds.
    pub const fn clock_difference(&self) -> i64 {
        if self.folder.is_some() {
            2000
        } else {
            5 * MINUTE
        }
    }

    /// Deleting something that is already gone is a success. Below `accounts/` use
    /// `mirror::delete`.
    pub async fn delete(&self, path: &str) -> Result<()> {
        match self.inner.delete(&Path::from(path)).await {
            Ok(()) | Err(object_store::Error::NotFound { .. }) => Ok(()),
            Err(error) => Err(error.into()),
        }
    }

    pub async fn delete_all(&self, paths: &[String]) -> Result<()> {
        let paths: Vec<(Self, String)> = paths
            .iter()
            .map(|path| (self.clone(), path.clone()))
            .collect();
        futures_util::stream::iter(paths)
            .map(|(store, path)| async move { store.delete(&path).await })
            .buffer_unordered(PARALLEL)
            .try_collect()
            .await
    }

    pub async fn delete_dir(&self, dir: &str) -> Result<()> {
        let paths: Vec<String> = self
            .list(dir)
            .map_ok(|meta| meta.location.to_string())
            .try_collect()
            .await?;
        self.delete_all(&paths).await
    }

    pub fn list(&self, dir: &str) -> BoxStream<'static, Result<ObjectMeta>> {
        let prefix = (!dir.is_empty()).then(|| Path::from(dir));
        self.inner
            .list(prefix.as_ref())
            .map_err(Error::from)
            .boxed()
    }

    pub async fn has_accounts(&self) -> Result<bool> {
        Ok(self.list("accounts").try_next().await?.is_some())
    }

    pub async fn list_dirs(&self, dir: &str) -> Result<Vec<String>> {
        let listing = self
            .inner
            .list_with_delimiter(Some(&Path::from(dir)))
            .await?;
        Ok(listing
            .common_prefixes
            .iter()
            .filter_map(|path| path.filename().map(str::to_owned))
            .collect())
    }

    pub async fn check(&self) -> Result<()> {
        self.inner.list_with_delimiter(None).await?;
        Ok(())
    }

    /// A copy in a folder is a second name for the same file, with its old time. `repair`
    /// would take it for something that was there before.
    async fn touch(&self, path: &str) {
        let Some((root, _)) = &self.folder else {
            return;
        };
        let file = root.join(path);
        let touched = tokio::task::spawn_blocking(move || {
            std::fs::File::open(file)?.set_modified(std::time::SystemTime::now())
        });
        match touched.await.map_err(std::io::Error::other).flatten() {
            // The copy itself reports this.
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => tracing::warn!(%error, "cannot set the time of a file in storage"),
            Ok(()) => {}
        }
    }

    pub async fn copy(&self, from: &str, to: &str, size: i64) -> Result<()> {
        if size <= self.copy_limit {
            self.touch(from).await;
            let (store, from, to) = (self.clone(), Path::from(from), Path::from(to));
            tokio::spawn(async move {
                let _guard = store.keep_directories().await;
                store.writer.copy(&from, &to).await
            })
            .await
            .map_err(Error::internal)??;
            return Ok(());
        }
        self.write_stream(to, self.read(from, None).await?).await
    }

    /// Joins the uploaded parts into one object.
    pub async fn join(&self, account: Id, upload: Id, size: i64) -> Result<()> {
        let target = upload_path(account, upload);
        let parts = part_count(size);
        if parts == 1 {
            return self
                .copy(&part_path(account, upload, 0), &target, size)
                .await;
        }
        let store = self.clone();
        let stream = futures_util::stream::iter(0..parts)
            .then(move |n| {
                let store = store.clone();
                async move {
                    let path = Path::from(part_path(account, upload, n));
                    store.inner.get(&path).await?.bytes().await
                }
            })
            .boxed();
        self.write_stream(&target, stream).await
    }

    pub async fn write_stream(
        &self,
        path: &str,
        mut stream: BoxStream<'static, object_store::Result<Bytes>>,
    ) -> Result<()> {
        // Its temporary file keeps the directory from being removed later on.
        let guard = self.keep_directories().await;
        let mut upload = self.writer.put_multipart(&Path::from(path)).await?;
        drop(guard);
        let result = async {
            let part_size = usize::try_from(PART_SIZE).map_err(Error::internal)?;
            let mut buffer = Vec::with_capacity(part_size);
            while let Some(mut chunk) = stream.try_next().await? {
                while !chunk.is_empty() {
                    let take = chunk.len().min(part_size - buffer.len());
                    buffer.extend_from_slice(&chunk.split_to(take));
                    if buffer.len() == part_size {
                        let full = std::mem::replace(&mut buffer, Vec::with_capacity(part_size));
                        upload.put_part(full.into()).await?;
                    }
                }
            }
            if !buffer.is_empty() {
                upload.put_part(buffer.into()).await?;
            }
            upload.complete().await?;
            Ok(())
        }
        .await;
        if result.is_err()
            && let Err(error) = upload.abort().await
        {
            tracing::warn!(%error, "could not clean up an interrupted write");
        }
        result
    }
}
