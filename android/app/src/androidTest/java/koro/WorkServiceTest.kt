package koro

import android.Manifest.permission.POST_NOTIFICATIONS
import android.app.ActivityManager
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test

/** The service of the work and its notification, with an activity in front, since Android lets none begin from elsewhere. */
class WorkServiceTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val app get() = compose.activity.application as KoroApp
    private val notices get() = app.getSystemService(NotificationManager::class.java)

    @Before fun allow() {
        InstrumentationRegistry.getInstrumentation().uiAutomation.grantRuntimePermission(compose.activity.packageName, POST_NOTIFICATIONS)
    }

    @After fun end() = show(null)

    private fun show(shown: WorkShown?) = compose.runOnUiThread { app.workNotice.show(shown) }

    private fun texts() = notices.activeNotifications.filter { it.notification.channelId == "work" }
        .map { "${it.notification.extras.getCharSequence(Notification.EXTRA_TITLE)}: ${it.notification.extras.getCharSequence(Notification.EXTRA_TEXT)}" }

    @Suppress("DEPRECATION") // Of its own services an app may still ask.
    private fun isInForeground() = (app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).getRunningServices(10)
        .any { it.service.className == WorkService::class.java.name && it.foreground }

    private fun waitFor(text: String?, isInForeground: Boolean) {
        try {
            compose.waitUntil(15_000) { texts() == listOfNotNull(text) && isInForeground() == isInForeground }
        } catch (_: Throwable) { assertEquals(listOfNotNull(text) to isInForeground, texts() to isInForeground()) }
    }

    @Test fun itIsThereAsLongAsThereIsWork() {
        show(WorkShown.Making("One", null, 1))
        waitFor("Making audio: One", true)
        show(WorkShown.Making("Two", 40, 0))
        waitFor("Making audio: Two", true)
        show(WorkShown.WaitsForListener)
        waitFor("Making audio: Waits while you listen", true)
        show(null)
        waitFor(null, false)
    }

    /** What is over before the service has begun leaves none. */
    @Test fun aShortJobLeavesNothing() {
        show(WorkShown.Making("One", null, 0))
        show(null)
        Thread.sleep(1000)
        waitFor(null, false)
    }

    /** The old service is still going when the new work comes, and nothing more is told of that. */
    @Test fun workThatComesWhileTheServiceEndsHasOne() {
        show(WorkShown.Making("One", 10, 0))
        waitFor("Making audio: One", true)
        compose.runOnUiThread {
            app.workNotice.show(null)
            app.workNotice.show(WorkShown.WaitsForListener)
        }
        Thread.sleep(1000)
        waitFor("Making audio: Waits while you listen", true)
    }

    @Test fun whenItsTimeIsOverItSaysHowToGoOn() {
        show(WorkShown.Making("One", 10, 0))
        waitFor("Making audio: One", true)
        show(WorkShown.Paused)
        waitFor("Making audio is paused: Open Koro to go on", false)
        show(WorkShown.Making("One", 10, 0))
        waitFor("Making audio: One", true)
    }
}
