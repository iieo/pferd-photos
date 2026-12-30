package photos.app.ui

import android.content.ActivityNotFoundException
import android.content.Intent
import android.text.format.Formatter
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import kotlinx.coroutines.CancellationException
import photos.app.PhotosModel
import photos.app.R
import photos.app.data.Photo
import photos.app.data.PhotoDetails
import java.util.Locale

@Composable
fun DetailsList(photo: Photo, model: PhotosModel) {
    val context = LocalContext.current
    val loaded by produceState<Result<PhotoDetails>?>(null, photo) {
        value = try {
            Result.success(model.source.details(photo))
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            Result.failure(error)
        }
    }
    val details = loaded?.getOrNull()
    Column(
        Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 12.dp).testTag("details"),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Text(stringResource(R.string.info), style = brand(19, FontWeight.SemiBold), modifier = Modifier.semantics { heading() })
        if (photo.width > 0 && photo.height > 0) Fact(stringResource(R.string.info_size), "${photo.width} × ${photo.height}")
        if (photo.isVideo) Fact(stringResource(R.string.info_length), DateText.duration(photo.durationMs))
        if (details != null) {
            Fact(stringResource(R.string.info_file), details.name)
            details.folder?.let { Fact(stringResource(R.string.info_folder), it) }
            details.bytes?.let { Fact(stringResource(R.string.info_storage), Formatter.formatShortFileSize(context, it)) }
            details.camera?.let { Fact(stringResource(R.string.info_camera), it) }
            details.location?.let { Place(it, model) }
        } else if (loaded?.isFailure == true) {
            Text(stringResource(R.string.info_failed), style = brand(16), color = Palette.muted)
        }
    }
}

@Composable
private fun Place(location: PhotoDetails.Location, model: PhotosModel) {
    val context = LocalContext.current
    Fact(stringResource(R.string.info_location), "%.4f, %.4f".format(Locale.ROOT, location.latitude, location.longitude))
    val map = remember(location) {
        val point = "%.6f,%.6f".format(Locale.ROOT, location.latitude, location.longitude)
        Intent(Intent.ACTION_VIEW, "geo:$point?q=$point".toUri())
    }
    if (remember(map) { map.resolveActivity(context.packageManager) != null }) {
        PlainButton(stringResource(R.string.info_open_map), {
            try {
                context.startActivity(map)
            } catch (_: ActivityNotFoundException) {
                model.actions.error = R.string.no_app
            }
        })
    }
}

@Composable
private fun Fact(title: String, value: String) {
    SelectionContainer {
        Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}, verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(title, style = brand(14), color = Palette.muted)
            Text(value, style = brand(16, FontWeight.Medium))
        }
    }
}
