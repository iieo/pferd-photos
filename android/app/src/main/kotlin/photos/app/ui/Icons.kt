package photos.app.ui

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.unit.dp

object Icons {
    private const val HEART = "M12,20C6.5,16 3.5,12.8 3.5,9.2C3.5,6.6 5.5,4.7 7.9,4.7C9.6,4.7 11.1,5.6 12,7.1C12.9,5.6 14.4,4.7 16.1,4.7C18.5,4.7 20.5,6.6 20.5,9.2C20.5,12.8 17.5,16 12,20Z"
    private const val CIRCLE = "M3,12a9,9 0 1 0 18,0a9,9 0 1 0 -18,0Z"

    val back = icon("M14.5,5L7.5,12L14.5,19")
    val forward = icon("M9.5,6L15.5,12L9.5,18")
    val upDown = icon("M8.5,9.5L12,6L15.5,9.5M8.5,14.5L12,18L15.5,14.5")
    val close = icon("M6,6L18,18M18,6L6,18")
    val plus = icon("M12,5V19M5,12H19")
    val minus = icon("M5,12H19")
    val check = icon("M6.5,12.5L10.5,16.5L17.5,8.5")
    val search = icon("M4,10.5a6.5,6.5 0 1 0 13,0a6.5,6.5 0 1 0 -13,0ZM15.5,15.5L20,20")
    val share = icon("M12,15V3.5M8,7L12,3.5L16,7M7,10.5H5.5V20.5H18.5V10.5H17")
    val heart = icon(HEART)
    val heartFilled = icon(HEART, isFilled = true)
    val heartOff = icon("$HEART M4,4L20,20")
    val album = icon("M4,9.5H20V20H4ZM6,6.5H18M8,3.5H16")
    val albumAdd = icon("M4,9.5H20V20H4ZM6,6.5H18M8,3.5H16M12,12V17.5M9.2,14.8H14.8")
    val trash = icon("M4.5,6.5H19.5M9,6.5V4H15V6.5M6.5,6.5L7.3,20H16.7L17.5,6.5M10.3,10.5V16M13.7,10.5V16")
    val restore = icon("M4.5,4.5V9.5H9.5M4.8,9.5a8,8 0 1 1 -0.6,4")
    val more = icon("M12,5.5V5.51M12,12V12.01M12,18.5V18.51", width = 3f)
    val person = icon("M8,8a4,4 0 1 0 8,0a4,4 0 1 0 -8,0ZM4.5,20.5C5,16.5 8,14.8 12,14.8C16,14.8 19,16.5 19.5,20.5")
    val play = icon("M8,5L19,12L8,19Z", isFilled = true)
    val video = icon("M3.5,6.5H15V17.5H3.5ZM15,10.5L20.5,7.5V16.5L15,13.5")
    val screenshot = icon("M4,8V4H8M16,4H20V8M20,16V20H16M8,20H4V16M9,12H15M12,9V15")
    val picture = icon("M3.5,4.5H20.5V19.5H3.5ZM3.5,16L9,10.5L17,19M14,14L16.5,11.5L20.5,15.5")
    val info = icon("$CIRCLE M12,11V16.5M12,7.6V7.61")
    val noBackup = icon("M7,18.5H17.5A4,4 0 0 0 18.6,10.7A6.5,6.5 0 0 0 9.5,6.4M6.6,9.2A4.8,4.8 0 0 0 7,18.5M4,4L20,20")
    val map = icon("M12,21C8,16.5 5.5,13.3 5.5,10A6.5,6.5 0 0 1 18.5,10C18.5,13.3 16,16.5 12,21ZM9.8,10a2.2,2.2 0 1 0 4.4,0a2.2,2.2 0 1 0 -4.4,0Z")
    val edit = icon("M4.5,19.5L5.5,15L16,4.5L19.5,8L9,18.5Z")

    private fun icon(path: String, isFilled: Boolean = false, width: Float = 1.8f): ImageVector =
        ImageVector.Builder(defaultWidth = 24.dp, defaultHeight = 24.dp, viewportWidth = 24f, viewportHeight = 24f)
            .addPath(
                pathData = addPathNodes(path),
                fill = if (isFilled) SolidColor(Color.Black) else null,
                stroke = SolidColor(Color.Black),
                strokeLineWidth = width,
                strokeLineCap = StrokeCap.Round,
                strokeLineJoin = StrokeJoin.Round,
            ).build()
}
