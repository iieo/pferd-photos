package photos.app.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.Hyphens
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import photos.app.R
import photos.app.data.Photo

@Composable
fun ScreenHeader(title: String, trailing: @Composable RowScope.() -> Unit = {}) {
    Row(Modifier.fillMaxWidth().heightIn(min = 60.dp).padding(start = 16.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(
            title, style = brand(32, FontWeight.Bold), maxLines = 1, softWrap = false,
            autoSize = TextAutoSize.StepBased(minFontSize = 18.sp, maxFontSize = 32.sp),
            modifier = Modifier.weight(1f).semantics { heading() },
        )
        trailing()
    }
}

/** Title in the middle of a screen that was opened from another one. */
@Composable
fun SmallHeader(title: String, onBack: () -> Unit, isClose: Boolean = false, trailing: @Composable RowScope.() -> Unit = {}) {
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        IconAction(if (isClose) Icons.close else Icons.back, stringResource(if (isClose) R.string.close else R.string.back), onBack)
        Text(title, style = brand(20, FontWeight.SemiBold).copy(hyphens = Hyphens.Auto), maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f).padding(horizontal = 4.dp).semantics { heading() })
        trailing()
    }
}

@Composable
fun IconAction(icon: ImageVector, label: String, onClick: () -> Unit, modifier: Modifier = Modifier, isEnabled: Boolean = true) {
    IconButton(onClick, modifier.size(48.dp), enabled = isEnabled) { Icon(icon, label) }
}

@Composable
fun SectionTitle(text: String, modifier: Modifier = Modifier, trailing: @Composable () -> Unit = {}) {
    Row(modifier.fillMaxWidth().heightIn(min = 48.dp).padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(text, style = brand(19, FontWeight.SemiBold), modifier = Modifier.weight(1f).semantics { heading() })
        trailing()
    }
}

/** Icon, name and value on one line that leads somewhere. */
@Composable
fun NavigationRow(icon: ImageVector, title: String, value: String = "", hint: String = "", onClick: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = onClick).heightIn(min = 52.dp).padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Icon(icon, null, Modifier.size(24.dp))
        Column(Modifier.weight(1f)) {
            Text(title, style = brand(16, FontWeight.Medium))
            if (hint.isNotEmpty()) Text(hint, style = brand(14), color = Palette.muted)
        }
        if (value.isNotEmpty()) Text(value, style = brand(15), color = Palette.muted)
        Icon(Icons.forward, null, Modifier.size(18.dp), tint = Palette.muted)
    }
}

@Composable
fun Line(modifier: Modifier = Modifier) = HorizontalDivider(modifier, color = Palette.line)

@Composable
fun PrimaryButton(text: String, onClick: () -> Unit, modifier: Modifier = Modifier, isEnabled: Boolean = true) {
    Button(onClick, modifier.heightIn(min = 52.dp), enabled = isEnabled, contentPadding = PaddingValues(horizontal = 28.dp, vertical = 12.dp)) {
        Text(text, style = brand(17, FontWeight.SemiBold), textAlign = TextAlign.Center)
    }
}

@Composable
fun EmptyMessage(icon: ImageVector, title: String, modifier: Modifier = Modifier, message: String = "", action: @Composable ColumnScope.() -> Unit = {}) {
    Column(
        modifier.fillMaxWidth().padding(horizontal = 32.dp, vertical = 24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Icon(icon, null, Modifier.size(44.dp), tint = Palette.muted)
        Text(title, style = brand(20, FontWeight.SemiBold), textAlign = TextAlign.Center, modifier = Modifier.semantics { heading() })
        if (message.isNotEmpty()) Text(message, style = brand(16), color = Palette.muted, textAlign = TextAlign.Center, modifier = Modifier.widthIn(max = 420.dp))
        action()
    }
}

/** Shows [content] in the middle, scrollable when large text needs more room than the screen has. */
@Composable
fun Centered(content: @Composable () -> Unit) {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(bottom = 90.dp)) { content() }
    }
}

/** A preview that fills the space it is given. Decorative, whatever contains it has the description. */
@Composable
fun Thumbnail(photo: Photo?, side: Dp, modifier: Modifier = Modifier) {
    val image: ImageBitmap? = rememberThumbnail(photo, side)
    Box(modifier.background(Palette.pale), contentAlignment = Alignment.Center) {
        if (image != null) {
            Image(image, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
        } else if (photo == null) {
            Icon(Icons.picture, null, tint = Palette.muted)
        }
    }
}

class ActionItem(val icon: ImageVector, val label: String, val isOn: Boolean? = null, val onClick: () -> Unit)

@Composable
fun ActionBar(items: List<ActionItem>, modifier: Modifier = Modifier, isEnabled: Boolean = true) {
    Row(modifier.fillMaxWidth().padding(horizontal = 4.dp)) {
        for (item in items) {
            val tint = if (isEnabled) Palette.ink else Palette.ink.copy(alpha = 0.38f)
            Column(
                Modifier.weight(1f).clickable(enabled = isEnabled, role = Role.Button, onClick = item.onClick)
                    .semantics(mergeDescendants = true) { if (item.isOn != null) selected = item.isOn }
                    .heightIn(min = 60.dp).padding(vertical = 8.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Icon(item.icon, null, Modifier.size(24.dp), tint = tint)
                Text(
                    item.label, style = brand(12, FontWeight.Medium), color = tint, maxLines = 1, softWrap = false,
                    autoSize = TextAutoSize.StepBased(minFontSize = 9.sp, maxFontSize = 12.sp),
                    modifier = Modifier.padding(horizontal = 2.dp).semantics { contentDescription = item.label },
                )
            }
        }
    }
}

@Composable
fun RoundIcon(icon: ImageVector, modifier: Modifier = Modifier) {
    Box(modifier.size(36.dp).background(Palette.pale, CircleShape), contentAlignment = Alignment.Center) { Icon(icon, null, Modifier.size(20.dp)) }
}

@Composable
fun PlainButton(text: String, onClick: () -> Unit, modifier: Modifier = Modifier, isEnabled: Boolean = true) {
    TextButton(onClick, modifier.heightIn(min = 48.dp), enabled = isEnabled) { Text(text, style = brand(16, FontWeight.SemiBold)) }
}

@Composable
fun Space(size: Dp) = Spacer(Modifier.size(size))
