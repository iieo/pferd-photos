package photos.app.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import photos.app.R

private val light = lightColorScheme(
    primary = Color(0xFF16181D), onPrimary = Color.White,
    background = Color.White, onBackground = Color(0xFF16181D),
    surface = Color.White, onSurface = Color(0xFF16181D),
    surfaceVariant = Color(0xFFF1F2F4), onSurfaceVariant = Color(0xFF5A606B),
    surfaceContainer = Color.White, surfaceContainerLow = Color.White, surfaceContainerHigh = Color.White, surfaceContainerHighest = Color(0xFFF1F2F4),
    outline = Color(0xFF5A606B), outlineVariant = Color(0xFFE3E5E9), error = Color(0xFFB3261E),
)

private val dark = darkColorScheme(
    primary = Color(0xFFF3F4F6), onPrimary = Color(0xFF0E0F12),
    background = Color(0xFF0E0F12), onBackground = Color(0xFFF3F4F6),
    surface = Color(0xFF17181C), onSurface = Color(0xFFF3F4F6),
    surfaceVariant = Color(0xFF24262C), onSurfaceVariant = Color(0xFFA6ACB8),
    surfaceContainer = Color(0xFF17181C), surfaceContainerLow = Color(0xFF17181C), surfaceContainerHigh = Color(0xFF17181C), surfaceContainerHighest = Color(0xFF24262C),
    outline = Color(0xFFA6ACB8), outlineVariant = Color(0xFF2C2F36), error = Color(0xFFFF8F85),
)

object Palette {
    val ink @Composable get() = MaterialTheme.colorScheme.primary
    val muted @Composable get() = MaterialTheme.colorScheme.onSurfaceVariant
    val background @Composable get() = MaterialTheme.colorScheme.background
    val pale @Composable get() = MaterialTheme.colorScheme.surfaceVariant
    val line @Composable get() = MaterialTheme.colorScheme.outlineVariant
    val sheet @Composable get() = MaterialTheme.colorScheme.surface
    val danger @Composable get() = MaterialTheme.colorScheme.error
}

@OptIn(ExperimentalTextApi::class)
private fun cut(weight: FontWeight) = Font(
    R.font.bricolage_grotesque, weight,
    variationSettings = FontVariation.Settings(FontVariation.weight(weight.weight), FontVariation.Setting("opsz", 14f), FontVariation.width(100f)),
)

private val family = FontFamily(cut(FontWeight.Normal), cut(FontWeight.Medium), cut(FontWeight.SemiBold), cut(FontWeight.Bold))

fun brand(size: Int, weight: FontWeight = FontWeight.Normal) = TextStyle(
    fontFamily = family, fontWeight = weight, fontSize = size.sp, lineHeight = 1.25.em,
    letterSpacing = if (size >= 24) (-0.025).em else 0.em,
)

@Composable
fun AppTheme(content: @Composable () -> Unit) {
    MaterialTheme(
        colorScheme = if (isSystemInDarkTheme()) dark else light,
        typography = Typography(
            bodyLarge = brand(16), bodyMedium = brand(16), bodySmall = brand(14),
            labelLarge = brand(16, FontWeight.SemiBold), labelMedium = brand(14, FontWeight.Medium), labelSmall = brand(12, FontWeight.Medium),
            titleLarge = brand(20, FontWeight.SemiBold), titleMedium = brand(17, FontWeight.SemiBold),
            headlineSmall = brand(22, FontWeight.SemiBold),
        ),
        content = content,
    )
}
