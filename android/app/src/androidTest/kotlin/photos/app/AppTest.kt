package photos.app

import android.graphics.Bitmap
import android.view.KeyEvent
import androidx.annotation.StringRes
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.ComposeTimeoutException
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isRoot
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.printToLog
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.BySelector
import androidx.test.uiautomator.Configurator
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.UiObject2
import org.junit.Assert.assertTrue
import org.junit.Rule
import java.io.File
import java.util.regex.Pattern

/** What the tests share. They need the pictures from scripts/test.sh and only run in an emulator. */
abstract class AppTest {
    @get:Rule
    val rule = createAndroidComposeRule<MainActivity>()

    protected val device: UiDevice = UiDevice.getInstance(InstrumentationRegistry.getInstrumentation())
    init {
        // A running video never comes to rest, and its controls would be gone again.
        Configurator.getInstance().waitForIdleTimeout = 0
    }

    protected val anyPhoto by lazy { hasContentDescription(text(R.string.photo) + ", ", substring = true) }
    private val app = InstrumentationRegistry.getInstrumentation().targetContext.packageName
    private val shots = File(InstrumentationRegistry.getInstrumentation().targetContext.externalCacheDir, "shots").apply { mkdirs() }

    // Asked only once: the rule waits for the app to rest first, which never happens while its clock holds an animation.
    private val texts by lazy { rule.activity.resources }

    // Not from the app's context, which forgets the language chosen for the app between two tests.
    protected fun text(@StringRes id: Int, vararg values: Any): String = texts.getString(id, *values)

    /** What depends on the language of the app and is not in its texts, such as dates. */
    protected fun say(german: String, english: String) = if (texts.configuration.locales[0].language == "de") german else english

    protected fun waitFor(matcher: SemanticsMatcher, timeout: Long = 30_000) = try {
        rule.waitUntil(matcher.description, timeout) { nodes(matcher).isNotEmpty() }
    } catch (error: ComposeTimeoutException) {
        rule.onAllNodes(isRoot()).printToLog("AppTest")
        throw error
    }

    private fun nodes(matcher: SemanticsMatcher) = try {
        rule.onAllNodes(matcher).fetchSemanticsNodes()
    } catch (_: IllegalStateException) {
        // Android shows something of its own for a moment.
        emptyList()
    }

    protected fun waitForNo(matcher: SemanticsMatcher) =
        rule.waitUntil("no ${matcher.description}", 30_000) { nodes(matcher).isEmpty() }

    /** Every test begins with four columns, whatever the one before has left. */
    protected fun start() {
        waitForPhotos()
        rule.runOnUiThread { ViewModelProvider(rule.activity)[PhotosModel::class.java].columns = 4 }
        rule.waitForIdle()
    }

    protected fun waitForPhotos() = waitFor(anyPhoto, 60_000)
    protected fun photo(index: Int) = rule.onAllNodes(anyPhoto)[index]
    protected fun tapText(@StringRes id: Int) = rule.onNodeWithText(text(id)).performClick()
    protected fun tapIcon(@StringRes id: Int) = rule.onNodeWithContentDescription(text(id)).performClick()
    protected fun grid() = rule.onNodeWithTag("photoGrid")

    /** Waits for something outside the app, whose own work only goes on while the rule is waiting for it. */
    protected fun waitForSystem(what: BySelector): UiObject2 {
        repeat(50) {
            rule.waitForIdle()
            device.findObject(what)?.let {
                // Windows of Android ignore touches while they are still moving in.
                if (it.applicationPackage != app) Thread.sleep(600)
                return device.findObject(what) ?: it
            }
            Thread.sleep(200)
        }
        device.takeScreenshot(File(shots, "fehlt.png"))
        error("Android does not show $what")
    }

    /** Answers the question Android asks before every change. */
    protected fun answerSystem(yes: Boolean = true) {
        val label = By.text(Pattern.compile(if (yes) "allow|zulassen" else "deny|don.t allow|ablehnen|nicht zulassen", Pattern.CASE_INSENSITIVE))
        waitForSystem(label).click()
    }

    /** TalkBack must have something to say about everything that can be tapped. */
    private fun checkLabels() {
        val silent = rule.onAllNodes(hasClickAction()).fetchSemanticsNodes().filter { node ->
            val config = node.config
            val label = config.getOrNull(SemanticsProperties.ContentDescription).orEmpty() + config.getOrNull(SemanticsProperties.Text).orEmpty().map { it.text }
            label.all { it.isBlank() } && SemanticsActions.SetText !in config
        }
        assertTrue("Without a label: ${silent.map { it.boundsInRoot }}", silent.isEmpty())
    }

    protected fun snap(name: String) {
        rule.waitForIdle()
        checkLabels()
        // Pictures arrive from another process.
        Thread.sleep(700)
        rule.waitForIdle()
        val image = InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot()
        File(shots, "$name.png").outputStream().use { image.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    protected fun back() {
        device.pressKeyCode(KeyEvent.KEYCODE_BACK)
        rule.waitForIdle()
    }
}
