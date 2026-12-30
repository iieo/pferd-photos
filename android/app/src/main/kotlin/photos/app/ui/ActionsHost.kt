package photos.app.ui

import android.app.Activity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.delay
import photos.app.PhotosModel
import photos.app.R

/** Everything that appears on top because of an action: questions of the system, sheets, messages. */
@Composable
fun ActionsHost(model: PhotosModel) {
    val actions = model.actions
    val context = LocalContext.current

    val system = rememberLauncherForActivityResult(ActivityResultContracts.StartIntentSenderForResult()) {
        actions.question?.answer?.complete(it.resultCode == Activity.RESULT_OK)
    }
    LaunchedEffect(actions.question) {
        val question = actions.question ?: return@LaunchedEffect
        // After turning the phone the question is still open and must not be asked twice.
        if (question.isShown) return@LaunchedEffect
        question.isShown = true
        system.launch(IntentSenderRequest.Builder(question.sender).build())
    }
    LaunchedEffect(actions.shareIntent) {
        val intent = actions.shareIntent ?: return@LaunchedEffect
        actions.shareIntent = null
        context.startActivity(intent)
    }

    actions.choosingAlbumFor?.let { photos ->
        Sheet(onClose = { actions.choosingAlbumFor = null }) { AlbumPicker(model, photos) }
    }
    actions.confirmingDelete?.let { photos ->
        AlertDialog(
            onDismissRequest = { actions.confirmingDelete = null },
            title = { Text(stringResource(R.string.delete_question)) },
            text = { Text(stringResource(R.string.delete_text)) },
            confirmButton = { TextButton({ actions.deleteForever(photos) }) { Text(stringResource(R.string.delete_forever), color = Palette.danger) } },
            dismissButton = { TextButton({ actions.confirmingDelete = null }) { Text(stringResource(R.string.cancel)) } },
        )
    }
    actions.error?.let { message ->
        AlertDialog(
            onDismissRequest = { actions.error = null },
            title = { Text(stringResource(R.string.failed)) },
            text = { Text(stringResource(message)) },
            confirmButton = { TextButton({ actions.error = null }) { Text(stringResource(R.string.ok)) } },
        )
    }
    Working(model)
    Notice(model)
}

@Composable
private fun Working(model: PhotosModel) {
    // The system covers the app with its own question.
    val work = model.actions.work.takeIf { model.actions.question == null } ?: return
    var isLong by remember(work) { mutableStateOf(false) }
    LaunchedEffect(work) {
        delay(300)
        isLong = true
    }
    if (!isLong) return
    Dialog({ work.cancel?.invoke() }, DialogProperties(dismissOnBackPress = work.cancel != null, dismissOnClickOutside = false)) {
        Column(
            Modifier.background(Palette.sheet, RoundedCornerShape(20.dp)).padding(horizontal = 28.dp).padding(top = 24.dp, bottom = if (work.cancel != null) 8.dp else 24.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            CircularProgressIndicator()
            Text(stringResource(work.text), style = brand(16, FontWeight.Medium), modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            work.cancel?.let { PlainButton(stringResource(R.string.cancel), it) }
        }
    }
}

@Composable
private fun Notice(model: PhotosModel) {
    Box(Modifier.fillMaxSize().safeDrawingPadding().padding(start = 16.dp, end = 16.dp, bottom = 84.dp), contentAlignment = Alignment.BottomCenter) {
        val notice = model.actions.notice ?: return@Box
        Row(
            Modifier.widthIn(max = 460.dp).shadow(8.dp, RoundedCornerShape(24.dp)).background(Palette.ink, RoundedCornerShape(24.dp))
                .heightIn(min = 48.dp).padding(start = 20.dp, end = if (notice.undo != null) 8.dp else 20.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                stringResource(notice.text, notice.detail), style = brand(15, FontWeight.SemiBold), color = Palette.background,
                modifier = Modifier.weight(1f, fill = false).padding(vertical = 10.dp).semantics { liveRegion = LiveRegionMode.Polite },
            )
            notice.undo?.let { undo ->
                TextButton(undo, Modifier.heightIn(min = 48.dp)) { Text(stringResource(R.string.undo), style = brand(15, FontWeight.SemiBold), color = Palette.background) }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun Sheet(onClose: () -> Unit, content: @Composable ColumnScope.() -> Unit) {
    ModalBottomSheet(
        onDismissRequest = onClose,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = Palette.sheet,
        contentColor = Palette.ink,
        dragHandle = null,
        content = content,
    )
}
