package photos.app.ui

import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.systemBars
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import photos.app.PhotosModel
import photos.app.PhotosModel.Access
import photos.app.R
import photos.app.Tab

/** Room that lists leave at their end for the floating bar. */
val BAR_SPACE = 88.dp

@Composable
fun RootScreen(model: PhotosModel, askForAccess: () -> Unit) {
    CompositionLocalProvider(
        LocalContentColor provides Palette.ink,
        LocalThumbnails provides remember(model) { Thumbnails(model.source) },
    ) {
        Box(Modifier.fillMaxSize().background(Palette.background)) {
            if (!model.canRead) {
                WelcomeScreen(model.access, askForAccess)
                return@Box
            }
            val viewer = model.viewer
            when {
                viewer != null -> key(viewer) { PhotoPager(model, viewer) }
                model.showsAbout -> AboutScreen(onBack = { model.showsAbout = false })
                model.showsMenu -> MenuScreen(model, askForAccess)
                else -> Tabs(model, askForAccess)
            }
            ActionsHost(model)
        }
    }
}

@Composable
private fun Tabs(model: PhotosModel, askForAccess: () -> Unit) {
    val states = rememberSaveableStateHolder()
    val path = if (model.tab == Tab.PHOTOS) emptyList() else model.path(model.tab)
    BackHandler(enabled = model.selection.isActive || path.isNotEmpty() || model.tab != Tab.PHOTOS) {
        when {
            model.selection.isActive -> model.selection.clear()
            path.isNotEmpty() -> model.leave(model.tab)
            else -> model.tab = Tab.PHOTOS
        }
    }
    Box(Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal))) {
        val route = path.lastOrNull()
        val key = model.tab.name + (route?.let { " $it" } ?: "")
        states.SaveableStateProvider(key) {
            when {
                route != null -> RouteScreen(model, route)
                model.tab == Tab.PHOTOS -> TimelineScreen(model, askForAccess)
                model.tab == Tab.ALBUMS -> AlbumsScreen(model)
                else -> SearchScreen(model)
            }
        }
        if (!model.selection.isActive && route == null) TabBar(model, Modifier.align(Alignment.BottomCenter))
    }
}

@Composable
private fun TabBar(model: PhotosModel, modifier: Modifier) {
    val label = stringResource(R.string.sections)
    Row(
        modifier.windowInsetsPadding(WindowInsets.systemBars.only(WindowInsetsSides.Bottom)).padding(horizontal = 14.dp).padding(bottom = 10.dp)
            .widthIn(max = 460.dp).fillMaxWidth()
            .shadow(10.dp, CircleShape).background(Palette.sheet, CircleShape).border(1.dp, Palette.line, CircleShape).padding(6.dp)
            .selectableGroup().semantics { contentDescription = label },
    ) {
        for (tab in Tab.entries) {
            val isSelected = model.tab == tab
            val name = stringResource(
                when (tab) {
                    Tab.PHOTOS -> R.string.photos
                    Tab.ALBUMS -> R.string.albums
                    Tab.SEARCH -> R.string.search
                },
            )
            Box(
                Modifier.weight(1f).clip(CircleShape).background(if (isSelected) Palette.pale else Palette.sheet)
                    .selectable(isSelected, role = Role.Tab) { model.tab = tab }.heightIn(min = 48.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    name, style = brand(15, if (isSelected) FontWeight.SemiBold else FontWeight.Medium), maxLines = 1, softWrap = false,
                    autoSize = TextAutoSize.StepBased(minFontSize = 11.sp, maxFontSize = 15.sp), modifier = Modifier.padding(horizontal = 6.dp),
                )
            }
        }
    }
}

@Composable
fun MenuButton(model: PhotosModel) {
    val label = stringResource(R.string.menu_open)
    IconButton({ model.showsMenu = true }, Modifier.semantics { contentDescription = label }) { RoundIcon(Icons.person) }
}

@Composable
private fun WelcomeScreen(access: Access, askForAccess: () -> Unit) {
    val context = LocalContext.current
    Column(Modifier.fillMaxSize().safeDrawingPadding(), horizontalAlignment = Alignment.CenterHorizontally) {
        Column(
            Modifier.weight(1f).widthIn(max = 520.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp).padding(top = 72.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Text(
                stringResource(if (access == Access.UNKNOWN) R.string.welcome_title else R.string.denied_title),
                style = brand(34, FontWeight.Bold), modifier = Modifier.semantics { heading() },
            )
            Text(
                stringResource(
                    when (access) {
                        Access.DENIED -> R.string.denied_text
                        Access.BLOCKED -> R.string.blocked_text
                        else -> R.string.welcome_text
                    },
                ),
                style = brand(18), color = Palette.muted,
            )
        }
        val isBlocked = access == Access.BLOCKED
        PrimaryButton(
            stringResource(if (isBlocked) R.string.settings_open else if (access == Access.DENIED) R.string.allow else R.string.next),
            onClick = {
                if (isBlocked) {
                    context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)))
                } else {
                    askForAccess()
                }
            },
            modifier = Modifier.padding(24.dp),
        )
    }
}
