package photos.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.hideFromAccessibility
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import photos.app.Library
import photos.app.PhotosModel
import photos.app.R
import photos.app.Route
import photos.app.Viewer
import photos.app.data.Album
import photos.app.data.Memories
import photos.app.data.Photo
import photos.app.data.SearchQuery
import java.time.LocalDate
import java.time.ZoneId
import java.util.Locale

@Composable
fun SearchScreen(model: PhotosModel) {
    val focus = LocalFocusManager.current
    Column(Modifier.fillMaxSize()) {
        ScreenHeader(stringResource(R.string.search)) { MenuButton(model) }
        SearchField(model.search, onDone = { focus.clearFocus() })
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(top = 8.dp, bottom = BAR_SPACE + navigationBarHeight())) {
            val library = model.library ?: return@Column
            val text = model.search.text.trim().toString()
            if (text.isEmpty()) Start(model, library) else Results(model, library, text)
        }
    }
}

@Composable
private fun SearchField(search: TextFieldState, onDone: () -> Unit) {
    val label = stringResource(R.string.search_label)
    BasicTextField(
        search,
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).semantics { contentDescription = label },
        textStyle = brand(17).copy(color = Palette.ink),
        lineLimits = TextFieldLineLimits.SingleLine,
        cursorBrush = SolidColor(Palette.ink),
        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Search),
        onKeyboardAction = { onDone() },
        decorator = { field ->
            Row(
                Modifier.background(Palette.pale, CircleShape).heightIn(min = 52.dp).padding(start = 16.dp, end = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Icon(Icons.search, null, tint = Palette.muted)
                Box(Modifier.weight(1f)) {
                    if (search.text.isEmpty()) Text(stringResource(R.string.search_hint), style = brand(17), color = Palette.muted, maxLines = 1, modifier = Modifier.semantics { hideFromAccessibility() })
                    field()
                }
                if (search.text.isNotEmpty()) IconAction(Icons.close, stringResource(R.string.search_clear), search::clearText)
            }
        },
    )
}

private class Memory(val yearsAgo: Int, val query: SearchQuery, val cover: Photo)

@Composable
private fun Start(model: PhotosModel, library: Library) {
    val today = LocalDate.now()
    val memories by produceState(emptyList<Memory>(), library, today) {
        value = withContext(Dispatchers.Default) {
            Memories.days(today, library.years).mapNotNull { (yearsAgo, days) ->
                val query = SearchQuery(dates = listOf(days))
                query.filter(library.timeline.photos, ZoneId.systemDefault()).firstOrNull()?.let { Memory(yearsAgo, query, it) }
            }
        }
    }
    if (memories.isNotEmpty()) {
        SectionTitle(stringResource(R.string.on_this_day))
        Row(Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for (memory in memories) {
                val title = pluralStringResource(R.plurals.years_ago, memory.yearsAgo, memory.yearsAgo)
                MemoryCard(memory.cover, title) { model.searchPath += Route.Found(memory.query, title) }
            }
        }
        Space(8.dp)
    }
    SectionTitle(stringResource(R.string.explore))
    KindRow(model, Icons.video, stringResource(R.string.videos), SearchQuery.Kind.VIDEOS)
    Line()
    KindRow(model, Icons.screenshot, stringResource(R.string.screenshots), SearchQuery.Kind.SCREENSHOTS)
}

@Composable
private fun KindRow(model: PhotosModel, icon: ImageVector, title: String, kind: SearchQuery.Kind) {
    NavigationRow(icon, title) { model.searchPath += Route.Found(SearchQuery(setOf(kind)), title) }
}

@Composable
private fun MemoryCard(cover: Photo, title: String, onClick: () -> Unit) {
    val width = if (LocalDensity.current.fontScale > 1.3f) 200.dp else 140.dp
    Box(Modifier.size(width, width + 10.dp).clip(RoundedCornerShape(14.dp)).clickable(role = Role.Button, onClick = onClick)) {
        Thumbnail(cover, width, Modifier.fillMaxSize())
        Text(
            title, style = brand(15, FontWeight.SemiBold), color = Color.White,
            modifier = Modifier.align(Alignment.BottomStart).fillMaxWidth()
                .background(Brush.verticalGradient(listOf(Color.Transparent, Color(0xCC000000)))).padding(start = 10.dp, end = 10.dp, top = 28.dp, bottom = 10.dp),
        )
    }
}

private class Hits(val text: String, val query: SearchQuery?, val photos: List<Photo>)

@Composable
private fun Results(model: PhotosModel, library: Library, text: String) {
    val albums = remember(library, text) { library.albums.filter { it.title.contains(text, ignoreCase = true) } }
    val hits by produceState<Hits?>(null, library, text) {
        delay(200)
        value = withContext(Dispatchers.Default) {
            val query = SearchQuery.parse(text, library.years, Locale.getDefault())
            Hits(text, query, query?.filter(library.timeline.photos, ZoneId.systemDefault()).orEmpty())
        }
    }
    if (albums.isNotEmpty()) {
        SectionTitle(stringResource(R.string.albums))
        for (album in albums) AlbumRow(album) { model.searchPath += Route.InAlbum(album.id, album.title) }
    }
    val found = hits ?: return
    val query = found.query
    if (query != null && found.photos.isNotEmpty()) {
        val route = Route.Found(query, found.text)
        SectionTitle(pluralStringResource(R.plurals.photo_count, found.photos.size, found.photos.size)) {
            PlainButton(stringResource(R.string.all), { model.searchPath += route })
        }
        HitGrid(model, found.photos, route)
    } else if (albums.isEmpty() && found.text == text) {
        EmptyMessage(Icons.search, stringResource(R.string.search_empty_title), message = stringResource(R.string.search_empty_text))
    }
}

@Composable
private fun HitGrid(model: PhotosModel, photos: List<Photo>, route: Route) {
    val context = LocalContext.current
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        for (line in photos.take(24).chunked(4)) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                for (photo in line) {
                    val label = DateText.spoken(photo, context)
                    Thumbnail(
                        photo, 100.dp,
                        Modifier.weight(1f).aspectRatio(1f).clickable(role = Role.Button) { model.viewer = Viewer(photos, photo.id, route) }.semantics { contentDescription = label },
                    )
                }
                repeat(4 - line.size) { Box(Modifier.weight(1f)) }
            }
        }
    }
}

@Composable
private fun AlbumRow(album: Album, onClick: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = onClick).padding(horizontal = 16.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Thumbnail(album.cover, 52.dp, Modifier.size(52.dp).clip(RoundedCornerShape(10.dp)))
        Text(album.title, style = brand(17, FontWeight.Medium), modifier = Modifier.weight(1f))
        Text(number(album.count), style = brand(15), color = Palette.muted)
    }
}
