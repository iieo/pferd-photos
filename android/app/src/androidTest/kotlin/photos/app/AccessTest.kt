package photos.app

import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.uiautomator.By
import org.junit.Test
import java.util.regex.Pattern

/** Each of these needs an app without any permission, scripts/test.sh takes care of that. */
class AccessTest : AppTest() {
    private fun tapSystem(pattern: String) = waitForSystem(By.text(Pattern.compile(pattern, Pattern.CASE_INSENSITIVE))).click()

    @Test
    fun askingTwiceThenSettings() {
        waitFor(hasText(text(R.string.welcome_title)))
        snap("00-willkommen")
        tapText(R.string.next)
        tapSystem("don.t allow|nicht zulassen")
        waitFor(hasText(text(R.string.denied_text)))
        snap("01-abgelehnt")
        tapText(R.string.allow)
        tapSystem("don.t allow.*|nicht zulassen.*")
        waitFor(hasText(text(R.string.blocked_text)))
        rule.onNodeWithText(text(R.string.settings_open)).assertExists()
        snap("01b-dauerhaft-abgelehnt")
    }

    @Test
    fun onlyChosenPhotos() {
        waitFor(hasText(text(R.string.welcome_title)))
        tapText(R.string.next)
        tapSystem("allow limited access|select photos.*|.*auswählen|begrenzten.*")
        // The picker of Android belongs to another process.
        waitForSystem(By.descContains("taken")).click()
        tapSystem("(allow|add|zulassen|hinzufügen).*")
        waitForPhotos()
        snap("01c-nur-ausgewaehlte")
        tapIcon(R.string.menu_open)
        waitFor(hasText(text(R.string.access_some)))
        rule.onNodeWithText(text(R.string.access_photos)).performClick()
        // From here everything can be allowed after all.
        tapSystem("allow all|alle zulassen|always allow all")
        waitFor(hasText(text(R.string.access_all)))
    }
}
