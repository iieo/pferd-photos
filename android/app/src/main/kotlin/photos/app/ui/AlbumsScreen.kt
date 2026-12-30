package photos.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.rememberTextFieldState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.Hyphens
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import photos.app.PhotosModel
import photos.app.R
import photos.app.Route
import photos.app.data.Album
import photos.app.data.DeviceEdits
import photos.app.data.DeviceFolder
import photos.app.data.Photo
import java.text.NumberFormat

@Composable
fun AlbumsScreen(model: PhotosModel) {
    val library = model.library
    Column(Modifier.fillMaxSize()) {
        ScreenHeader(stringResource(R.string.albums)) { MenuButton(model) }
        val albums = library?.albums.orEmpty()
        LazyVerticalGrid(
            GridCells.Adaptive(albumTileWidth()), Modifier.fillMaxSize().testTag("albums"),
            contentPadding = PaddingValues(bottom = BAR_SPACE + navigationBarHeight()),
        ) {
            if (DeviceEdits.isSupported) {
                item(span = { GridItemSpan(maxLineSpan) }) {
                    Column {
                        NavigationRow(Icons.heart, stringResource(R.string.favorites), number(library?.favoritesCount ?: 0)) { model.albumsPath += Route.Favorites }
                        Line()
                        NavigationRow(Icons.trash, stringResource(R.string.trash), number(library?.trash?.size ?: 0)) { model.albumsPath += Route.Trash }
                        Space(10.dp)
                    }
                }
            }
            if (albums.isEmpty() && library != null) {
                item(span = { GridItemSpan(maxLineSpan) }) { EmptyMessage(Icons.album, stringResource(R.string.albums_empty_title), message = stringResource(R.string.albums_empty_text)) }
            }
            items(albums, key = { it.id }) { album ->
                AlbumTile(album, Modifier.padding(horizontal = 6.dp, vertical = 7.dp)) { model.albumsPath += Route.InAlbum(album.id, album.title) }
            }
        }
    }
}

@Composable
fun albumTileWidth(): Dp = when {
    LocalDensity.current.fontScale > 1.3f -> 160.dp
    with(LocalDensity.current) { LocalWindowInfo.current.containerSize.width.toDp() } >= 600.dp -> 140.dp
    else -> 112.dp
}

@Composable
fun navigationBarHeight(): Dp = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()

fun number(value: Int): String = NumberFormat.getInstance().format(value)

@Composable
private fun AlbumTile(album: Album, modifier: Modifier = Modifier, onClick: () -> Unit) {
    val count = pluralStringResource(R.plurals.photo_count, album.count, album.count)
    Column(modifier.clip(RoundedCornerShape(14.dp)).clickable(role = Role.Button, onClick = onClick), verticalArrangement = Arrangement.spacedBy(1.dp)) {
        Thumbnail(album.cover, 190.dp, Modifier.fillMaxWidth().aspectRatio(1f).clip(RoundedCornerShape(14.dp)))
        Space(4.dp)
        Text(album.title, style = brand(15, FontWeight.SemiBold).copy(hyphens = Hyphens.Auto), maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(horizontal = 2.dp))
        Text(number(album.count), style = brand(13), color = Palette.muted, modifier = Modifier.padding(horizontal = 2.dp).semantics { contentDescription = count })
    }
}

/** Moves photos to an existing album or a new one that is named right here. */
@Composable
fun AlbumPicker(model: PhotosModel, photos: List<Photo>) {
    var isNaming by rememberSaveable { mutableStateOf(false) }
    val name = rememberTextFieldState()
    if (isNaming) {
        NewAlbum(photos, name, onBack = { isNaming = false }) { model.actions.move(photos, DeviceEdits.albumPath(it), it) }
        return
    }
    // Android cannot move files from one storage to another this way.
    val albums = remember(model.library, photos) {
        val volumes = photos.mapNotNullTo(HashSet()) { photo -> photo.albumId?.let { DeviceFolder.of(it).volume } }
        val current = photos.mapTo(HashSet()) { it.albumId }.singleOrNull()
        model.library?.albums.orEmpty().filter { it.canAdd && it.id != current && setOf(DeviceFolder.of(it.id).volume) == volumes }
    }
    Column(Modifier.fillMaxWidth()) {
        SmallHeader(stringResource(R.string.album_add), onBack = { model.actions.choosingAlbumFor = null }, isClose = true)
        Chosen(photos)
        LazyVerticalGrid(
            GridCells.Adaptive(albumTileWidth()), Modifier.weight(1f, fill = false).testTag("albumPicker"),
            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp),
        ) {
            item {
                Column(Modifier.padding(horizontal = 6.dp, vertical = 7.dp).clip(RoundedCornerShape(14.dp)).clickable(role = Role.Button) { isNaming = true }) {
                    Box(Modifier.fillMaxWidth().aspectRatio(1f).background(Palette.pale, RoundedCornerShape(14.dp)), contentAlignment = Alignment.Center) {
                        Icon(Icons.plus, null, Modifier.size(32.dp))
                    }
                    Space(5.dp)
                    Text(stringResource(R.string.album_new), style = brand(15, FontWeight.SemiBold), modifier = Modifier.padding(horizontal = 2.dp))
                }
            }
            items(albums, key = { it.id }) { album ->
                AlbumTile(album, Modifier.padding(horizontal = 6.dp, vertical = 7.dp)) {
                    model.actions.move(photos, DeviceFolder.of(album.id).path, album.title)
                }
            }
        }
    }
}

/** What the sheet is about: the chosen photos as a small pile, how many and what happens to them. */
@Composable
private fun Chosen(photos: List<Photo>, showsHint: Boolean = true) {
    Row(Modifier.padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp)) {
        val shown = photos.take(3)
        Box(Modifier.size(width = (60 + 12 * (shown.size - 1)).dp, height = 60.dp)) {
            for ((index, photo) in shown.withIndex()) {
                val shrink = 1f - 0.12f * index
                Box(
                    Modifier.offset(x = (12 * index).dp).zIndex(-index.toFloat()).graphicsLayer { scaleX = shrink; scaleY = shrink }
                        .background(Palette.sheet, RoundedCornerShape(12.dp)).padding(1.5.dp),
                ) { Thumbnail(photo, 60.dp, Modifier.size(57.dp).clip(RoundedCornerShape(11.dp))) }
            }
        }
        Column(Modifier.weight(1f)) {
            Text(pluralStringResource(R.plurals.photo_count, photos.size, photos.size), style = brand(16, FontWeight.SemiBold))
            if (showsHint) Text(stringResource(R.string.album_add_hint), style = brand(14), color = Palette.muted)
        }
    }
}

@Composable
private fun NewAlbum(photos: List<Photo>, name: TextFieldState, onBack: () -> Unit, onCreate: (String) -> Unit) {
    val title = name.text.trim().toString()
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
        SmallHeader(stringResource(R.string.album_new), onBack)
        Chosen(photos, showsHint = false)
        AlbumNameField(name, null, Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp).focusRequester(focus)) {
            if (DeviceEdits.isValidTitle(title)) onCreate(title)
        }
        PrimaryButton(stringResource(R.string.album_create), { onCreate(title) }, Modifier.fillMaxWidth().padding(16.dp), isEnabled = DeviceEdits.isValidTitle(title))
    }
}

@Composable
fun AlbumNameField(name: TextFieldState, problem: String?, modifier: Modifier = Modifier, onDone: () -> Unit = {}) {
    val isInvalid = name.text.isNotBlank() && !DeviceEdits.isValidTitle(name.text.trim().toString())
    val message = problem ?: if (isInvalid) stringResource(R.string.album_name_invalid) else null
    OutlinedTextField(
        name, modifier.testTag("albumName"),
        label = { Text(stringResource(R.string.album_name)) },
        isError = message != null,
        supportingText = message?.let { { Text(it) } },
        lineLimits = TextFieldLineLimits.SingleLine,
        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences, imeAction = ImeAction.Done),
        onKeyboardAction = { onDone() },
        shape = RoundedCornerShape(14.dp),
    )
}
