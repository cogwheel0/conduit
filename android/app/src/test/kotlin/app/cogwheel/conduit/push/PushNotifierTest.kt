package app.cogwheel.conduit.push

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationCompat
import app.cogwheel.conduit.MainActivity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * The Android side of posting, tapping and cancelling. Unit tests run without
 * the app's resources, so the channel is created here the way Dart does.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], manifest = Config.NONE)
class PushNotifierTest {
    private val context: Context = RuntimeEnvironment.getApplication()
    private val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    private val notifier = PushNotifier(context)

    @Before
    fun createChannel() {
        manager.createNotificationChannel(
            NotificationChannel(PushNotifier.CHANNEL_ID, "Nachrichten", NotificationManager.IMPORTANCE_HIGH)
        )
    }

    private fun content(scope: String, dk: String) = PushNotificationContent(
        tag = PushPresenter.tag(scope, dk),
        group = "$scope|chat:c",
        title = "Trip ideas",
        body = "Three routes",
        subtitle = "Work",
        silent = false,
        publicTitle = "Conduit",
        publicBody = "New notification",
        timestampMillis = 1_760_000_000_000L,
    )

    @Test
    fun anExistingChannelIsLeftAlone() {
        PushNotifier.ensureChannel(context)
        assertEquals("Nachrichten", manager.getNotificationChannel(PushNotifier.CHANNEL_ID).name)
    }

    @Test
    fun aPostedPushCarriesItsTagGroupTextAndTap() {
        val payload = """{"v":1,"k":"reply","dk":"chat:c:m"}"""
        assertTrue(notifier.post("owui:a", payload, content("owui:a", "chat:c:m")))

        val posted = shadowOf(manager).allNotifications.single()
        val extras = posted.extras
        assertEquals("Trip ideas", extras.getString(Notification.EXTRA_TITLE))
        assertEquals("Three routes", extras.getCharSequence(Notification.EXTRA_TEXT).toString())
        assertEquals("Work", extras.getCharSequence(Notification.EXTRA_SUB_TEXT).toString())
        assertEquals("owui:a|chat:c", posted.group)
        assertEquals(PushNotifier.CHANNEL_ID, posted.channelId)
        assertEquals(NotificationCompat.CATEGORY_MESSAGE, posted.category)
        assertEquals("Conduit", posted.publicVersion.extras.getString(Notification.EXTRA_TITLE))
        assertNotNull(shadowOf(manager).getNotification("owui:a|chat:c:m", PushNotifier.NOTIFICATION_ID))

        val tapIntent = shadowOf(posted.contentIntent).savedIntent
        assertEquals(PushTaps.ACTION, tapIntent.action)
        assertEquals(MainActivity::class.java.name, tapIntent.component?.className)
        assertTrue(shadowOf(posted.contentIntent).isActivityIntent)
        assertTrue(shadowOf(posted.contentIntent).isImmutable)

        val tap = PushTaps.read(context, tapIntent)!!
        assertEquals("owui:a", tap.scope)
        assertEquals(payload, tap.payloadJson)
    }

    @Test
    fun aRepeatReplacesTheNotification() {
        notifier.post("owui:a", "{}", content("owui:a", "chat:c:m"))
        notifier.post("owui:a", "{}", content("owui:a", "chat:c:m"))
        assertEquals(1, shadowOf(manager).allNotifications.size)
    }

    @Test
    fun aForgedTapIsIgnored() {
        val forged = Intent(context, MainActivity::class.java).apply {
            action = PushTaps.ACTION
            putExtra(PushTaps.EXTRA_SCOPE, "owui:a")
            putExtra(PushTaps.EXTRA_PAYLOAD, "{}")
        }
        assertNull(PushTaps.read(context, forged))
    }

    private fun plain() = NotificationCompat.Builder(context, PushNotifier.CHANNEL_ID)
        .setSmallIcon(android.R.drawable.stat_notify_chat)
        .build()

    @Test
    fun cancelDeliveredLeavesWhatWasPostedSince() {
        notifier.post("owui:a", "{}", content("owui:a", "chat:c:1"))
        manager.notify(41, plain())
        val shown = notifier.delivered()
        assertEquals(listOf("owui:a|chat:c"), shown.values.toList())

        // The same chat's next reply arrives.
        notifier.post("owui:a", "{}", content("owui:a", "chat:c:2"))
        notifier.cancelDelivered(shown.keys)

        assertEquals(
            setOf<Pair<String?, Int>>("owui:a|chat:c:2" to PushNotifier.NOTIFICATION_ID, null to 41),
            shadowOf(manager).activeNotifications.map { it.tag to it.id }.toSet(),
        )
    }

    @Test
    fun cancelWaitingLeavesTheChatsRepliesAndOtherChats() {
        val scope = "hermes:c1"
        val own = "$scope|waiting:local:1.2:hermes:c1:r1"
        val another = "$scope|waiting:local:1.3:hermes:c1:r2"
        fun shown(dk: String, group: String) =
            content(scope, dk).copy(tag = "$scope|$dk", group = "$scope|$group")
        notifier.post(scope, "{}", shown("hermes:s1:waiting:r1", "hermes:s1"))
        notifier.post(scope, "{}", shown("hermes:s1:t0", "hermes:s1"))
        notifier.post(scope, "{}", shown("hermes:s2:waiting:r2", "hermes:s2"))
        val builder = NotificationCompat.Builder(context, PushNotifier.CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_notify_chat)
        manager.notify(own, 41, builder.setGroup("$scope|hermes:s1").build())
        manager.notify(another, 42, builder.setGroup("$scope|hermes:s2").build())

        notifier.cancelWaiting(scope, "hermes:s1", null)

        assertEquals(
            setOf("$scope|hermes:s1:t0", "$scope|hermes:s2:waiting:r2", another),
            shadowOf(manager).activeNotifications.map { it.tag }.toSet(),
        )
    }

    @Test
    fun aLateReplyLeavesAQuestionAskedSince() {
        val scope = "hermes:c1"
        val own = "$scope|waiting:local:1.2:hermes:c1:r1"
        fun ask(dk: String, time: String) {
            val payload = """{"v":1,"k":"waiting","src":"hermes","dk":"hermes:s1:waiting:$dk","g":"hermes:s1"$time}"""
            val shown = content(scope, dk).copy(tag = "$scope|hermes:s1:waiting:$dk", group = "$scope|hermes:s1")
            notifier.post(scope, payload, shown)
        }
        fun left() = shadowOf(manager).activeNotifications.map { it.tag }.toSet()
        for ((replyTime, stays) in listOf(200L to setOf("$scope|hermes:s1:waiting:since"), null to emptySet())) {
            ask("before", ""","ts":100""")
            ask("since", ""","ts":300""")
            ask("no time", "")
            manager.notify(
                own, 41,
                NotificationCompat.Builder(context, PushNotifier.CHANNEL_ID)
                    .setSmallIcon(android.R.drawable.stat_notify_chat).setGroup("$scope|hermes:s1").build(),
            )
            notifier.cancelWaiting(scope, "hermes:s1", replyTime)
            assertEquals(stays, left())
        }
    }

    @Test
    fun onlyWhatIsReadHasATime() {
        for (kind in PushPayload.KINDS) {
            notifier.post("owui:a", """{"v":1,"k":"$kind","dk":"$kind","ts":1760000000}""", content("owui:a", kind))
        }
        notifier.post("owui:a", """{"v":1,"k":"reply","dk":"untimed"}""", content("owui:a", "untimed"))
        manager.notify("owui:a|own", 41, plain())

        val byKey = manager.activeNotifications.associate { it.key to it.tag }
        assertEquals(
            listOf("reply", "reply_failed", "channel").associate { "owui:a|$it" to 1_760_000_000L },
            notifier.deliveredReplyTimes().mapKeys { byKey[it.key] },
        )
    }

    @Test
    fun cancelScopeRemovesThatScopeOnly() {
        notifier.post("owui:a", "{}", content("owui:a", "chat:c:1"))
        notifier.post("owui:ab", "{}", content("owui:ab", "chat:c:2"))
        notifier.post("hermes:x", "{}", content("hermes:x", "hermes:s:t"))
        // The app's own, as flutter_local_notifications posts it: tagged with
        // its dedup key, under the id it claimed.
        manager.notify("owui:a|chat:c:3", 41, plain())
        // Untagged ones belong to other features, such as the voice call,
        // even under an id the app also claimed.
        manager.notify(41, plain())
        manager.notify(2001, plain())

        notifier.cancelScope("owui:a", listOf("owui:a|chat:c:3" to 41, "owui:ab|chat:c:2" to 7))

        val left = shadowOf(manager).activeNotifications.map { it.tag to it.id }
        assertEquals(
            setOf<Pair<String?, Int>>(
                "owui:ab|chat:c:2" to PushNotifier.NOTIFICATION_ID,
                "hermes:x|hermes:s:t" to PushNotifier.NOTIFICATION_ID,
                null to 41,
                null to 2001,
            ),
            left.toSet(),
        )
    }
}
