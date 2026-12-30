package photos.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.text.input.rememberTextFieldState
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import photos.app.PhotoList
import photos.app.PhotosModel
import photos.app.R
import photos.app.Route
import photos.app.Viewer
import photos.app.data.Album
import photos.app.data.DeviceEdits
import photos.app.data.GridZoom
import photos.app.data.Grouping
import photos.app.data.Section

@Composable
fun TimelineScreen(model: PhotosModel, askForAccess: () -> Unit) {
    var top by remember { mutableStateOf<Section?>(null) }
    val list = model.library?.timeline
    Column(Modifier.fillMaxSize()) {
        if (!model.selection.isActive) {
            val title = top?.takeIf { !list?.photos.isNullOrEmpty() }?.let {
                if (GridZoom.grouping(model.columns) == Grouping.DAY) DateText.monthAndYear(it.start) else DateText.year(it.start)
            }
            ScreenHeader(title ?: stringResource(R.string.photos)) { MenuButton(model) }
        }
        when {
            list == null && model.hasFailed -> Centered {
                EmptyMessage(Icons.picture, stringResource(R.string.load_failed)) { PlainButton(stringResource(R.string.retry), model::reload) }
            }
            list == null -> Loading()
            list.photos.isEmpty() && model.access == PhotosModel.Access.SOME -> Centered {
                EmptyMessage(Icons.picture, stringResource(R.string.empty_title), message = stringResource(R.string.empty_limited_text)) {
                    PrimaryButton(stringResource(R.string.choose_photos), askForAccess, Modifier.padding(top = 8.dp))
                }
            }
            list.photos.isEmpty() -> Centered { EmptyMessage(Icons.picture, stringResource(R.string.empty_title), message = stringResource(R.string.empty_text)) }
            else -> SelectableGrid(model, list, null, model.columns, { model.columns = it }, BAR_SPACE) { top = it }
        }
    }
}

@Composable
private fun Loading() {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
}

/** The grid with selecting, sharing, deleting and opening photos. Used everywhere photos are listed. */
@Composable
private fun SelectableGrid(model: PhotosModel, list: PhotoList, route: Route?, columns: Int, onColumns: (Int) -> Unit, bottomSpace: Dp, onTopSection: (Section?) -> Unit = {}) {
    val selection = model.selection
    val state = rememberLazyGridState()
    if (selection.isActive) {
        Row(Modifier.fillMaxWidth().heightIn(min = 60.dp).padding(start = 16.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(
                stringResource(R.string.selected_count, selection.ids.size), style = brand(24, FontWeight.SemiBold),
                modifier = Modifier.weight(1f).semantics { heading(); liveRegion = LiveRegionMode.Polite },
            )
            PlainButton(stringResource(R.string.done), selection::clear)
        }
    }
    Column(Modifier.fillMaxSize()) {
        Box(Modifier.weight(1f)) {
            PhotoGrid(
                list, columns, onColumns, selection, state,
                bottomInset = if (selection.isActive) 8.dp else bottomSpace + navigationBarHeight(),
                onOpen = { model.viewer = Viewer(list.photos, it.id, route) },
                onTopSection = onTopSection,
            )
        }
        if (selection.isActive) {
            Line()
            Box(Modifier.background(Palette.sheet).navigationBarsPadding()) { SelectionBar(model, list, route) }
        }
    }
}

@Composable
private fun SelectionBar(model: PhotosModel, list: PhotoList, route: Route?) {
    val ids = model.selection.ids
    val photos = remember(list, ids) { if (ids.isEmpty()) emptyList() else list.photos.filter { it.id in ids } }
    if (route == Route.Trash) return TrashBar(model, photos)
    val actions = model.actions
    val allFavorites = photos.isNotEmpty() && photos.all { it.isFavorite }
    ActionBar(
        listOfNotNull(
            ActionItem(Icons.share, stringResource(R.string.share)) { actions.share(photos) },
            if (DeviceEdits.isSupported) ActionItem(Icons.albumAdd, stringResource(R.string.album)) { actions.choosingAlbumFor = photos } else null,
            if (DeviceEdits.isSupported) {
                ActionItem(if (allFavorites) Icons.heartOff else Icons.heart, stringResource(if (allFavorites) R.string.unfavorite else R.string.favorite)) { actions.toggleFavorite(photos) }
            } else {
                null
            },
            ActionItem(Icons.trash, stringResource(R.string.delete)) { actions.delete(photos) { model.selection.clear() } },
        ),
        isEnabled = photos.isNotEmpty(),
    )
}

/** Photos of an album, a search, the favorites or the trash. */
@Composable
fun RouteScreen(model: PhotosModel, route: Route) {
    val library = model.library
    val list by produceState<PhotoList?>(null, library, route) {
        if (library != null) value = withContext(Dispatchers.Default) { PhotoList.of(route.photos(library)) }
    }
    val album = (route as? Route.InAlbum)?.let { opened -> library?.albums?.firstOrNull { it.id == opened.id } }
    var columns by rememberSaveable { mutableIntStateOf(3) }
    Column(Modifier.fillMaxSize()) {
        if (!model.selection.isActive) {
            val title = when (route) {
                is Route.InAlbum -> album?.title ?: route.title
                is Route.Found -> route.title
                Route.Favorites -> stringResource(R.string.favorites)
                Route.Trash -> stringResource(R.string.trash)
            }
            SmallHeader(title, onBack = { model.leave(model.tab) }) {
                if (!list?.photos.isNullOrEmpty()) PlainButton(stringResource(R.string.select), { model.selection.set(emptySet()) })
                if (album?.canRename == true) AlbumMenu(model, album)
            }
            if (route == Route.Trash && !list?.photos.isNullOrEmpty()) {
                Text(stringResource(R.string.trash_text), style = brand(15), color = Palette.muted, modifier = Modifier.padding(horizontal = 16.dp).padding(bottom = 8.dp))
            }
        }
        val current = list
        when {
            current == null -> Loading()
            current.photos.isEmpty() && route == Route.Trash -> Centered { EmptyMessage(Icons.trash, stringResource(R.string.trash_empty_title)) }
            current.photos.isEmpty() -> Centered { EmptyMessage(Icons.picture, stringResource(R.string.list_empty_title), message = stringResource(R.string.list_empty_text)) }
            else -> SelectableGrid(model, current, route, columns, { columns = it }, 12.dp)
        }
    }
}

@Composable
private fun AlbumMenu(model: PhotosModel, album: Album) {
    var isOpen by remember { mutableStateOf(false) }
    var isRenaming by rememberSaveable { mutableStateOf(false) }
    Box {
        IconAction(Icons.more, stringResource(R.string.more), { isOpen = true })
        DropdownMenu(isOpen, { isOpen = false }) {
            DropdownMenuItem({ Text(stringResource(R.string.rename)) }, { isOpen = false; isRenaming = true }, leadingIcon = { Icon(Icons.edit, null) })
        }
    }
    if (!isRenaming) return
    val name = rememberTextFieldState(album.title)
    val title = name.text.trim().toString()
    val isTaken = title != album.title && model.library?.albums?.any { it.id.endsWith("/" + DeviceEdits.albumPath(title), ignoreCase = true) } == true
    AlertDialog(
        onDismissRequest = { isRenaming = false },
        title = { Text(stringResource(R.string.album_rename)) },
        text = { AlbumNameField(name, if (isTaken) stringResource(R.string.album_name_taken) else null) },
        confirmButton = {
            TextButton(
                {
                    isRenaming = false
                    model.actions.rename(album, title) { id ->
                        val path = model.path(model.tab)
                        path[path.lastIndex] = Route.InAlbum(id, title)
                    }
                },
                enabled = DeviceEdits.isValidTitle(title) && title != album.title && !isTaken,
            ) { Text(stringResource(R.string.save)) }
        },
        dismissButton = { TextButton({ isRenaming = false }) { Text(stringResource(R.string.cancel)) } },
    )
}
