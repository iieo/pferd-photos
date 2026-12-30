package photos.app

import android.content.Intent
import android.content.IntentSender
import androidx.annotation.StringRes
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import photos.app.data.Album
import photos.app.data.DeviceEdits
import photos.app.data.DeviceFolder
import photos.app.data.Photo

/** What can be done with one or several photos. Shared by the grid and the single photo. */
class PhotoActions(private val model: PhotosModel) {
    class Notice(@param:StringRes val text: Int, val detail: String = "", val undo: (() -> Unit)? = null)
    class Work(@param:StringRes val text: Int, val cancel: (() -> Unit)?)

    /** A question of the system that waits for its answer. */
    class Question(val sender: IntentSender) {
        val answer = CompletableDeferred<Boolean>()
        var isShown = false
    }

    private val edits = DeviceEdits(model.getApplication(), ::ask)

    var question by mutableStateOf<Question?>(null)
        private set
    var shareIntent by mutableStateOf<Intent?>(null)
    var choosingAlbumFor by mutableStateOf<List<Photo>?>(null)
    var confirmingDelete by mutableStateOf<List<Photo>?>(null)
    var notice by mutableStateOf<Notice?>(null)
        private set
    var work by mutableStateOf<Work?>(null)
        private set

    @get:StringRes
    var error by mutableStateOf<Int?>(null)

    private var noticeJob: Job? = null

    private suspend fun ask(sender: IntentSender): Boolean {
        val question = Question(sender)
        this.question = question
        try {
            return question.answer.await()
        } finally {
            this.question = null
        }
    }

    private fun run(@StringRes text: Int, @StringRes failure: Int, canCancel: Boolean = false, block: suspend () -> Unit) {
        // One change at a time, a second tap must not start it again.
        if (work != null) return
        lateinit var job: Job
        work = Work(text, if (canCancel) ({ job.cancel() }) else null)
        job = model.viewModelScope.launch {
            try {
                block()
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                error = failure
            } finally {
                work = null
            }
        }
    }

    fun share(photos: List<Photo>) {
        if (photos.isEmpty()) return
        run(R.string.preparing, R.string.share_failed, canCancel = true) {
            shareIntent = model.export.intent(model.export.files(photos))
        }
    }

    fun toggleFavorite(photos: List<Photo>) {
        if (!DeviceEdits.isSupported || photos.isEmpty()) return
        run(R.string.working, R.string.change_failed) {
            if (edits.setFavorite(photos, photos.any { !it.isFavorite })) model.reload()
        }
    }

    /** Into the trash. Without one, the person has to confirm first. */
    fun delete(photos: List<Photo>, then: () -> Unit = {}) {
        if (photos.isEmpty()) return
        if (!DeviceEdits.isSupported) {
            confirmingDelete = photos
            return
        }
        run(R.string.working, R.string.change_failed) {
            if (!edits.setTrashed(photos, true)) return@run
            then()
            model.reload()
            show(Notice(R.string.trashed))
        }
    }

    fun deleteForever(photos: List<Photo>) {
        confirmingDelete = null
        run(R.string.working, R.string.change_failed) {
            if (!edits.delete(photos)) return@run
            model.selection.clear()
            model.reload()
        }
    }

    fun restore(photos: List<Photo>) {
        if (!DeviceEdits.isSupported) return
        run(R.string.working, R.string.change_failed) {
            if (!edits.setTrashed(photos, false)) return@run
            model.selection.clear()
            model.reload()
            show(Notice(R.string.restored))
        }
    }

    fun move(photos: List<Photo>, path: String, title: String) {
        if (!DeviceEdits.isSupported) return
        choosingAlbumFor = null
        run(R.string.working, R.string.change_failed) {
            val done = try {
                edits.move(photos, path)
            } finally {
                model.reload()
            }
            if (!done) return@run
            model.selection.clear()
            show(Notice(R.string.added_to, title) { moveBack(photos) })
        }
    }

    private fun moveBack(photos: List<Photo>) {
        notice = null
        run(R.string.working, R.string.change_failed) {
            try {
                edits.moveBack(photos)
            } finally {
                model.reload()
            }
        }
    }

    fun rename(album: Album, title: String, then: (String) -> Unit) {
        if (!DeviceEdits.isSupported) return
        val photos = model.library?.timeline?.photos?.filter { it.albumId == album.id }.orEmpty()
        val target = DeviceFolder.of(album.id).copy(path = DeviceEdits.albumPath(title))
        run(R.string.working, R.string.change_failed) {
            try {
                if (edits.move(photos, target.path)) then(target.volume + "/" + target.path)
            } finally {
                model.reload()
            }
        }
    }

    private fun show(new: Notice) {
        notice = new
        noticeJob?.cancel()
        noticeJob = model.viewModelScope.launch {
            // Long enough to read it and to reach the undo button.
            delay(if (new.undo == null) 4_000 else 8_000)
            notice = null
        }
    }
}
