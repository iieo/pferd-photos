package photos.app.ui

import android.view.accessibility.AccessibilityManager
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculateCentroidSize
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventTimeoutCancellationException
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import photos.app.PhotoList
import photos.app.R
import photos.app.Selection
import photos.app.data.GridGeometry
import photos.app.data.GridZoom
import photos.app.data.Grouping
import photos.app.data.Photo
import photos.app.data.Section
import photos.app.data.Timeline
import java.text.NumberFormat
import kotlin.math.roundToInt

private val HANDLE_HEIGHT = 48.dp

/** Square photos under headings for days or months. */
@Composable
fun PhotoGrid(
    list: PhotoList,
    columns: Int,
    onColumns: (Int) -> Unit,
    selection: Selection,
    state: LazyGridState,
    bottomInset: Dp,
    onOpen: (Photo) -> Unit,
    onTopSection: (Section?) -> Unit = {},
) {
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val density = LocalDensity.current
        val width = constraints.maxWidth
        val viewport = constraints.maxHeight
        val grouping = GridZoom.grouping(columns)
        // Long dates need a second line when the text is much larger.
        val header = if (density.fontScale > 1.3f) 38.dp * density.fontScale else 48.dp
        val geometry = remember(list, columns, width, header, density) {
            with(density) {
                val spacing = (if (columns >= 6) 1.dp else 2.dp).roundToPx()
                GridGeometry(list.sections(grouping), GridZoom.columnsOnScreen(columns, maxWidth.value), width, spacing, header.roundToPx() + spacing)
            }
        }
        val inset = with(density) { bottomInset.roundToPx() }
        val control = remember(state) { GridControl(state) }
        control.scrollable = (geometry.height + inset - viewport).coerceAtLeast(0)
        SideEffect { control.show(list, geometry, viewport) }

        val fade = remember { Animatable(1f) }
        var lastColumns by remember { mutableIntStateOf(columns) }
        LaunchedEffect(columns) {
            if (lastColumns == columns) return@LaunchedEffect
            lastColumns = columns
            fade.snapTo(0.3f)
            fade.animateTo(1f, tween(200))
        }

        val topSection by remember(geometry) {
            derivedStateOf { geometry.sections.getOrNull(geometry.sectionAt(control.position(geometry) + geometry.headerHeight / 2)) }
        }
        val reportTop by rememberUpdatedState(onTopSection)
        LaunchedEffect(topSection) { reportTop(topSection) }

        LazyVerticalGrid(
            columns = GridCells.Fixed(geometry.columns),
            state = state,
            contentPadding = PaddingValues(bottom = bottomInset),
            horizontalArrangement = Arrangement.spacedBy(with(density) { geometry.spacing.toDp() }),
            verticalArrangement = Arrangement.spacedBy(with(density) { geometry.spacing.toDp() }),
            modifier = Modifier.fillMaxSize().testTag("photoGrid").graphicsLayer { alpha = fade.value }
                .gridGestures(control, columns, onColumns, selection, viewport),
        ) {
            for (section in geometry.sections) {
                item(key = section.start.toEpochDay(), span = { GridItemSpan(maxLineSpan) }, contentType = "header") {
                    SectionHeader(section, grouping, list, selection, header)
                }
                items(section.count, key = { list.photos[section.from + it].id }, contentType = { "photo" }) {
                    val photo = list.photos[section.from + it]
                    PhotoCell(photo, with(density) { geometry.side.toDp() }, columns, selection) { onOpen(photo) }
                }
            }
        }

        if (control.scrollable > viewport && !selection.isActive) {
            ScrubHandle(control, geometry, list, viewport - inset, Modifier.align(Alignment.TopEnd))
        }
    }
}

/** Knows the exact scroll position and keeps it on the same photo while the layout changes. */
private class GridControl(private val state: LazyGridState) {
    var geometry: GridGeometry? = null
        private set
    var list: PhotoList? = null
        private set
    var scrollable = 0L

    /** Photo and its distance from the upper edge that the next layout has to keep. */
    private var anchor: Pair<Int, Long>? = null

    fun position(geometry: GridGeometry): Long =
        geometry.yOf(GridGeometry.Position(state.firstVisibleItemIndex.coerceAtMost((geometry.sections.lastOrNull()?.to ?: 0) + geometry.sections.size - 1), state.firstVisibleItemScrollOffset))

    fun show(list: PhotoList, new: GridGeometry, viewport: Int) {
        val old = geometry
        if (old === new) return
        if (old != null && this.list === list) {
            val y = position(old)
            // The very top stays the top.
            val (photo, distance) = anchor ?: (if (y == 0L) null else old.nearestPhoto(0f, y + viewport / 2)?.let { it to old.topOfPhoto(it) - y }) ?: (0 to new.headerHeight.toLong())
            jump(new, new.topOfPhoto(photo) - distance)
        }
        anchor = null
        geometry = new
        this.list = list
    }

    fun keepInPlace(at: Offset) {
        val geometry = geometry ?: return
        val y = position(geometry)
        anchor = geometry.nearestPhoto(at.x, y + at.y.toLong())?.let { it to geometry.topOfPhoto(it) - y }
    }

    fun jump(geometry: GridGeometry, y: Long) {
        val target = geometry.positionAt(y.coerceIn(0, scrollable))
        state.requestScrollToItem(target.item, target.offset)
    }

    fun photoAt(at: Offset): Int? = geometry?.let { it.photoAt(at.x, position(it) + at.y.toLong()) }
    fun nearestPhoto(at: Offset): Int? = geometry?.let { it.nearestPhoto(at.x, position(it) + at.y.toLong()) }
    fun scrollBy(pixels: Float) = state.dispatchRawDelta(pixels)
}

/**
 * Two fingers zoom. Holding a photo starts selecting, moving on from there selects everything in between.
 * Listens before the list does, because scrolling often starts before the second finger is down.
 */
@Composable
private fun Modifier.gridGestures(control: GridControl, columns: Int, onColumns: (Int) -> Unit, selection: Selection, viewport: Int): Modifier {
    val haptics = LocalHapticFeedback.current
    val scope = rememberCoroutineScope()
    val currentColumns by rememberUpdatedState(columns)
    val currentOnColumns by rememberUpdatedState(onColumns)
    val edge = with(LocalDensity.current) { 72.dp.toPx() }
    // Not a key: the bar that appears with the selection makes the grid smaller while the finger is still down.
    val height by rememberUpdatedState(viewport)
    return pointerInput(control, selection) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
            var isHolding = true
            var reference = 0f
            var event = try {
                withTimeout(viewConfiguration.longPressTimeoutMillis) {
                    var next = awaitPointerEvent(PointerEventPass.Initial)
                    while (next.changes.size == 1 && next.changes[0].pressed && (next.changes[0].position - down.position).getDistance() < viewConfiguration.touchSlop) {
                        next = awaitPointerEvent(PointerEventPass.Initial)
                    }
                    isHolding = false
                    next
                }
            } catch (_: PointerEventTimeoutCancellationException) {
                null
            }

            val start = if (isHolding) control.photoAt(down.position) else null
            if (start != null) {
                haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                val drag = DragSelection(control, selection, start)
                var finger = down.position
                val scrolling = scope.launch {
                    while (isActive) {
                        withFrameNanos { }
                        val beyond = if (finger.y < edge) finger.y - edge else if (finger.y > height - edge) finger.y - (height - edge) else 0f
                        if (beyond != 0f && (finger - down.position).getDistance() > viewConfiguration.touchSlop) {
                            control.scrollBy(beyond / 6)
                            drag.moveTo(finger)
                        }
                    }
                }
                try {
                    do {
                        val moved = awaitPointerEvent(PointerEventPass.Initial)
                        finger = moved.changes[0].position
                        drag.moveTo(finger)
                        moved.changes.forEach { it.consume() }
                    } while (moved.changes.any { it.pressed })
                } finally {
                    scrolling.cancel()
                }
                return@awaitEachGesture
            }

            while (true) {
                val current = event ?: awaitPointerEvent(PointerEventPass.Initial)
                event = null
                if (current.changes.count { it.pressed } >= 2) {
                    val size = current.calculateCentroidSize()
                    if (reference == 0f) reference = size
                    val next = if (size > reference * 1.3f) GridZoom.larger(currentColumns) else if (size < reference * 0.75f) GridZoom.smaller(currentColumns) else null
                    if (next != null) {
                        reference = size
                        control.keepInPlace(current.calculateCentroid())
                        haptics.performHapticFeedback(HapticFeedbackType.SegmentTick)
                        currentOnColumns(next)
                    }
                }
                // Once zooming has begun, a remaining finger must not scroll or open a photo.
                if (reference != 0f) current.changes.forEach { it.consume() }
                if (current.changes.none { it.pressed }) break
            }
        }
    }
}

private class DragSelection(private val control: GridControl, private val selection: Selection, private val start: Int) {
    private val before = selection.ids
    private val isRemoving = selection.isActive && idOf(start) in before
    private var last = -1

    init {
        select(start)
    }

    fun moveTo(finger: Offset) {
        control.nearestPhoto(finger)?.let(::select)
    }

    private fun idOf(index: Int) = control.list?.photos?.getOrNull(index)?.id

    private fun select(end: Int) {
        if (end == last) return
        last = end
        val ids = (minOf(start, end)..maxOf(start, end)).mapNotNull(::idOf)
        selection.set(if (isRemoving) before - ids.toSet() else before + ids)
    }
}

@Composable
private fun SectionHeader(section: Section, grouping: Grouping, list: PhotoList, selection: Selection, height: Dp) {
    val title = if (grouping == Grouping.DAY) DateText.day(section.start) else DateText.month(section.start)
    val isSelected by remember(section, list) {
        derivedStateOf {
            val ids = selection.ids
            ids.size >= section.count && list.photos.subList(section.from, section.to).all { it.id in ids }
        }
    }
    Row(Modifier.fillMaxWidth().height(height).padding(start = 16.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(
            buildAnnotatedString {
                append(title)
                withStyle(SpanStyle(color = Palette.muted, fontWeight = FontWeight.Normal)) { append("  " + NumberFormat.getInstance().format(section.count)) }
            },
            style = brand(16, FontWeight.SemiBold), maxLines = if (height > 48.dp) 2 else 1, overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f).semantics { heading() },
        )
        val label = stringResource(if (isSelected) R.string.section_deselect else R.string.section_select, title)
        IconButton({ selection.toggle(list.photos.subList(section.from, section.to).map { it.id }) }, Modifier.size(48.dp).semantics { contentDescription = label }) {
            CheckMark(isSelected, if (isSelected) Palette.ink else Palette.muted)
        }
    }
}

@Composable
private fun PhotoCell(photo: Photo, side: Dp, columns: Int, selection: Selection, onOpen: () -> Unit) {
    val context = LocalContext.current
    val isSelecting = selection.isActive
    val isSelected by remember(photo.id) { derivedStateOf { photo.id in selection.ids } }
    val label = remember(photo) { DateText.spoken(photo, context) }
    val openLabel = stringResource(R.string.open)
    val selectLabel = stringResource(R.string.select)
    val image = rememberThumbnail(photo, side)
    Box(
        Modifier.fillMaxWidth().height(side).background(Palette.pale)
            .clickable(onClickLabel = if (isSelecting) selectLabel else openLabel, role = if (isSelecting) Role.Checkbox else Role.Button) {
                if (selection.isActive) selection.toggle(listOf(photo.id)) else onOpen()
            }
            .semantics {
                contentDescription = label
                if (isSelecting) selected = isSelected
                onLongClick(selectLabel) {
                    selection.toggle(listOf(photo.id))
                    true
                }
            },
    ) {
        if (image != null) Image(image, null, Modifier.fillMaxSize().alpha(if (isSelecting && isSelected) 0.6f else 1f), contentScale = ContentScale.Crop)
        if (columns < 6) {
            if (photo.isFavorite) Badge(Modifier.align(Alignment.BottomStart)) { Icon(Icons.heartFilled, null, Modifier.size(12.dp), tint = Color.White) }
            if (photo.isVideo) Badge(Modifier.align(Alignment.BottomEnd)) { Text(DateText.duration(photo.durationMs), style = brand(12, FontWeight.SemiBold), color = Color.White, maxLines = 1) }
        }
        if (isSelecting) {
            CheckMark(isSelected, if (isSelected) Palette.ink else Color.White, Modifier.align(Alignment.TopEnd).padding(if (columns < 6) 6.dp else 2.dp), isOnPhoto = true)
        }
    }
}

@Composable
private fun Badge(modifier: Modifier, content: @Composable () -> Unit) {
    Box(modifier.padding(5.dp).background(Color(0xBF101114), RoundedCornerShape(9.dp)).padding(horizontal = 6.dp, vertical = 2.dp)) { content() }
}

@Composable
private fun CheckMark(isOn: Boolean, color: Color, modifier: Modifier = Modifier, isOnPhoto: Boolean = false) {
    val circle = modifier.size(22.dp)
    if (isOn) {
        Box(circle.background(color, CircleShape), contentAlignment = Alignment.Center) { Icon(Icons.check, null, Modifier.size(18.dp), tint = Palette.background) }
    } else {
        Box(circle.background(if (isOnPhoto) Color(0x59000000) else Color.Transparent, CircleShape).border(1.8.dp, color, CircleShape))
    }
}

/** The handle on the right edge that jumps through time. */
@Composable
private fun ScrubHandle(control: GridControl, geometry: GridGeometry, list: PhotoList, track: Int, modifier: Modifier) {
    val scope = rememberCoroutineScope()
    val isExploring by rememberExploring()
    var isScrubbing by remember { mutableStateOf(false) }
    var isVisible by remember { mutableStateOf(false) }
    val position by remember(geometry) { derivedStateOf { control.position(geometry) } }
    var first by remember { mutableStateOf(true) }
    LaunchedEffect(position, isScrubbing) {
        if (first) {
            first = false
            return@LaunchedEffect
        }
        isVisible = true
        if (isScrubbing) return@LaunchedEffect
        delay(1_400)
        isVisible = false
    }
    val month by remember(geometry, track) {
        derivedStateOf {
            // What the handle points at: the first row at the beginning and the last one at the end.
            val y = position + (position.toDouble() / control.scrollable.coerceAtLeast(1) * track).toLong()
            val section = geometry.sections.getOrNull(geometry.sectionAt(y))
            Timeline.sectionOf(section?.from ?: 0, list.months).coerceAtLeast(0)
        }
    }
    val handle = with(LocalDensity.current) { HANDLE_HEIGHT.roundToPx() }
    val travel = (track - handle).coerceAtLeast(1)
    val label = stringResource(R.string.jump)
    val text = list.months.getOrNull(month)?.start?.let(DateText::monthAndYear).orEmpty()
    AnimatedVisibility(
        isVisible || isExploring, enter = fadeIn(), exit = fadeOut(),
        modifier = modifier.offset { IntOffset(0, (position.toFloat() / control.scrollable * travel).roundToInt().coerceIn(0, travel)) },
    ) {
        Row(
            Modifier.height(HANDLE_HEIGHT).clip(RoundedCornerShape(topStart = 24.dp, bottomStart = 24.dp)).background(Palette.ink)
                .pointerInput(geometry, travel) {
                    var y = 0f
                    detectVerticalDragGestures(
                        onDragStart = {
                            isScrubbing = true
                            y = position.toFloat() / control.scrollable * travel
                        },
                        onDragEnd = { isScrubbing = false },
                        onDragCancel = { isScrubbing = false },
                    ) { change, amount ->
                        change.consume()
                        y = (y + amount).coerceIn(0f, travel.toFloat())
                        control.jump(geometry, (y.toDouble() / travel * control.scrollable).toLong())
                    }
                }
                .semantics(mergeDescendants = true) {
                    contentDescription = label
                    stateDescription = text
                    val last = list.months.size - 1
                    progressBarRangeInfo = ProgressBarRangeInfo(month.toFloat(), 0f..last.coerceAtLeast(1).toFloat(), (last - 1).coerceAtLeast(0))
                    setProgress { target ->
                        val chosen = list.months.getOrNull(target.roundToInt()) ?: return@setProgress false
                        val section = Timeline.sectionOf(chosen.from, geometry.sections)
                        scope.launch { control.jump(geometry, geometry.topOfHeader(section)) }
                        true
                    }
                }
                .padding(start = 18.dp, end = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(text, style = brand(16, FontWeight.SemiBold), color = Palette.background, maxLines = 1)
            Icon(Icons.upDown, null, Modifier.size(20.dp), tint = Palette.background)
        }
    }
}

/** With TalkBack the handle stays, because nobody can find something that disappears. */
@Composable
private fun rememberExploring() = LocalContext.current.getSystemService(AccessibilityManager::class.java).let { manager ->
    produceState(manager.isTouchExplorationEnabled, manager) {
        val listener = AccessibilityManager.TouchExplorationStateChangeListener { value = it }
        manager.addTouchExplorationStateChangeListener(listener)
        awaitDispose { manager.removeTouchExplorationStateChangeListener(listener) }
    }
}
