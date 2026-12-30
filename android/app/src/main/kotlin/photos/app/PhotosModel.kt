package photos.app

import android.app.Application
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.edit
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import photos.app.data.Album
import photos.app.data.DeviceSource
import photos.app.data.GridZoom
import photos.app.data.Grouping
import photos.app.data.Photo
import photos.app.data.PhotoSource
import photos.app.data.SearchQuery
import photos.app.data.Section
import photos.app.data.Timeline
import photos.app.share.ShareExport
import java.time.LocalDate
import java.time.ZoneId
import java.util.Locale

/** Photos together with their days and months, newest first. */
class PhotoList(val photos: List<Photo>, val days: List<Section>, val months: List<Section>) {
    fun sections(grouping: Grouping) = if (grouping == Grouping.DAY) days else months

    companion object {
        fun of(photos: List<Photo>): PhotoList {
            val zone = ZoneId.systemDefault()
            val times = photos.map { it.takenAt }
            return PhotoList(photos, Timeline.sections(times, Grouping.DAY, zone), Timeline.sections(times, Grouping.MONTH, zone))
        }
    }
}

class Library(val timeline: PhotoList, val albums: List<Album>, val trash: List<Photo>) {
    val favoritesCount = timeline.photos.count { it.isFavorite }
    val byId: Map<String, Photo> by lazy { timeline.photos.associateBy { it.id } }

    val years: IntRange
        get() {
            val thisYear = LocalDate.now().year
            return minOf(timeline.days.lastOrNull()?.start?.year ?: thisYear, thisYear)..thisYear
        }
}

enum class Tab { PHOTOS, ALBUMS, SEARCH }

/** A list of photos on a screen of its own. */
sealed interface Route {
    data class InAlbum(val id: String, val title: String) : Route
    data class Found(val query: SearchQuery, val title: String) : Route
    data object Favorites : Route
    data object Trash : Route

    fun photos(library: Library): List<Photo> = when (this) {
        is InAlbum -> library.timeline.photos.filter { it.albumId == id }
        is Found -> query.filter(library.timeline.photos, ZoneId.systemDefault())
        Favorites -> library.timeline.photos.filter { it.isFavorite }
        Trash -> library.trash
    }

    /** Whether an open photo stays open after a change. Removing the heart keeps it, so it can be set again. */
    fun keeps(photo: Photo): Boolean = this !is InAlbum || photo.albumId == id
}

class Selection {
    var isActive by mutableStateOf(false)
        private set
    var ids by mutableStateOf(emptySet<String>())
        private set

    fun set(ids: Set<String>) {
        this.ids = ids
        isActive = true
    }

    fun toggle(ids: List<String>) = set(if (this.ids.containsAll(ids)) this.ids - ids.toSet() else this.ids + ids)

    fun clear() {
        ids = emptySet()
        isActive = false
    }

    fun keepOnly(photos: List<Photo>) {
        if (ids.isNotEmpty()) ids = photos.mapNotNullTo(HashSet()) { photo -> photo.id.takeIf { it in ids } }
    }
}

/** The photos that are being looked at one by one. */
class Viewer(photos: List<Photo>, val startId: String, val route: Route?) {
    var photos by mutableStateOf(photos)
}

@OptIn(FlowPreview::class)
class PhotosModel(application: Application) : AndroidViewModel(application) {
    enum class Access { UNKNOWN, DENIED, BLOCKED, SOME, ALL }

    val source: PhotoSource = DeviceSource(application)
    val export = ShareExport(application, source)
    val actions = PhotoActions(this)
    val selection = Selection()

    var access by mutableStateOf(Access.UNKNOWN)
        private set
    var library by mutableStateOf<Library?>(null)
        private set
    var hasFailed by mutableStateOf(false)
        private set
    var tab by mutableStateOf(Tab.PHOTOS)
    val albumsPath = mutableStateListOf<Route>()
    val searchPath = mutableStateListOf<Route>()
    val search = TextFieldState()
    var viewer by mutableStateOf<Viewer?>(null)
    var showsMenu by mutableStateOf(false)
    var showsAbout by mutableStateOf(false)

    private val settings = application.getSharedPreferences("settings", Application.MODE_PRIVATE)
    private val savedColumns = mutableIntStateOf(settings.getInt("gridColumns", GridZoom.STANDARD).takeIf { it in GridZoom.levels } ?: GridZoom.STANDARD)
    var columns: Int
        get() = savedColumns.intValue
        set(value) {
            savedColumns.intValue = value
            settings.edit { putInt("gridColumns", value) }
        }

    /** Days and album names depend on both. */
    private var place = Locale.getDefault() to ZoneId.systemDefault()
    private var loading: Job? = null
    private var watching: Job? = null

    init {
        viewModelScope.launch(Dispatchers.IO) { export.removeOldFiles() }
    }

    val canRead get() = access == Access.SOME || access == Access.ALL

    fun accessChanged(new: Access) {
        // What cannot be asked again stays blocked until the settings change it.
        if (access == Access.BLOCKED && new == Access.UNKNOWN || access == Access.DENIED && new == Access.UNKNOWN) return
        val hasChanged = access != new
        access = new
        if (!canRead) return
        if (watching == null) {
            // Imports report many changes in a row, one reload shortly afterwards is enough.
            watching = viewModelScope.launch { source.changes.debounce(250).collect { reload() } }
        }
        val here = Locale.getDefault() to ZoneId.systemDefault()
        if (hasChanged || library == null || here != place) reload()
        place = here
    }

    fun reload() {
        loading?.cancel()
        loading = viewModelScope.launch {
            try {
                val loaded = withContext(Dispatchers.Default) {
                    val photos = source.photos()
                    Library(PhotoList.of(photos), source.albums(photos), source.trashed())
                }
                viewer?.let { follow(it, loaded) }
                selection.keepOnly(loaded.timeline.photos + loaded.trash)
                library = loaded
                hasFailed = false
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                // MediaStore passes on whatever its provider throws. Photos already on screen stay there.
                hasFailed = library == null
            }
        }
    }

    /** Follows edits and deletions made while a photo is open. */
    private fun follow(viewer: Viewer, library: Library) {
        val current = if (viewer.route == Route.Trash) library.trash.associateBy { it.id } else library.byId
        val photos = viewer.photos.mapNotNull { current[it.id] }.filter { viewer.route?.keeps(it) != false }
        if (photos.isEmpty()) this.viewer = null else viewer.photos = photos
    }

    fun path(tab: Tab) = if (tab == Tab.SEARCH) searchPath else albumsPath

    fun show(album: Album) {
        viewer = null
        selection.clear()
        tab = Tab.ALBUMS
        albumsPath.clear()
        albumsPath += Route.InAlbum(album.id, album.title)
    }

    fun leave(tab: Tab) {
        selection.clear()
        path(tab).removeLastOrNull()
    }
}
