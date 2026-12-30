package photos.app.ui

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.Settings
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.lifecycle.compose.LifecycleResumeEffect
import photos.app.BuildConfig
import photos.app.PhotosModel
import photos.app.R
import photos.app.data.GridZoom

@Composable
fun MenuScreen(model: PhotosModel, askForAccess: () -> Unit) {
    val context = LocalContext.current
    BackHandler { model.showsMenu = false }
    Column(Modifier.fillMaxSize().safeDrawingPadding(), horizontalAlignment = Alignment.CenterHorizontally) {
        ScreenHeader(stringResource(R.string.menu)) { IconAction(Icons.close, stringResource(R.string.close), { model.showsMenu = false }) }
        Column(Modifier.widthIn(max = 640.dp).fillMaxSize().verticalScroll(rememberScrollState()).padding(bottom = 24.dp)) {
            BackupState()
            SectionTitle(stringResource(R.string.view), Modifier.padding(top = 10.dp))
            PhotoSizeRow(model)
            SectionTitle(stringResource(R.string.access), Modifier.padding(top = 10.dp))
            val isAll = model.access == PhotosModel.Access.ALL
            NavigationRow(Icons.picture, stringResource(R.string.access_photos), stringResource(if (isAll) R.string.access_all else R.string.access_some)) {
                if (isAll) {
                    context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)))
                } else {
                    askForAccess()
                }
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                var isOn by remember { mutableStateOf(MediaStore.canManageMedia(context)) }
                LifecycleResumeEffect(Unit) {
                    isOn = MediaStore.canManageMedia(context)
                    onPauseOrDispose {}
                }
                Line()
                NavigationRow(Icons.edit, stringResource(R.string.manage_media), stringResource(if (isOn) R.string.on else R.string.off), stringResource(R.string.manage_media_hint)) {
                    try {
                        context.startActivity(Intent(Settings.ACTION_REQUEST_MANAGE_MEDIA, Uri.fromParts("package", context.packageName, null)))
                    } catch (_: ActivityNotFoundException) {
                        model.actions.error = R.string.no_app
                    }
                }
            }
            SectionTitle(stringResource(R.string.app), Modifier.padding(top = 10.dp))
            NavigationRow(Icons.info, stringResource(R.string.about)) { model.showsAbout = true }
        }
    }
}

@Composable
private fun BackupState() {
    Row(
        Modifier.padding(horizontal = 16.dp, vertical = 8.dp).fillMaxWidth().background(Palette.pale, RoundedCornerShape(16.dp)).padding(16.dp).semantics(mergeDescendants = true) {},
        horizontalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Icon(Icons.noBackup, null)
        Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(stringResource(R.string.no_backup), style = brand(17, FontWeight.SemiBold))
            Text(stringResource(R.string.no_backup_text), style = brand(15), color = Palette.muted)
        }
    }
}

@Composable
private fun PhotoSizeRow(model: PhotosModel) {
    val step = GridZoom.levels.size - GridZoom.levels.indexOf(model.columns)
    val state = stringResource(R.string.photo_size_step, step, GridZoom.levels.size)
    Row(Modifier.padding(start = 16.dp, end = 8.dp, top = 4.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f).semantics(mergeDescendants = true) { stateDescription = state }) {
            Text(stringResource(R.string.photo_size), style = brand(16, FontWeight.Medium))
            Text(stringResource(R.string.photo_size_hint), style = brand(14), color = Palette.muted)
        }
        val smaller = GridZoom.smaller(model.columns)
        val larger = GridZoom.larger(model.columns)
        Row(Modifier.background(Palette.pale, RoundedCornerShape(24.dp)), verticalAlignment = Alignment.CenterVertically) {
            IconAction(Icons.minus, stringResource(R.string.smaller), { smaller?.let { model.columns = it } }, isEnabled = smaller != null)
            Text("$step", style = brand(16, FontWeight.SemiBold), modifier = Modifier.testTag("photoSize"))
            IconAction(Icons.plus, stringResource(R.string.larger), { larger?.let { model.columns = it } }, isEnabled = larger != null)
        }
    }
}

@Composable
fun AboutScreen(onBack: () -> Unit) {
    val context = LocalContext.current
    val resources = LocalResources.current
    BackHandler(onBack = onBack)
    val libraries = remember { resources.openRawResource(R.raw.licenses).bufferedReader().readLines().filter { it.isNotBlank() } }
    val apache = remember { resources.openRawResource(R.raw.license_apache).bufferedReader().readText().asParagraphs() }
    val font = remember { resources.openRawResource(R.raw.license_ofl).bufferedReader().readText().asParagraphs() }
    Column(Modifier.fillMaxSize().safeDrawingPadding()) {
        SmallHeader(stringResource(R.string.about), onBack)
        LazyColumn(Modifier.fillMaxSize().padding(horizontal = 16.dp).testTag("about"), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(stringResource(R.string.app_name), style = brand(26, FontWeight.Bold), modifier = Modifier.semantics { heading() })
                    Text(stringResource(R.string.version, BuildConfig.VERSION_NAME), style = brand(16), color = Palette.muted)
                    Text(stringResource(R.string.free_software), style = brand(16))
                    if (BuildConfig.SOURCE_URL.isNotEmpty()) {
                        PlainButton(stringResource(R.string.source_code), { context.startActivity(Intent(Intent.ACTION_VIEW, BuildConfig.SOURCE_URL.toUri())) })
                    }
                }
            }
            item { Heading(stringResource(R.string.license_libraries)) }
            items(libraries) { Text(it, style = brand(15)) }
            item { Heading("Apache License 2.0") }
            items(apache) { Text(it, style = brand(13), color = Palette.muted) }
            item { Heading(stringResource(R.string.license_font)) }
            items(font) { Text(it, style = brand(13), color = Palette.muted) }
        }
    }
}

/** The license files break their lines for a width of 80 characters. */
private fun String.asParagraphs() = split(Regex("\n\\s*\n")).map { it.trim().replace(Regex("\\s*\n\\s*"), " ") }.filter { it.isNotEmpty() }

@Composable
private fun Heading(text: String) {
    Text(text, style = brand(19, FontWeight.SemiBold), modifier = Modifier.padding(top = 14.dp).semantics { heading() })
}
