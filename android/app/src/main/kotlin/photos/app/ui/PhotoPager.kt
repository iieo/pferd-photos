package photos.app.ui

import android.view.ViewGroup
import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.annotation.OptIn
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.compose.LifecycleStartEffect
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.ui.PlayerView
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import photos.app.PhotosModel
import photos.app.R
import photos.app.Route
import photos.app.Viewer
import photos.app.data.DeviceEdits
import photos.app.data.Photo
import photos.app.data.PhotoSource
import kotlin.math.abs
import kotlin.math.roundToInt

private const val LARGEST_ZOOM = 5f
private const val SCREEN_PIXELS = 2048
private const val ZOOM_PIXELS = 4096

/** One photo after the other. Pulling a photo up shows its information. */
@Composable
fun PhotoPager(model: PhotosModel, viewer: Viewer) {
    val photos = viewer.photos
    val pager = rememberPagerState(photos.indexOfFirst { it.id == viewer.startId }.coerceAtLeast(0)) { viewer.photos.size }
    val photo = photos[pager.currentPage.coerceIn(0, photos.size - 1)]
    var isImmersive by rememberSaveable { mutableStateOf(false) }
    var showsSheet by rememberSaveable { mutableStateOf(false) }
    var isZoomed by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val window = LocalWindowInfo.current
    // In landscape and with very large text there is no room next to the photo, a sheet opens instead.
    val usesPanel = with(LocalDensity.current) { window.containerSize.height.toDp() >= 480.dp && fontScale <= 1.5f }

    LaunchedEffect(pager.currentPage) { isZoomed = false }
    SystemBars(isHidden = isImmersive)

    BoxWithConstraints(Modifier.fillMaxSize().background(if (isImmersive) Color.Black else Palette.background).testTag("pager")) {
        val panel = remember { InfoPanel() }
        panel.full = with(LocalDensity.current) { minOf(420.dp, maxHeight * 0.48f).toPx() }
        if (!usesPanel) panel.reset()

        fun showInfo() {
            isImmersive = false
            if (usesPanel) scope.launch { panel.settle(open = true) } else showsSheet = true
        }

        BackHandler {
            when {
                panel.isOpen -> scope.launch { panel.settle(open = false) }
                else -> model.viewer = null
            }
        }

        Column(if (isImmersive) Modifier.fillMaxSize() else Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing)) {
            if (!isImmersive) PagerHeader(model, viewer, photo, ::showInfo)
            HorizontalPager(
                pager,
                key = { viewer.photos.getOrNull(it)?.id ?: it },
                pageSpacing = 16.dp,
                userScrollEnabled = !isZoomed,
                modifier = Modifier.weight(1f).clipToBounds().verticalDrag(
                    isEnabled = !isZoomed && !isImmersive,
                    onDrag = { if (usesPanel) scope.launch { panel.dragBy(-it) } },
                    onEnd = { distance, velocity ->
                        if (usesPanel) scope.launch { panel.release(-velocity) } else if (distance < 0) showsSheet = true
                    },
                ),
            ) { index ->
                val page = viewer.photos.getOrNull(index) ?: return@HorizontalPager
                val isCurrent = pager.settledPage == index
                if (page.isVideo) {
                    VideoPage(page, model.source, isCurrent, ::showInfo)
                } else {
                    PhotoPage(page, model.source, isCurrent, onZoomed = { isZoomed = it }, onInfo = ::showInfo) {
                        if (panel.isOpen) scope.launch { panel.settle(open = false) } else isImmersive = !isImmersive
                    }
                }
            }
            if (!isImmersive) {
                if (viewer.route == Route.Trash) TrashBar(model, listOf(photo)) else PhotoBar(model, photo)
                if (panel.isVisible) {
                    Box(
                        Modifier.fillMaxWidth().clipToBounds()
                            .layout { measurable, constraints ->
                                val full = panel.full.roundToInt()
                                val content = measurable.measure(constraints.copy(minHeight = full, maxHeight = full))
                                layout(content.width, panel.height.value.roundToInt().coerceIn(0, full)) { content.place(0, 0) }
                            }
                            .nestedScroll(remember(panel) { panel.scrolling }),
                    ) { DetailsList(photo, model) }
                }
            }
        }
        if (showsSheet) Sheet(onClose = { showsSheet = false }) { DetailsList(photo, model) }
    }
}

/** The information below the photo. Follows the finger, then opens or closes completely. */
private class InfoPanel {
    val height = Animatable(0f)
    var full = 0f
    var isOpen by mutableStateOf(false)
        private set
    val isVisible get() = isOpen || height.value > 0f

    suspend fun dragBy(pixels: Float) = height.snapTo((height.value + pixels).coerceIn(0f, full))

    suspend fun release(velocity: Float) = settle(
        when {
            velocity > 600 -> true
            velocity < -600 -> false
            isOpen -> height.value > full * 0.75f
            else -> height.value > full * 0.25f
        },
    )

    suspend fun settle(open: Boolean) {
        isOpen = open
        height.animateTo(if (open) full else 0f)
    }

    fun reset() {
        isOpen = false
    }

    /** Pulling the list down at its beginning closes the panel. */
    val scrolling = object : NestedScrollConnection {
        private var pulled = 0f

        override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
            pulled = if (source == NestedScrollSource.UserInput && available.y > 0) pulled + available.y else 0f
            return Offset.Zero
        }

        override suspend fun onPreFling(available: Velocity): Velocity {
            if (pulled > full * 0.12f) settle(open = false)
            pulled = 0f
            return Velocity.Zero
        }
    }
}

/** Takes only clearly vertical movements, so swiping between photos and the video controls keep working. */
@Composable
private fun Modifier.verticalDrag(isEnabled: Boolean, onDrag: (Float) -> Unit, onEnd: (distance: Float, velocity: Float) -> Unit): Modifier {
    val enabled by rememberUpdatedState(isEnabled)
    val drag by rememberUpdatedState(onDrag)
    val end by rememberUpdatedState(onEnd)
    return pointerInput(Unit) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
            if (!enabled) return@awaitEachGesture
            val velocity = VelocityTracker()
            var isDragging = false
            var total = Offset.Zero
            while (true) {
                val event = awaitPointerEvent(PointerEventPass.Initial)
                val change = event.changes.firstOrNull { it.id == down.id } ?: break
                if (!isDragging && event.changes.size > 1) break
                val step = change.positionChange()
                total += step
                // The photo moves while it is dragged, only the sum of the steps is steady.
                velocity.addPosition(change.uptimeMillis, total)
                if (!isDragging) {
                    if (abs(total.x) > viewConfiguration.touchSlop && abs(total.x) * 1.5f >= abs(total.y)) break
                    isDragging = abs(total.y) > viewConfiguration.touchSlop && abs(total.y) > abs(total.x) * 1.5f
                }
                if (isDragging) {
                    drag(step.y)
                    change.consume()
                }
                if (!change.pressed) break
            }
            if (isDragging) end(total.y, velocity.calculateVelocity().y)
        }
    }
}

@Composable
private fun SystemBars(isHidden: Boolean) {
    val window = LocalActivity.current?.window ?: return
    DisposableEffect(isHidden) {
        val bars = WindowCompat.getInsetsController(window, window.decorView)
        bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        if (isHidden) bars.hide(WindowInsetsCompat.Type.systemBars()) else bars.show(WindowInsetsCompat.Type.systemBars())
        onDispose { bars.show(WindowInsetsCompat.Type.systemBars()) }
    }
}

@Composable
private fun PagerHeader(model: PhotosModel, viewer: Viewer, photo: Photo, onInfo: () -> Unit) {
    var isOpen by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        IconAction(Icons.back, stringResource(R.string.back), { model.viewer = null })
        Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
            Text(DateText.fullDay(photo), style = brand(16, FontWeight.SemiBold), textAlign = TextAlign.Center, modifier = Modifier.semantics { heading() })
            Text(DateText.time(photo, LocalContext.current), style = brand(14), color = Palette.muted)
        }
        Box {
            IconAction(Icons.more, stringResource(R.string.more), { isOpen = true })
            DropdownMenu(isOpen, { isOpen = false }) {
                DropdownMenuItem({ Text(stringResource(R.string.info)) }, { isOpen = false; onInfo() }, leadingIcon = { Icon(Icons.info, null) })
                if (viewer.route != Route.Trash && viewer.route !is Route.InAlbum) {
                    val album = model.library?.albums?.firstOrNull { it.id == photo.albumId }
                    if (album != null) {
                        DropdownMenuItem(
                            { Text(stringResource(R.string.show_album, album.title)) },
                            { isOpen = false; model.show(album) },
                            leadingIcon = { Icon(Icons.album, null) },
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun PhotoBar(model: PhotosModel, photo: Photo) {
    val photos = listOf(photo)
    ActionBar(
        listOfNotNull(
            ActionItem(Icons.share, stringResource(R.string.share)) { model.actions.share(photos) },
            if (DeviceEdits.isSupported) ActionItem(if (photo.isFavorite) Icons.heartFilled else Icons.heart, stringResource(R.string.favorite), isOn = photo.isFavorite) { model.actions.toggleFavorite(photos) } else null,
            if (DeviceEdits.isSupported) ActionItem(Icons.albumAdd, stringResource(R.string.album)) { model.actions.choosingAlbumFor = photos } else null,
            ActionItem(Icons.trash, stringResource(R.string.delete)) { model.actions.delete(photos) },
        ),
    )
}

@Composable
fun TrashBar(model: PhotosModel, photos: List<Photo>) {
    ActionBar(
        listOf(
            ActionItem(Icons.restore, stringResource(R.string.restore)) { model.actions.restore(photos) },
            ActionItem(Icons.trash, stringResource(R.string.delete_forever)) { model.actions.deleteForever(photos) },
        ),
        isEnabled = photos.isNotEmpty(),
    )
}

@Composable
private fun PhotoPage(photo: Photo, source: PhotoSource, isCurrent: Boolean, onZoomed: (Boolean) -> Unit, onInfo: () -> Unit, onTap: () -> Unit) {
    val thumbnails = LocalThumbnails.current
    var image by remember(photo.id) { mutableStateOf<ImageBitmap?>(thumbnails.anyCached(photo)?.asImageBitmap()) }
    var hasFailed by remember(photo.id) { mutableStateOf(false) }
    var scale by remember(photo.id) { mutableFloatStateOf(1f) }
    var offset by remember(photo.id) { mutableStateOf(Offset.Zero) }
    val isLarge = scale > 1f

    LaunchedEffect(photo.id) {
        try {
            image = source.image(photo, SCREEN_PIXELS).asImageBitmap()
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            hasFailed = image == null
        }
    }
    LaunchedEffect(photo.id, isLarge, isCurrent) {
        onZoomed(isLarge)
        if (!isCurrent) {
            scale = 1f
            offset = Offset.Zero
        } else if (isLarge && maxOf(photo.width, photo.height) > SCREEN_PIXELS) {
            try {
                image = source.image(photo, ZOOM_PIXELS).asImageBitmap()
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                // The smaller version is already visible.
            }
        }
    }

    val context = LocalContext.current
    val label = remember(photo) { DateText.spoken(photo, context) }
    val infoLabel = stringResource(R.string.info)
    val currentTap by rememberUpdatedState(onTap)
    Box(
        Modifier.fillMaxSize()
            .pointerInput(photo.id) {
                fun fit(new: Offset, scale: Float): Offset {
                    val edge = Offset(size.width * (scale - 1) / 2, size.height * (scale - 1) / 2)
                    return Offset(new.x.coerceIn(-edge.x, edge.x), new.y.coerceIn(-edge.y, edge.y))
                }

                fun zoom(factor: Float, around: Offset, move: Offset) {
                    val next = (scale * factor).coerceIn(1f, LARGEST_ZOOM)
                    val center = around - Offset(size.width / 2f, size.height / 2f)
                    offset = fit(center - (center - offset) * (next / scale) + move, next)
                    scale = next
                }
                coroutineScope {
                    // At once, otherwise the first tap on a new photo is over before anybody listens.
                    launch(start = CoroutineStart.UNDISPATCHED) {
                        detectTapGestures(
                            onDoubleTap = { if (scale > 1f) { scale = 1f; offset = Offset.Zero } else zoom(2.5f, it, Offset.Zero) },
                            onTap = { currentTap() },
                        )
                    }
                    awaitEachGesture {
                        awaitFirstDown(requireUnconsumed = false)
                        var moved = Offset.Zero
                        do {
                            val event = awaitPointerEvent()
                            moved += event.calculatePan()
                            val isPinch = event.changes.count { it.pressed } > 1
                            if (isPinch || scale > 1f && moved.getDistance() > viewConfiguration.touchSlop) {
                                zoom(event.calculateZoom(), event.calculateCentroid().takeIf { it != Offset.Unspecified } ?: Offset.Zero, event.calculatePan())
                                event.changes.forEach { if (it.positionChange() != Offset.Zero) it.consume() }
                            }
                        } while (event.changes.any { it.pressed })
                    }
                }
            }
            .semantics {
                role = Role.Image
                contentDescription = label
                customActions = listOf(CustomAccessibilityAction(infoLabel) { onInfo(); true })
            },
        contentAlignment = Alignment.Center,
    ) {
        image?.let {
            Image(
                it, null, contentScale = ContentScale.Fit,
                modifier = Modifier.fillMaxSize().graphicsLayer {
                    scaleX = scale
                    scaleY = scale
                    translationX = offset.x
                    translationY = offset.y
                },
            )
        }
        if (hasFailed) EmptyMessage(Icons.picture, stringResource(R.string.photo_failed))
    }
}

private val DECODING_ERRORS = PlaybackException.ERROR_CODE_DECODER_INIT_FAILED..PlaybackException.ERROR_CODE_DECODING_RESOURCES_RECLAIMED

@UnstableApi
private val SOFTWARE_FIRST = MediaCodecSelector { type, isSecure, isTunneled ->
    MediaCodecSelector.DEFAULT.getDecoderInfos(type, isSecure, isTunneled).sortedBy { it.hardwareAccelerated }
}

@OptIn(UnstableApi::class)
@Composable
private fun VideoPage(photo: Photo, source: PhotoSource, isCurrent: Boolean, onInfo: () -> Unit) {
    val context = LocalContext.current
    val label = remember(photo) { DateText.spoken(photo, context) }
    val infoLabel = stringResource(R.string.info)
    var isPlaying by rememberSaveable(photo.id) { mutableStateOf(false) }
    var hasFailed by remember(photo.id) { mutableStateOf(false) }
    LaunchedEffect(isCurrent) { if (!isCurrent) isPlaying = false }

    Box(
        Modifier.fillMaxSize().semantics {
            contentDescription = label
            customActions = listOf(CustomAccessibilityAction(infoLabel) { onInfo(); true })
        },
        contentAlignment = Alignment.Center,
    ) {
        if (!isPlaying) {
            val poster = LocalThumbnails.current.let { rememberThumbnail(photo, 256.dp) ?: it.anyCached(photo)?.asImageBitmap() }
            if (poster != null) Image(poster, null, Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
            FilledIconButton(
                { isPlaying = true }, Modifier.size(72.dp), shape = CircleShape,
                colors = IconButtonDefaults.filledIconButtonColors(containerColor = Color(0xB3000000), contentColor = Color.White),
            ) { Icon(Icons.play, stringResource(R.string.video_play), Modifier.size(32.dp)) }
        } else if (hasFailed) {
            EmptyMessage(Icons.video, stringResource(R.string.photo_failed))
        } else {
            var usesSoftware by remember(photo.id) { mutableStateOf(false) }
            val player = remember(photo.id, usesSoftware) {
                val renderers = DefaultRenderersFactory(context).setEnableDecoderFallback(true)
                if (usesSoftware) renderers.setMediaCodecSelector(SOFTWARE_FIRST)
                ExoPlayer.Builder(context, renderers).setHandleAudioBecomingNoisy(true).build().apply {
                    setMediaItem(MediaItem.fromUri(source.video(photo)))
                    addListener(object : Player.Listener {
                        override fun onPlayerError(error: PlaybackException) {
                            // Some hardware decoders give up on files that are fine.
                            if (usesSoftware || error.errorCode !in DECODING_ERRORS) hasFailed = true else usesSoftware = true
                        }
                    })
                    prepare()
                    play()
                }
            }
            DisposableEffect(player) { onDispose { player.release() } }
            LifecycleStartEffect(player) { onStopOrDispose { player.pause() } }
            AndroidView(
                factory = {
                    PlayerView(it).apply {
                        layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
                        setShutterBackgroundColor(android.graphics.Color.TRANSPARENT)
                        setShowNextButton(false)
                        setShowPreviousButton(false)
                        controllerAutoShow = false
                    }
                },
                update = { it.player = player },
                modifier = Modifier.fillMaxSize(),
            )
        }
    }
}
