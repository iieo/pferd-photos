use std::sync::Arc;

use photo_client::*;

use crate::{
    PhotoReader, PhotoTimeline, ProgressListener,
    runtime::{blocking, progress, run},
};

/// A signed-in account. Keep one object for the whole app. Everything but the first few
/// getters runs in the background and never blocks the calling thread.
#[derive(uniffi::Object)]
pub struct PhotoSession(Arc<Session>);

impl PhotoSession {
    pub(crate) fn new(session: Session) -> Arc<Self> {
        Arc::new(Self(Arc::new(session)))
    }
}

#[uniffi::export]
impl PhotoSession {
    /// Opens the session that `keychain_secret` returned before. Works offline.
    #[uniffi::constructor]
    pub async fn resume(config: ClientConfig, keychain_secret: Vec<u8>) -> Result<Arc<Self>> {
        blocking(move || Session::resume(&config, keychain_secret).map(Self::new)).await
    }

    pub async fn account(&self) -> Result<AccountInfo> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.account().await }).await
    }

    /// Needs a confirmed session. `false` also ends the link, and signing in that way fails with
    /// `Unauthorized` until it is allowed again.
    pub async fn set_sso_allowed(&self, is_allowed: bool) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.set_sso_allowed(is_allowed).await }).await
    }

    pub async fn devices(&self) -> Result<Vec<DeviceSession>> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.devices().await }).await
    }

    pub async fn sign_out_device(&self, id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.sign_out_device(&id).await }).await
    }

    /// Removes everything from this device, also when the server cannot be reached. Returns
    /// whether the server knows about it. Only for someone who wants to leave: when the server
    /// has ended the session, use `close`. Fails with `Closed` and deletes nothing if this
    /// session was closed before, because another one may use the same files now.
    pub async fn sign_out(&self) -> Result<bool> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.sign_out().await }).await
    }

    /// Needed before sensitive changes, valid for 10 minutes. With a passkey the answer is a
    /// request to pass on to `confirm_passkey`.
    pub async fn confirm(&self, password: String) -> Result<Option<PasskeyRequest>> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.confirm(password).await }).await
    }

    pub async fn confirm_passkey(
        &self,
        challenge_id: String,
        credential_json: String,
    ) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.confirm_passkey(&challenge_id, &credential_json).await }).await
    }

    /// Needs a confirmed session. Signs out all other devices.
    pub async fn change_password(&self, new_password: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.change_password(new_password).await }).await
    }

    /// Needs a confirmed session. Returns what WebAuthn calls
    /// `PublicKeyCredentialCreationOptions`, and an id for `finish_adding_passkey`.
    pub async fn start_adding_passkey(&self) -> Result<PasskeyRequest> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.start_adding_passkey().await }).await
    }

    pub async fn finish_adding_passkey(
        &self,
        challenge_id: String,
        name: String,
        credential_json: String,
    ) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .finish_adding_passkey(&challenge_id, &name, &credential_json)
                .await
        })
        .await
    }

    pub async fn remove_passkey(&self, id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.remove_passkey(&id).await }).await
    }

    /// Needs a confirmed session. Deletes the account with all files on the server and
    /// everything on this device. `Unauthorized` can also mean that an earlier attempt has
    /// worked and only its answer got lost.
    pub async fn delete_account(&self) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.delete_account().await }).await
    }

    /// For the keychain of the system and nothing else. Contains the master key.
    pub async fn keychain_secret(&self) -> Result<Vec<u8>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.keychain_secret().map(|value| value.to_vec())).await
    }

    pub fn account_id(&self) -> String {
        self.0.account_id()
    }

    pub fn email(&self) -> String {
        self.0.email()
    }

    pub fn server_url(&self) -> String {
        self.0.server_url()
    }

    /// Whether this device already had data of this account from this server. If not, the
    /// library starts empty, and what the app has noted itself about uploads no longer counts.
    pub fn kept_local_data(&self) -> bool {
        self.0.kept_local_data()
    }

    /// Ends this session on this device and deletes nothing. Call it when the server answers
    /// `Unauthorized`, before signing in again: the same account on the same server then goes
    /// on with the same data and the same queue.
    ///
    /// Running work ends first, some of it with `Network`. Every later call fails with
    /// `Closed`. The server is not told. To delete the data of a closed session, open it again
    /// with `resume` and call `sign_out`.
    pub async fn close(&self) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.close().await }).await
    }

    /// A random id, needed before queueing both halves of a Live Photo.
    pub fn new_id(&self) -> Result<String> {
        self.0.new_id()
    }

    /// Fetches changes, sends local ones and finishes interrupted key changes. The app calls
    /// it after the start, after changes and when `wait_for_changes` reports something.
    pub async fn sync(&self) -> Result<SyncSummary> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.sync().await }).await
    }

    /// After `SyncSummary` has reported missing photos or albums: the server really does not
    /// have them anymore. Those still on this device are backed up again by the next backup.
    pub async fn forget_missing(&self) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.forget_missing().await }).await
    }

    /// Waits up to 30 seconds. `true` means that `sync` will find something.
    pub async fn wait_for_changes(&self) -> Result<bool> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.wait_for_changes().await }).await
    }

    pub async fn file(&self, id: String) -> Result<FileDetails> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.file(&id)).await
    }

    /// For the map. Only own files have a location.
    pub async fn locations(&self) -> Result<Vec<FileLocation>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.locations()).await
    }

    /// Changes one or more own files in the same way.
    pub async fn edit_files(&self, file_ids: Vec<String>, edit: FileEdit) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.edit_files(&file_ids, edit).await }).await
    }

    /// Own files only. The server deletes them after 30 days. The videos of Live Photos go
    /// along with their photos.
    pub async fn trash(&self, file_ids: Vec<String>) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.trash(&file_ids).await }).await
    }

    /// Returns the files that stay in the trash because the same content was uploaded
    /// again in the meantime.
    pub async fn restore_from_trash(&self, file_ids: Vec<String>) -> Result<Vec<String>> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.restore_from_trash(&file_ids).await }).await
    }

    /// Which photos of this device are already in the library.
    pub async fn known_local_ids(&self) -> Result<Vec<String>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.known_local_ids()).await
    }

    pub async fn file_for_local_id(&self, local_id: String) -> Result<Option<String>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.file_for_local_id(&local_id)).await
    }

    /// All photos of this device that are in the library or in the queue, at once. Those whose
    /// original the server has lost are missing, so that they are saved again.
    pub async fn local_files(&self) -> Result<Vec<LocalFile>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.local_files()).await
    }

    /// Photos whose copy on this device can be removed. A name is only in the list if all
    /// files that belong to it are completely on the server: both halves of a Live Photo, all
    /// photos of a burst, and everything with the same name in front of a `#`, see
    /// `UploadRequest::local_id`. What was never queued is only known to the app.
    pub async fn safe_to_remove_local_ids(&self) -> Result<Vec<String>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.safe_to_remove_local_ids()).await
    }

    /// Newest first, except in albums sorted the other way.
    pub async fn timeline(&self, scope: TimelineScope) -> Result<Arc<PhotoTimeline>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.timeline(&scope).map(PhotoTimeline).map(Arc::new)).await
    }

    /// Newest photo first. Albums that cannot be decrypted yet are left out, except those
    /// whose owner's safety code has changed.
    pub async fn albums(&self) -> Result<Vec<AlbumInfo>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.albums()).await
    }

    pub async fn album(&self, id: String) -> Result<AlbumInfo> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.album(&id)).await
    }

    pub async fn create_album(&self, name: String) -> Result<String> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.create_album(&name).await }).await
    }

    pub async fn edit_album(&self, id: String, edit: AlbumEdit) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.edit_album(&id, edit).await }).await
    }

    /// The photos stay in the library.
    pub async fn delete_album(&self, id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.delete_album(&id).await }).await
    }

    /// Own files only. Files that could contain a location do not get into shared albums:
    /// `leave_out_unsafe` skips them, without it nothing is added and the error counts them.
    /// `AlbumFull` if there is no room for all of them. Of more than 500 files the first ones
    /// can be in the album then.
    pub async fn add_to_album(
        &self,
        id: String,
        file_ids: Vec<String>,
        leave_out_unsafe: bool,
    ) -> Result<Added> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.add_to_album(&id, &file_ids, leave_out_unsafe).await }).await
    }

    pub async fn remove_from_album(&self, id: String, file_ids: Vec<String>) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.remove_from_album(&id, &file_ids).await }).await
    }

    /// `account_id` comes from `find_contact`. The album key is encrypted for the identity
    /// this device knows, never for one the server supplies in passing.
    ///
    /// Files that could contain a location are not shared. With `leave_out_unsafe` they leave
    /// the album first, without it the error says how many there are.
    pub async fn invite(
        &self,
        album_id: String,
        account_id: String,
        role: AlbumRole,
        leave_out_unsafe: bool,
    ) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .invite(&album_id, &account_id, role, leave_out_unsafe)
                .await
        })
        .await
    }

    /// Also renews the album key, so that nothing added later can be read by this person.
    /// Fails with `UnexpectedMembers` if the server does not let go of them. They have no
    /// access to anything new in that case either.
    /// `delete_comments` also deletes all comments and likes of this person in the album.
    #[uniffi::method(default(delete_comments = false))]
    pub async fn remove_member(
        &self,
        album_id: String,
        account_id: String,
        delete_comments: bool,
    ) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .remove_member(&album_id, &account_id, delete_comments)
                .await
        })
        .await
    }

    pub async fn leave_album(&self, album_id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.leave_album(&album_id).await }).await
    }

    /// Writes the state this device knows back to a server that only has an older one, for
    /// example after it was restored from a backup. Only for own albums, and only if the
    /// person wants that: everything the server says about the album is replaced and it gets
    /// a new key. Members the server has forgotten are added again, except those whose safety
    /// code has changed. Does nothing if the album is fine.
    ///
    /// `Decrypt` if this device does not have the newer state either. Then another device of
    /// this account has to do it.
    pub async fn restore_album(&self, album_id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.restore_album(&album_id).await }).await
    }

    /// Finds an account by its exact address. The server limits how often this works.
    pub async fn find_contact(&self, email: String) -> Result<Contact> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.find_contact(&email).await }).await
    }

    /// Everyone this device has shared with or found. For comparing safety codes.
    pub async fn contacts(&self) -> Result<Vec<Contact>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.contacts()).await
    }

    pub async fn contact(&self, account_id: String) -> Result<Contact> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.contact(&account_id)).await
    }

    /// Call it only after both people have compared the code. `safety_code` is the one that
    /// was on the screen: if the server has changed the identity since, this fails.
    pub async fn verify_contact(&self, account_id: String, safety_code: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.verify_contact(&account_id, &safety_code)).await
    }

    /// Accepts a changed identity without comparing, for example after the person has
    /// created a new account.
    pub async fn accept_contact(&self, account_id: String, safety_code: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.accept_contact(&account_id, &safety_code)).await
    }

    /// Ends the request of the trusted contact. `AlreadyClaimed` if they have the recovery key
    /// already, then only a new one helps.
    pub async fn reject_trusted_contact(&self) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.reject_trusted_contact().await }).await
    }

    /// Accounts that have named this one.
    pub async fn trusted_accounts(&self) -> Result<Vec<TrustedAccount>> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.trusted_accounts().await }).await
    }

    pub async fn request_trusted_access(&self, account_id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.request_trusted_access(&account_id).await }).await
    }

    /// This account no longer wants to be the trusted contact of someone.
    pub async fn resign_trusted_access(&self, account_id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.resign_trusted_access(&account_id).await }).await
    }

    /// After the waiting period. The words are passed on to the owner, or used with
    /// `Connection::recover` to set a new password.
    pub async fn claim_trusted_access(&self, account_id: String) -> Result<ClaimedAccount> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.claim_trusted_access(&account_id).await }).await
    }

    /// Reads the code from the television's screen or QR code (`https://…/tv#code.number`).
    /// With the QR code the number is compared here, otherwise the person has to do it.
    pub async fn find_television(&self, input: String) -> Result<Television> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.find_television(&input).await }).await
    }

    /// Only own albums. The television can show this album for up to 12 hours. Each one gets a
    /// new album key, so another television with the same album has to be connected again.
    pub async fn show_on_television(&self, television: Television, album_id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.show_on_television(&television, &album_id).await }).await
    }

    pub async fn stop_television(&self, television: Television) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.stop_television(&television).await }).await
    }

    /// Creates a link for an own album. Everything a visitor needs is in its address and,
    /// if set, in the password. For `leave_out_unsafe` see `invite`.
    pub async fn create_link(
        &self,
        album_id: String,
        link: NewLink,
        leave_out_unsafe: bool,
    ) -> Result<SharedLink> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.create_link(&album_id, link, leave_out_unsafe).await }).await
    }

    /// All links of this account, newest first.
    pub async fn links(&self) -> Result<Vec<SharedLink>> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.links().await }).await
    }

    /// Withdraws the link and renews the album key, because everyone who had the link knows
    /// it. If the connection breaks the call fails, the next sync carries on and until then
    /// `links` shows the link as revoked.
    pub async fn delete_link(&self, id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.delete_link(&id).await }).await
    }

    /// Photos from guests that wait for a decision, oldest first.
    pub async fn inbox(&self) -> Result<Vec<InboxFile>> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.inbox().await }).await
    }

    pub async fn open_inbox_media(&self, id: String, kind: MediaKind) -> Result<Arc<PhotoReader>> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .open_inbox_media(&id, kind)
                .await
                .map(PhotoReader::new)
        })
        .await
    }

    /// Puts a guest's photo into the library and the album of the link. Reads the whole
    /// original once, to check it and to recognise duplicates. If it could still contain a
    /// location, it only gets into the library. Returns the file's id, which
    /// is that of the existing copy if there is one.
    pub async fn accept_inbox_file(&self, id: String) -> Result<String> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.accept_inbox_file(&id).await }).await
    }

    pub async fn reject_inbox_file(&self, id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.reject_inbox_file(&id).await }).await
    }

    pub async fn set_favorite(&self, file_ids: Vec<String>, is_favorite: bool) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.set_favorite(&file_ids, is_favorite)).await
    }

    pub async fn set_archived(&self, file_ids: Vec<String>, is_archived: bool) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.set_archived(&file_ids, is_archived)).await
    }

    pub async fn stacks(&self) -> Result<Vec<Stack>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.stacks()).await
    }

    pub async fn create_stack(
        &self,
        file_ids: Vec<String>,
        best_file_id: String,
        source: StackSource,
    ) -> Result<String> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.create_stack(&file_ids, &best_file_id, source)).await
    }

    pub async fn set_best_in_stack(&self, stack_id: String, file_id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.set_best_in_stack(&stack_id, &file_id)).await
    }

    pub async fn remove_from_stack(&self, stack_id: String, file_ids: Vec<String>) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.remove_from_stack(&stack_id, &file_ids)).await
    }

    /// The photos stay, each one on its own again.
    pub async fn dissolve_stack(&self, stack_id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.dissolve_stack(&stack_id)).await
    }

    pub async fn restore_stack(&self, stack_id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.restore_stack(&stack_id)).await
    }

    pub async fn auto_shares(&self) -> Result<Vec<AutoShare>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.auto_shares()).await
    }

    /// Stores the wish. The app adds the photos to the album with `add_to_album`.
    pub async fn set_auto_share(&self, share: AutoShare) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.set_auto_share(&share)).await
    }

    /// Settings that follow the account, not the device.
    pub async fn settings(&self) -> Result<Vec<Setting>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.settings()).await
    }

    pub async fn set_setting(&self, name: String, value_json: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.set_setting(&name, &value_json)).await
    }

    /// Oldest first. Without `file_id` all comments of the album.
    pub async fn comments(
        &self,
        album_id: String,
        file_id: Option<String>,
    ) -> Result<Vec<Comment>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.comments(&album_id, file_id.as_deref())).await
    }

    pub async fn add_comment(
        &self,
        album_id: String,
        file_id: Option<String>,
        text: String,
        reply_to: Option<String>,
    ) -> Result<String> {
        let inner = Arc::clone(&self.0);
        blocking(move || {
            inner.add_comment(&album_id, file_id.as_deref(), &text, reply_to.as_deref())
        })
        .await
    }

    pub async fn edit_comment(
        &self,
        album_id: String,
        comment_id: String,
        text: String,
    ) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.edit_comment(&album_id, &comment_id, &text)).await
    }

    /// Own comments, and as the owner of the album also those of others.
    pub async fn delete_comment(&self, album_id: String, comment_id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.delete_comment(&album_id, &comment_id)).await
    }

    /// One per person, oldest first.
    pub async fn likes(&self, album_id: String, file_id: String) -> Result<Vec<Like>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.likes(&album_id, &file_id)).await
    }

    pub async fn set_like(&self, album_id: String, file_id: String, is_liked: bool) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.set_like(&album_id, &file_id, is_liked)).await
    }

    /// Restores exactly what was there before, for all faces and people of that change. What
    /// has been decided differently since, here or on another device, stays. Returns whether
    /// everything could be restored. That the grouping has moved a face since is no decision.
    /// Several changes are taken back in reverse order.
    pub async fn undo_faces(&self, undo: FaceUndo) -> Result<bool> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.undo_faces(&undo)).await
    }

    /// Whether this device may look for faces. Off at first and again after
    /// `delete_face_data` on any device.
    pub async fn is_face_search_on(&self) -> Result<bool> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.is_face_search_on()).await
    }

    /// Only for this device. Names and groups stay when it is switched off.
    pub async fn set_face_search(&self, is_on: bool) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.set_face_search(is_on)).await
    }

    /// Result of the recognition on this device. What was decided about a face stays, also when
    /// another model puts its box a little differently or does not find it anymore. Fails with
    /// `FaceSearchOff` or, if the photo was deleted meanwhile, with `NotFound`.
    pub async fn save_faces(
        &self,
        file_id: String,
        model_name: String,
        faces: Vec<DetectedFace>,
    ) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.save_faces(&file_id, &model_name, &faces)).await
    }

    /// Which photos still have to be scanned with this model, newest first. With
    /// `include_shared` also those of other people in shared albums. What is found there stays
    /// private too.
    pub async fn files_without_faces(
        &self,
        model_name: String,
        limit: u32,
        include_shared: bool,
    ) -> Result<Vec<String>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.files_without_faces(&model_name, limit, include_shared)).await
    }

    /// For the same photos as `files_without_faces`.
    pub async fn face_progress(
        &self,
        model_name: String,
        include_shared: bool,
    ) -> Result<FaceProgress> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.face_progress(&model_name, include_shared)).await
    }

    pub async fn faces_in_file(&self, file_id: String) -> Result<Vec<Face>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.faces_in_file(&file_id)).await
    }

    /// Faces of a person or group, without photos in the trash.
    pub async fn person_faces(&self, person_id: String) -> Result<Vec<Face>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.person_faces(&person_id)).await
    }

    /// All faces without what they are compared by, without photos in the trash.
    pub async fn all_faces(&self) -> Result<Vec<Face>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.all_faces()).await
    }

    /// Faces of this model with what they are compared by, in parts of about `limit` faces.
    /// Start without `after`, then pass on `FaceVectors::next_after`.
    pub async fn face_vectors(
        &self,
        model_name: String,
        after: Option<String>,
        limit: u32,
    ) -> Result<FaceVectors> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.face_vectors(&model_name, after.as_deref(), limit)).await
    }

    /// Without those that were merged into others, and without empty groups. Most photos first.
    pub async fn people(&self) -> Result<Vec<Person>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.people()).await
    }

    pub async fn create_person(&self, name: Option<String>) -> Result<String> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.create_person(name.as_deref())).await
    }

    /// An empty name makes the person unnamed again.
    pub async fn rename_person(&self, person_id: String, name: String) -> Result<FaceUndo> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.rename_person(&person_id, &name)).await
    }

    pub async fn set_person_ignored(
        &self,
        person_id: String,
        is_ignored: bool,
    ) -> Result<FaceUndo> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.set_person_ignored(&person_id, is_ignored)).await
    }

    pub async fn set_person_cover(&self, person_id: String, cover: FaceRef) -> Result<FaceUndo> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.set_person_cover(&person_id, &cover)).await
    }

    /// Both are the same from now on, under the name of `into_id` or under `name`. Faces keep
    /// their own person, so `split_person` separates them again later.
    pub async fn merge_people(
        &self,
        from_id: String,
        into_id: String,
        name: Option<String>,
    ) -> Result<FaceUndo> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.merge_people(&from_id, &into_id, name.as_deref())).await
    }

    pub async fn split_person(&self, person_id: String) -> Result<FaceUndo> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.split_person(&person_id)).await
    }

    /// The answer for a whole group, in one step. `Conflict` if it was answered on another
    /// device in the meantime, or if a face that was left out is no longer in it.
    pub async fn answer_faces(&self, answer: FaceAnswer) -> Result<FaceUndo> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.answer_faces(&answer)).await
    }

    /// "Not Mia" for a group. It stays together, see `Person::rejected_person_ids`.
    pub async fn reject_suggestion(&self, group_id: String, person_id: String) -> Result<FaceUndo> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.reject_suggestion(&group_id, &person_id)).await
    }

    /// Takes faces out of a person, also those that were put there on purpose. Each gets a group
    /// of its own until the grouping sorts them. `Conflict` if one of them is no longer with this person.
    pub async fn remove_from_person(
        &self,
        person_id: String,
        faces: Vec<FaceRef>,
    ) -> Result<FaceUndo> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.remove_from_person(&person_id, &faces)).await
    }

    /// Decisions about single faces, all or none.
    pub async fn change_faces(&self, edits: Vec<FaceEdit>) -> Result<FaceUndo> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.change_faces(&edits)).await
    }

    /// What the grouping on this device has found, in one step. It never overrules a person:
    /// faces that were decided, rejected for this person, marked as bad or are gone are left
    /// out, and so are those of named and ignored people. Only faces without a person or in an
    /// unnamed group move, so groups that two devices have made can be put together. A group is
    /// only taken apart by faces that somebody has left out before, and not at all if a person
    /// has put it together.
    ///
    /// Every photo is written anew, so pass on a few hundred groupings at a time.
    ///
    /// Returns the person of each grouping, `None` if nothing was left of it. Two devices that
    /// put the same faces together get the same new group.
    pub async fn group_faces(&self, groupings: Vec<FaceGrouping>) -> Result<Vec<Option<String>>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.group_faces(&groupings)).await
    }

    /// Deletes everything about faces and people, on all devices after the next sync, also what
    /// they have not sent yet. Looking for faces is then off everywhere.
    pub async fn delete_face_data(&self) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.delete_face_data()).await
    }

    /// The most bytes `SavedEdit::data` may have as UTF-8.
    pub fn max_saved_edit_bytes(&self) -> u32 {
        self.0.max_saved_edit_bytes()
    }

    /// Keeps, replaces or removes how an own photo was edited, also while it still waits for
    /// its upload. Otherwise this needs a connection. `InvalidInput` names `saved_edit` if it
    /// is too large, and `original_file_id` if that is not an own photo in the library or in
    /// the queue.
    pub async fn set_saved_edit(&self, file_id: String, edit: Option<SavedEdit>) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.set_saved_edit(&file_id, edit.as_ref()).await }).await
    }

    /// For videos and large pictures. Keep the reader while the file is shown, it holds the
    /// recently used parts.
    pub async fn open_media(&self, file_id: String, kind: MediaKind) -> Result<Arc<PhotoReader>> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.open_media(&file_id, kind).await.map(PhotoReader::new) }).await
    }

    /// Thumbnail or preview, decrypted. Comes from the disk if it was loaded before.
    pub async fn picture(&self, file_id: String, kind: MediaKind) -> Result<Vec<u8>> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.picture(&file_id, kind).await }).await
    }

    /// Whether `picture` would answer without the network.
    pub async fn is_picture_cached(&self, file_id: String, kind: MediaKind) -> Result<bool> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.is_picture_cached(&file_id, kind)).await
    }

    /// Default: 2 GiB of thumbnails and previews.
    pub async fn set_cache_limit(&self, bytes: u64) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.set_cache_limit(bytes)).await
    }

    /// Writes the decrypted original to `destination`. With `with_location` an own file is
    /// restored exactly as it was uploaded. Never set that for a copy that is passed on.
    pub async fn download_original(
        &self,
        file_id: String,
        destination: String,
        with_location: bool,
        listener: Option<Arc<dyn ProgressListener>>,
    ) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .download_original(&file_id, &destination, with_location, progress(listener))
                .await
        })
        .await
    }

    /// Cached pictures of files that are gone, and half-written files.
    pub async fn clear_cache(&self) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.clear_cache()).await
    }

    /// Deletes files from the trash for good. Needs a confirmed session.
    pub async fn delete_forever(&self, file_ids: Vec<String>) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.delete_forever(&file_ids).await }).await
    }

    /// All files in the trash of this account.
    pub async fn empty_trash(&self) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.empty_trash().await }).await
    }

    /// Reads the file once and puts it into the queue. Works without a connection.
    pub async fn queue_upload(&self, request: UploadRequest) -> Result<Queued> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.queue_upload(request).await }).await
    }

    /// The smaller version of a video, when it was made after the upload was queued or
    /// finished. `path` is deleted afterwards.
    pub async fn add_small_video(&self, file_id: String, path: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.add_small_video(&file_id, &path).await }).await
    }

    pub async fn uploads(&self) -> Result<Vec<UploadStatus>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.uploads()).await
    }

    /// The photo on the device is left alone. What the server already has expires there.
    pub async fn cancel_upload(&self, file_id: String) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.cancel_upload(&file_id)).await
    }

    /// Lets blocked and waiting uploads try again at once, for example after making room.
    pub async fn retry_uploads(&self) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.retry_uploads()).await
    }

    /// Ends a running `run_uploads` at once. Parts on their way are broken off and sent again later.
    pub fn stop_uploads(&self) {
        self.0.stop_uploads()
    }

    /// Works through the queue. Fails without connection and when the session has ended,
    /// problems of single files are only noted. With `RateLimited` the server wants no uploads
    /// from this account for the given time, further calls fail until then without asking it.
    /// A second call waits for the first. See `uploads_resume_at` for when to call again.
    pub async fn run_uploads(
        &self,
        listener: Option<Arc<dyn ProgressListener>>,
    ) -> Result<UploadSummary> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.run_uploads(progress(listener)).await }).await
    }

    /// Provides the original again after `SourceMissing`, for example by a new export. It
    /// has to be exactly the same file, otherwise this fails with `SourceChanged`. The file
    /// keeps its id and what was already sent.
    pub async fn replace_upload_source(
        &self,
        file_id: String,
        path: String,
        delete_when_done: bool,
    ) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move {
            inner
                .replace_upload_source(&file_id, &path, delete_when_done)
                .await
        })
        .await
    }

    /// Encrypted parts for the operating system to send, at least one if anything is left
    /// and otherwise at most `max_bytes`. They are files on this device until they are
    /// reported. Needs a connection.
    pub async fn take_background_parts(&self, max_bytes: u64) -> Result<Vec<BackgroundPart>> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.take_background_parts(max_bytes).await }).await
    }

    /// `succeeded` means that the server answered with a status from 200 to 299. Afterwards
    /// `run_uploads` sends what is still missing and finishes the file.
    pub async fn report_background_part(&self, part_id: String, succeeded: bool) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.report_background_part(&part_id, succeeded)).await
    }

    /// Takes all parts back, after the app has cancelled the requests of the system.
    pub async fn recall_background_parts(&self) -> Result<()> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.recall_background_parts()).await
    }

    /// For showing a photo that is still in the queue.
    pub async fn queued_picture(
        &self,
        file_id: String,
        kind: MediaKind,
    ) -> Result<Option<Vec<u8>>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.queued_picture(&file_id, kind)).await
    }

    /// When the next call of `run_uploads` makes sense, in milliseconds since 1970: after a
    /// pause the server asked for, or when the first waiting file is due again. `None` means
    /// that there is nothing to wait for.
    pub async fn uploads_resume_at(&self) -> Result<Option<i64>> {
        let inner = Arc::clone(&self.0);
        blocking(move || inner.uploads_resume_at()).await
    }

    /// The words that are valid right now. They come from the server, because another device
    /// can have replaced them. The app asks for the device lock before it shows them.
    pub async fn recovery_words(&self) -> Result<String> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.recovery_words().await.map(|value| value.to_string()) }).await
    }

    /// Makes new words and sends nothing. The old ones stay valid until
    /// `confirm_new_recovery_key` has succeeded. Calling it again makes other words.
    /// `Conflict` if it is still open whether earlier ones are valid, see
    /// `recovery_key_state`.
    pub async fn prepare_new_recovery_key(&self) -> Result<String> {
        let inner = Arc::clone(&self.0);
        blocking(move || {
            inner
                .prepare_new_recovery_key()
                .map(|value| value.to_string())
        })
        .await
    }

    /// Call it when the person has confirmed that the words are written down, with these
    /// words. Needs a confirmed session. Then only the new words are valid.
    ///
    /// The trusted contact is kept, removed or replaced in the same step. Whoever gets the new
    /// key must have a compared safety code, otherwise `NotVerified`.
    ///
    /// After an error that is temporary it can be called again. If the connection broke off,
    /// `recovery_key_state` finds out which words are valid. After any other error the old
    /// ones are.
    pub async fn confirm_new_recovery_key(
        &self,
        words: String,
        trusted_contact: TrustedContactChange,
    ) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.confirm_new_recovery_key(words, trusted_contact).await }).await
    }

    /// Ask at every start, after the first sync of a new sign-in, and after `confirm_new_recovery_key` has failed with a temporary
    /// error that the person does not want to repeat. Needs a connection only if something is
    /// open. The answer is given once.
    pub async fn recovery_key_state(&self) -> Result<RecoveryKeyState> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.recovery_key_state().await }).await
    }

    /// Needs a confirmed session and a person whose safety code was compared, otherwise
    /// `NotVerified`. The person can take over the account `wait_days` after asking for it,
    /// unless it is rejected before.
    ///
    /// `Conflict` if someone else is the trusted contact. They hold the recovery key, so to
    /// remove or replace them make a new one with `prepare_new_recovery_key`.
    pub async fn set_trusted_contact(&self, account_id: String, wait_days: u32) -> Result<()> {
        let inner = Arc::clone(&self.0);
        run(async move { inner.set_trusted_contact(&account_id, wait_days).await }).await
    }
}
