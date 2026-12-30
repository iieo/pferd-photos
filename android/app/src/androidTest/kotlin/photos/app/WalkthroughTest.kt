package photos.app

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotSelected
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.click
import androidx.compose.ui.test.doubleClick
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasStateDescription
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isSelected
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.pinch
import androidx.compose.ui.test.swipe
import androidx.compose.ui.test.swipeLeft
import androidx.compose.ui.test.swipeUp
import androidx.test.uiautomator.By
import androidx.test.uiautomator.Until
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class WalkthroughTest : AppTest() {
    private fun zoom(isIn: Boolean) {
        grid().performTouchInput {
            // One step each, near the top so that the first day stays in view and left of the handle.
            val at = Offset(width * 0.37f, height * 0.12f)
            val (from, to) = if (isIn) 200f to 290f else 300f to 200f
            pinch(at - Offset(from, 0f), at - Offset(to, 0f), at + Offset(from, 0f), at + Offset(to, 0f))
        }
        rule.waitForIdle()
    }

    private fun isVisible(text: String) = rule.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty()

    @Test
    fun gridShowsDaysAndZooms() {
        start()
        waitFor(hasText(say("Juni 2026", "June 2026")))
        waitFor(hasText(say("Sonntag, 14. Juni", "Sunday, June 14"), substring = true))
        snap("02-fotos")
        zoom(isIn = false)
        waitFor(hasText("2026"))
        snap("03-monate-6")
        zoom(isIn = false)
        snap("04-monate-9")
        zoom(isIn = true)
        zoom(isIn = true)
        waitFor(hasText(say("Juni 2026", "June 2026")))
        zoom(isIn = true)
        zoom(isIn = true)
        snap("05-gross")
        zoom(isIn = false)
        snap("05b-wieder-kleiner")
        zoom(isIn = false)
        assertTrue(isVisible(say("Juni 2026", "June 2026")))
    }

    @Test
    fun handleJumpsThroughTime() {
        start()
        grid().performTouchInput { swipeUp(durationMillis = 100) }
        val handle = hasContentDescription(text(R.string.jump))
        waitFor(handle)
        snap("06-griff")
        rule.onNode(handle).performTouchInput { swipe(center, center + Offset(0f, 3_000f), 600) }
        waitFor(hasStateDescription(say("Dezember 2023", "December 2023")))
        snap("07-ganz-unten")
        // Swiping leaves nothing half visible at the end of the list.
        grid().performTouchInput { swipeUp() }
        waitFor(hasText(say("29. Dezember 2023", "December 29, 2023"), substring = true))
        rule.waitUntil(5_000) { rule.onAllNodes(handle).fetchSemanticsNodes().isNotEmpty() }
        rule.onNode(handle).performSemanticsAction(SemanticsActions.SetProgress) { it(0f) }
        rule.waitUntil(5_000) { rule.onAllNodes(hasText(say("Juni 2026", "June 2026"))).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test
    fun selectsOneByDraggingAndWholeDays() {
        start()
        photo(1).performTouchInput { longClick() }
        waitFor(hasText(text(R.string.selected_count, 1)))
        photo(2).performClick()
        waitFor(hasText(text(R.string.selected_count, 2)))
        snap("08-auswahl")
        photo(2).performClick()
        waitFor(hasText(text(R.string.selected_count, 1)))
        tapText(R.string.done)
        waitFor(hasText(text(R.string.albums)))

        // From the first photo two to the right and one row down: seven photos in four columns.
        val step = photo(0).fetchSemanticsNode().size.width.toFloat()
        val start = photo(0).fetchSemanticsNode().boundsInRoot.center - grid().fetchSemanticsNode().boundsInRoot.topLeft
        grid().performTouchInput {
            down(start)
            advanceEventTime(700)
            for (part in 1..10) moveTo(start + Offset(step * 2 * part / 10, step * part / 10))
            up()
        }
        waitFor(hasText(text(R.string.selected_count, 7)))
        snap("09-gezogen")
        tapText(R.string.done)

        rule.onNodeWithContentDescription(text(R.string.section_select, say("Sonntag, 14. Juni", "Sunday, June 14"))).performClick()
        waitFor(hasContentDescription(text(R.string.section_deselect, say("Sonntag, 14. Juni", "Sunday, June 14"))))
        snap("10-ganzer-tag")
        rule.onNodeWithContentDescription(text(R.string.section_deselect, say("Sonntag, 14. Juni", "Sunday, June 14"))).performClick()
        waitFor(hasText(text(R.string.selected_count, 0)))
        back()
        waitFor(hasText(text(R.string.albums)))
    }

    @Test
    fun photoZoomInformationAndSwiping() {
        start()
        photo(1).performClick()
        waitFor(hasText(text(R.string.share)))
        snap("11-foto")
        val pager = rule.onNodeWithTag("pager")
        val before = currentPhoto()

        // Pulled up on the photo itself, closed by pulling the photo down. There is no button for it.
        pager.performTouchInput { swipe(center, center - Offset(0f, 700f), 200) }
        waitFor(hasTestTag("details"))
        waitFor(hasText("IMG_", substring = true))
        snap("12-informationen")
        assertTrue(rule.onAllNodesWithText(say("Aufgenommen", "Taken")).fetchSemanticsNodes().isEmpty())
        rule.onNodeWithText(text(R.string.info_location)).performScrollTo().assertIsDisplayed()
        snap("12b-ort")
        // With very large text and in landscape the information is a sheet.
        val screen = rule.activity.resources.configuration
        if (screen.fontScale > 1.5f || screen.screenHeightDp < 480) back() else pager.performTouchInput { swipe(Offset(centerX, height * 0.2f), Offset(centerX, height * 0.5f), 200) }
        waitForNo(hasTestTag("details"))

        pager.performTouchInput { swipeLeft() }
        rule.waitUntil(5_000) { currentPhoto() != null && currentPhoto() != before }
        // The accessible way to the same information.
        tapIcon(R.string.more)
        snap("13-menue-am-foto")
        tapText(R.string.info)
        waitFor(hasTestTag("details"))
        back()
        waitForNo(hasTestTag("details"))

        pager.performTouchInput { doubleClick(Offset(centerX, height * 0.4f)) }
        snap("14-gezoomt")
        // While zoomed in, moving sideways shows the rest of the photo instead of the next one.
        val zoomed = currentPhoto()
        pager.performTouchInput { swipe(center, center - Offset(400f, 0f), 200) }
        rule.waitForIdle()
        assertEquals(zoomed, currentPhoto())
        pager.performTouchInput { doubleClick(Offset(centerX, height * 0.4f)) }
        rule.waitForIdle()
        pager.performTouchInput { click(Offset(centerX, height * 0.4f)) }
        waitForNo(hasText(text(R.string.share)))
        snap("15-nur-foto")
        pager.performTouchInput { click(center) }
        waitFor(hasText(text(R.string.share)))
        tapIcon(R.string.back)
        waitFor(hasText(text(R.string.albums)))
    }

    private fun currentPhoto() = rule.onAllNodes(anyPhoto and isCurrentPage()).fetchSemanticsNodes().firstOrNull()?.config?.get(SemanticsProperties.ContentDescription)

    private fun isCurrentPage() = SemanticsMatcher("on screen") { it.boundsInRoot.width > 0 && it.boundsInRoot.left >= 0 && it.boundsInRoot.left < 300 }

    @Test
    fun favoriteOnAndOff() {
        start()
        photo(3).performClick()
        val button = hasText(text(R.string.favorite)) and hasClickAction()
        waitFor(button)
        // Android never asks about favorites.
        rule.onNode(button).assertIsNotSelected().performClick()
        waitFor(button and isSelected())
        snap("16-favorit")
        back()
        tapText(R.string.albums)
        rule.onNodeWithText(text(R.string.favorites)).performClick()
        waitForPhotos()
        photo(0).performClick()
        waitFor(button)
        rule.onNode(button).assertIsSelected().performClick()
        waitFor(button and !isSelected())
        back()
        waitFor(hasText(text(R.string.list_empty_title)))
        back()
    }

    @Test
    fun trashAndRestore() {
        start()
        photo(5).performClick()
        waitFor(hasText(text(R.string.delete)))
        tapText(R.string.delete)
        answerSystem(yes = false)
        waitFor(hasText(text(R.string.delete)))
        tapText(R.string.delete)
        answerSystem()
        waitFor(hasText(text(R.string.trashed)))
        back()
        tapText(R.string.albums)
        rule.onNodeWithText(text(R.string.trash)).performClick()
        waitForPhotos()
        snap("17-papierkorb")
        photo(0).performClick()
        waitFor(hasText(text(R.string.restore)))
        snap("18-papierkorb-foto")
        tapText(R.string.restore)
        answerSystem()
        waitFor(hasText(text(R.string.trash_empty_title)))
        back()
    }

    @Test
    fun albumFromStartToEnd() {
        val name = "Reise ${System.currentTimeMillis() % 100_000}"
        start()
        photo(0).performTouchInput { longClick() }
        photo(1).performClick()
        waitFor(hasText(text(R.string.selected_count, 2)))
        tapText(R.string.album)
        waitFor(hasText(text(R.string.album_add)))
        snap("19-album-waehlen")
        tapText(R.string.album_new)
        waitFor(hasTestTag("albumName"))
        rule.onNodeWithTag("albumName").performTextInput("a/b")
        waitFor(hasText(text(R.string.album_name_invalid)))
        rule.onNodeWithTag("albumName").performTextReplacement(name)
        snap("20-album-benennen")
        rule.onNodeWithText(text(R.string.album_create)).performScrollTo().performClick()
        answerSystem()
        waitFor(hasText(text(R.string.added_to, name)))
        snap("21-verschoben")

        tapText(R.string.albums)
        waitFor(hasText(name))
        snap("22-alben")
        rule.onNodeWithText(name).performScrollTo().performClick()
        waitForPhotos()
        assertEquals(2, rule.onAllNodes(anyPhoto).fetchSemanticsNodes().size)
        snap("23-album")

        tapIcon(R.string.more)
        tapText(R.string.rename)
        waitFor(hasTestTag("albumName"))
        rule.onNodeWithTag("albumName").performTextReplacement("$name neu")
        tapText(R.string.save)
        answerSystem()
        waitFor(hasText("$name neu"))

        // Back into the camera album, which removes the empty one.
        tapText(R.string.select)
        photo(0).performClick()
        photo(1).performClick()
        tapText(R.string.album)
        waitFor(hasText(text(R.string.album_add)))
        rule.onNode(hasText(text(R.string.album_camera)) and hasClickAction()).performClick()
        answerSystem()
        waitFor(hasText(text(R.string.added_to, text(R.string.album_camera))))
        tapText(R.string.undo)
        waitForPhotos()
        assertEquals(2, rule.onAllNodes(anyPhoto).fetchSemanticsNodes().size)
        tapText(R.string.select)
        photo(0).performClick()
        photo(1).performClick()
        tapText(R.string.album)
        waitFor(hasText(text(R.string.album_add)))
        rule.onNode(hasText(text(R.string.album_camera)) and hasClickAction()).performClick()
        answerSystem()
        waitFor(hasText(text(R.string.list_empty_title)))
        back()
        waitForNo(hasText("$name neu"))
    }

    @Test
    fun search() {
        start()
        tapText(R.string.search)
        waitFor(hasText(text(R.string.on_this_day)))
        snap("24-suche")
        val field = rule.onNodeWithContentDescription(text(R.string.search_label))
        field.performTextInput(say("Juni 2026", "June 2026"))
        waitFor(hasText(text(R.string.all)))
        snap("25-treffer")
        tapText(R.string.all)
        waitForPhotos()
        back()
        field.performTextReplacement("santo")
        waitFor(hasText("Santorin"))
        field.performTextReplacement("qqqq")
        waitFor(hasText(text(R.string.search_empty_title)))
        snap("26-nichts-gefunden")
        tapIcon(R.string.search_clear)
        waitFor(hasText(text(R.string.explore)))
        rule.onNodeWithText(rule.activity.resources.getQuantityString(R.plurals.years_ago, 1, 1)).performClick()
        waitForPhotos()
        snap("27-rueckblick")
        back()
    }

    @Test
    fun videoPlays() {
        start()
        tapText(R.string.search)
        rule.onNodeWithText(text(R.string.videos)).performClick()
        val video = hasContentDescription(text(R.string.video) + ", ", substring = true)
        waitFor(video)
        rule.onAllNodes(video)[0].performClick()
        waitFor(hasContentDescription(text(R.string.video_play)))
        snap("28-video")
        tapIcon(R.string.video_play)
        waitForNo(hasContentDescription(text(R.string.video_play)))
        Thread.sleep(2_000)
        // The controls disappear by themselves, on a slow computer before anybody has seen them.
        var isPausable = false
        repeat(5) {
            if (isPausable) return@repeat
            rule.onNodeWithTag("pager").performTouchInput { click(center) }
            rule.waitForIdle()
            isPausable = device.wait(Until.hasObject(By.descContains("aus")), 1_500)
        }
        assertTrue(isPausable)
        snap("29-video-laeuft")
        rule.onNodeWithTag("pager").performTouchInput { swipe(center, center - Offset(0f, 700f), 200) }
        waitFor(hasTestTag("details"))
        waitFor(hasText(text(R.string.info_length)))
        back()
        back()
    }

    @Test
    fun menuAndAbout() {
        start()
        tapIcon(R.string.menu_open)
        waitFor(hasText(text(R.string.no_backup)))
        snap("30-menue")
        rule.onNodeWithTag("photoSize", useUnmergedTree = true).assertIsDisplayed()
        tapIcon(R.string.larger)
        tapIcon(R.string.smaller)
        rule.onNodeWithText(text(R.string.about)).performScrollTo().performClick()
        waitFor(hasTestTag("about"))
        snap("31-ueber")
        rule.onNodeWithTag("about").performTouchInput { swipeUp() }
        back()
        waitFor(hasText(text(R.string.no_backup)))
        tapIcon(R.string.close)
        waitForPhotos()
    }

    @Test
    fun shareOpensTheSystemSheet() {
        start()
        photo(1).performClick()
        waitFor(hasText(text(R.string.share)))
        tapText(R.string.share)
        waitForSystem(By.pkg(java.util.regex.Pattern.compile(".*intentresolver|android")))
        Thread.sleep(1_500)
        device.takeScreenshot(java.io.File(rule.activity.externalCacheDir, "shots/32-teilen.png"))
        device.pressBack()
    }
}
