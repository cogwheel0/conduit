package app.cogwheel.conduit.push

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

private const val CALENDAR_KEY = "owui:acct-1|calendar:e5a9c1d0:1760003600000000000"

class PushReceiverCoreTest {
    private class FakeDelivery : PushDelivery {
        var foreground = false
        var dartTakesPushes = true
        var notificationsAllowed = true
        /** Runs on the main thread before the receiver's work there. */
        var beforeMain: () -> Unit = {}
        /** Runs while Dart has the push, before it answers. */
        var beforeDartAnswers: () -> Unit = {}
        /** Runs while a notification is being posted. */
        var duringPost: () -> Unit = {}
        val forwarded = mutableListOf<Triple<String, String, String>>()
        val posted = mutableListOf<PushNotificationContent>()
        val tests = mutableListOf<Pair<String, String>>()
        val drops = mutableListOf<String>()
        val cancelledLocal = mutableListOf<String>()
        val cancelledWaiting = mutableListOf<String>()

        override fun runOnMain(block: () -> Unit) {
            beforeMain()
            block()
        }
        override fun canForwardToApp() = foreground
        override fun forwardToApp(sid: String, scope: String, payloadJson: String, done: (Boolean) -> Unit) {
            forwarded += Triple(sid, scope, payloadJson)
            beforeDartAnswers()
            done(dartTakesPushes)
        }
        override fun post(scope: String, payload: PushPayload, content: PushNotificationContent): Boolean {
            duringPost()
            if (!notificationsAllowed) return false
            posted += content
            return true
        }
        override fun cancelLocal(localNotificationId: String) {
            cancelledLocal += localNotificationId
        }
        override fun cancelWaiting(scope: String, group: String, replyTime: Long?) {
            cancelledWaiting += "$scope|$group" + (replyTime?.let { " before $it" } ?: "")
        }
        override fun testReceived(sid: String, nonce: String) {
            tests += sid to nonce
        }
        override fun dropped(reason: String) {
            drops += reason
        }
    }

    private val delivery = FakeDelivery()
    private val config = PushConfigStore(MemoryKeyValueStore())
    private val ledger = PushLedger(file = null)
    // Vector cases reuse sids with different keys, so each case installs its
    // own subscription when its body is taken.
    private val subscriptions = HashMap<String, PushSubscriptionRecord>()
    /** The device clock the receiver reads: the shared vectors' `ts` by default. */
    private var nowMillis = VECTOR_TS_MILLIS
    private val core = PushReceiverCore(subscriptions::get, config, ledger, delivery) { nowMillis }

    private fun body(name: String): Pair<String, ByteArray> {
        val case = PushVectors.cases().first { it.getString("name") == name }
        val sid = case.getString("sid")
        subscriptions[sid] = PushSubscriptionRecord(
            sid = sid,
            scope = case.getString("scope"),
            privateKey = case.bytes("ua_private"),
            p256dh = case.getString("ua_public"),
            auth = case.getString("auth"),
            createdAtMillis = 0,
            endpoint = null,
            transport = PushTransportName.FCM,
        )
        return sid to case.bytes("body")
    }

    /** [plaintext] sent to the subscription of vector case [name]. */
    private fun custom(name: String, plaintext: String): Pair<String, ByteArray> {
        val (sid, _) = body(name)
        val case = PushVectors.cases().first { it.getString("name") == name }
        return sid to TestWebPush.encrypt(plaintext.toByteArray(), case.bytes("ua_public"), case.bytes("auth"))
    }

    @Test
    fun aBackgroundPushIsClaimedAndPosted() {
        val (sid, body) = body("owui_reply")
        core.handle(sid, body)
        assertEquals(listOf("owui:acct-1|chat:4f1c2a7e:b9d0e3f1"), delivery.posted.map { it.tag })
        // The app's own notification for the same reply now loses the claim.
        assertEquals(false, ledger.claim("owui:acct-1|chat:4f1c2a7e:b9d0e3f1", "9"))
    }

    @Test
    fun aHermesReplyEndsItsSessionsWait() {
        for (foreground in listOf(false, true)) {
            delivery.foreground = foreground
            for (kind in listOf("waiting", "reply", "reply_failed", "cron")) {
                val json = """{"v":1,"k":"$kind","src":"hermes","dk":"$kind:$foreground","g":"hermes:s1"}"""
                val (sid, body) = custom("hermes_reply", json)
                core.handle(sid, body)
                val ended = "${subscriptions.getValue(sid).scope}|hermes:s1"
                val ends = kind == "reply" || kind == "reply_failed"
                assertEquals(kind, if (ends) listOf(ended) else emptyList<String>(), delivery.cancelledWaiting)
                delivery.cancelledWaiting.clear()
            }
        }
        // One answer of an Open WebUI chat can wait while another is done.
        val (sid, body) = body("owui_reply")
        core.handle(sid, body)
        assertTrue(delivery.cancelledWaiting.isEmpty())
    }

    @Test
    fun aHermesReplyThatIsNotShownEndsTheWaitToo() {
        val json = """{"v":1,"k":"reply","src":"hermes","dk":"hermes:s1:t1","g":"hermes:s1","ts":1760000000}"""
        val (sid, body) = custom("hermes_reply", json)
        val scope = subscriptions.getValue(sid).scope
        ledger.claim("$scope|hermes:s1:t1", "3")
        core.handle(sid, body)
        config.save(PushDisplayConfig.DEFAULT.copy(enabledKinds = setOf("waiting")))
        core.handle(sid, body)
        assertTrue(delivery.posted.isEmpty())
        assertEquals(List(2) { "$scope|hermes:s1 before 1760000000" }, delivery.cancelledWaiting)

        // One no key here opens says nothing, nor one of a removed account.
        delivery.cancelledWaiting.clear()
        core.handle(sid, body.copyOf().also { it[it.size - 1] = (it[it.size - 1] + 1).toByte() })
        subscriptions.remove(sid)
        core.handle(sid, body)
        assertTrue(delivery.cancelledWaiting.isEmpty())
    }

    @Test
    fun aRepeatedPushIsShownOnce() {
        val (sid, body) = body("hermes_reply")
        core.handle(sid, body)
        core.handle(sid, body)
        assertEquals(1, delivery.posted.size)
        assertEquals("already shown", delivery.drops.single())
    }

    @Test
    fun aMessageTheAppAlreadyShowedIsDropped() {
        ledger.claim("owui:acct-1|chat:4f1c2a7e:b9d0e3f1", "3")
        val (sid, body) = body("owui_reply")
        core.handle(sid, body)
        assertTrue(delivery.posted.isEmpty())
    }

    @Test
    fun inTheForegroundDartDecides() {
        delivery.foreground = true
        val (sid, body) = body("owui_reply")
        core.handle(sid, body)
        assertEquals(sid, delivery.forwarded.single().first)
        assertEquals("owui:acct-1", delivery.forwarded.single().second)
        assertTrue(delivery.forwarded.single().third.contains("\"dk\":\"chat:4f1c2a7e:b9d0e3f1\""))
        assertTrue(delivery.posted.isEmpty())
        // Claimed before Dart saw it, as Dart assumes (alreadyClaimed), so
        // the app's own notification for the same reply loses.
        assertFalse(ledger.claim("owui:acct-1|chat:4f1c2a7e:b9d0e3f1", "9"))
    }

    @Test
    fun aLateWaitingPushInTheForegroundIsPostedQuietlyNotHandedToDart() {
        delivery.foreground = true
        nowMillis = VECTOR_TS_MILLIS + PushPresenter.WAITING_FRESH_FOR_MILLIS + 1
        val (sid, body) = body("hermes_waiting")
        core.handle(sid, body)
        // Dart would banner it and, with Sound Always, cue it.
        assertTrue(delivery.forwarded.isEmpty())
        assertTrue(delivery.posted.single().quiet)
        assertTrue(delivery.posted.single().silent)
    }

    @Test
    fun aFreshWaitingPushInTheForegroundGoesToDart() {
        delivery.foreground = true
        nowMillis = VECTOR_TS_MILLIS + 60_000
        val (sid, body) = body("hermes_waiting")
        core.handle(sid, body)
        assertEquals(sid, delivery.forwarded.single().first)
        assertTrue(delivery.posted.isEmpty())
    }

    @Test
    fun aForegroundPushTheAppAlreadyShowedIsNotForwarded() {
        delivery.foreground = true
        assertTrue(ledger.claim("owui:acct-1|chat:4f1c2a7e:b9d0e3f1", "3"))
        val (sid, body) = body("owui_reply")
        core.handle(sid, body)
        core.handle(sid, body)
        assertTrue(delivery.forwarded.isEmpty())
        assertTrue(delivery.posted.isEmpty())
        assertEquals(listOf("already shown", "already shown"), delivery.drops)
    }

    @Test
    fun aRepeatedForegroundPushIsForwardedOnce() {
        delivery.foreground = true
        val (sid, body) = body("hermes_reply")
        core.handle(sid, body)
        core.handle(sid, body)
        assertEquals(1, delivery.forwarded.size)
    }

    @Test
    fun aPushDartDoesNotTakeIsPosted() {
        delivery.foreground = true
        delivery.dartTakesPushes = false
        val (sid, body) = body("owui_reply")
        core.handle(sid, body)
        assertEquals(1, delivery.forwarded.size)
        assertEquals(1, delivery.posted.size)
        // Posted under the claim taken before forwarding; a repeat is not.
        core.handle(sid, body)
        assertEquals(1, delivery.posted.size)
    }

    @Test
    fun unknownSidsAndBadBodiesAreDropped() {
        val (sid, body) = body("owui_reply")
        core.handle("unknown", body)
        val tampered = body.copyOf().also { it[it.size - 1] = (it[it.size - 1].toInt() xor 1).toByte() }
        core.handle(sid, tampered)
        // A body sealed for another subscription.
        core.handle(body("hermes_reply").first, body)
        assertTrue(delivery.posted.isEmpty())
        assertTrue(delivery.forwarded.isEmpty())
        assertEquals(3, delivery.drops.size)
    }

    @Test
    fun disabledSettingsDropBeforeAnythingIsShownOrForwarded() {
        delivery.foreground = true
        config.save(PushDisplayConfig.DEFAULT.copy(disabledScopes = setOf("owui:acct-1")))
        val (sid, body) = body("owui_reply")
        core.handle(sid, body)
        assertTrue(delivery.forwarded.isEmpty())
        assertTrue(delivery.posted.isEmpty())
    }

    @Test
    fun anAccountRemovedBeforeTheMainThreadRunsIsNotShown() {
        val (sid, body) = body("owui_reply")
        // Removal runs on the main thread, after the worker read the key.
        delivery.beforeMain = { subscriptions.remove(sid) }
        core.handle(sid, body)
        assertTrue(delivery.posted.isEmpty())
        assertEquals(listOf("subscription removed"), delivery.drops)
        assertTrue(ledger.claim("owui:acct-1|chat:4f1c2a7e:b9d0e3f1", "9"))
    }

    @Test
    fun settingsChangedBeforeTheMainThreadRunsApply() {
        delivery.foreground = true
        val (sid, body) = body("owui_reply")
        delivery.beforeMain = {
            config.save(PushDisplayConfig.DEFAULT.copy(disabledScopes = setOf("owui:acct-1")))
        }
        core.handle(sid, body)
        assertTrue(delivery.forwarded.isEmpty())
        assertTrue(delivery.posted.isEmpty())
        assertTrue(ledger.claim("owui:acct-1|chat:4f1c2a7e:b9d0e3f1", "9"))
    }

    @Test
    fun aPushDartDoesNotTakeIsNotPostedOnceItsAccountIsGone() {
        delivery.foreground = true
        delivery.dartTakesPushes = false
        val (sid, body) = body("owui_reply")
        delivery.beforeDartAnswers = { subscriptions.remove(sid) }
        core.handle(sid, body)
        assertEquals(1, delivery.forwarded.size)
        assertTrue(delivery.posted.isEmpty())
        assertTrue(ledger.claim("owui:acct-1|chat:4f1c2a7e:b9d0e3f1", "9"))
    }

    @Test
    fun aPushThatCouldNotBePostedGivesItsClaimBack() {
        delivery.notificationsAllowed = false
        val (sid, body) = body("owui_reply")
        core.handle(sid, body)
        assertTrue(delivery.posted.isEmpty())
        assertEquals(listOf("not posted"), delivery.drops)

        // Once notifications are allowed again, the same message shows.
        delivery.notificationsAllowed = true
        core.handle(sid, body)
        assertEquals(1, delivery.posted.size)
    }

    @Test
    fun aPushDartDoesNotTakeThatCouldNotBePostedGivesItsClaimBack() {
        delivery.foreground = true
        delivery.dartTakesPushes = false
        delivery.notificationsAllowed = false
        val (sid, body) = body("owui_reply")
        core.handle(sid, body)
        assertTrue(delivery.posted.isEmpty())
        assertTrue(ledger.claim("owui:acct-1|chat:4f1c2a7e:b9d0e3f1", "9"))
    }

    @Test
    fun aCalendarPushBeforeItsPendingReminderAlertsAndTakesTheReminderBack() {
        ledger.claimReminder(CALENDAR_KEY, "1234", System.currentTimeMillis() + 600_000)
        val (sid, body) = body("owui_calendar")
        core.handle(sid, body)
        assertEquals(1, delivery.posted.size)
        assertEquals(listOf("1234"), delivery.cancelledLocal)
        // The app's next claim finds the push alerted, so it keeps no reminder.
        assertFalse(ledger.claimReminder(CALENDAR_KEY, "1234", System.currentTimeMillis() + 600_000))
    }

    @Test
    fun inTheForegroundACalendarPushBeforeItsReminderAlertsAsTheReminderWouldThenTakesItBack() {
        // Dart takes every push, and may show nothing (in-app banners off,
        // sound-always off): a push in place of the reminder is posted, as
        // the reminder would have been, so the start still alerts once.
        delivery.foreground = true
        ledger.claimReminder(CALENDAR_KEY, "1234", System.currentTimeMillis() + 600_000)
        val (sid, body) = body("owui_calendar")
        core.handle(sid, body)
        assertTrue(delivery.forwarded.isEmpty())
        assertEquals(1, delivery.posted.size)
        assertEquals(listOf("1234"), delivery.cancelledLocal)
    }

    @Test
    fun inTheForegroundACalendarPushWithNoReminderIsPostedNotLeftToDart() {
        // The start's only alert: Dart, whose in-app banner may be off, could
        // show nothing, and the push's claim would keep a reminder away.
        delivery.foreground = true
        val (sid, body) = body("owui_calendar")
        core.handle(sid, body)
        assertTrue(delivery.forwarded.isEmpty())
        assertEquals(1, delivery.posted.size)
    }

    @Test
    fun aTakeOverIsRecordedOnlyOnceThePushWasShown() {
        ledger.claimReminder(CALENDAR_KEY, "1234", System.currentTimeMillis() + 600_000)
        var heldWhilePosting: Boolean? = null
        delivery.duringPost = {
            heldWhilePosting = !ledger.claimsFor("owui:acct-1").single { it.key == CALENDAR_KEY }.pushDelivered
        }
        val (sid, body) = body("owui_calendar")
        core.handle(sid, body)
        // Killed while posting, the reminder still owns the start.
        assertEquals(true, heldWhilePosting)
        assertTrue(ledger.claimsFor("owui:acct-1").single { it.key == CALENDAR_KEY }.pushDelivered)
    }

    @Test
    fun onlyACalendarPushWithACalendarKeyMayTouchACalendarClaim() {
        ledger.claimReminder(CALENDAR_KEY, "1234", System.currentTimeMillis() + 600_000)
        ledger.claim("owui:acct-1|chat:c1:m1", "77")
        for (plaintext in listOf(
            """{"v":1,"k":"reply","src":"owui","dk":"calendar:e5a9c1d0:1760003600000000000","t":"Not a calendar alert"}""",
            """{"v":1,"k":"calendar","src":"owui","dk":"chat:c1:m1","t":"Standup"}""",
        )) {
            val (sid, body) = custom("owui_calendar", plaintext)
            core.handle(sid, body)
        }
        assertTrue(delivery.posted.isEmpty())
        assertTrue(delivery.cancelledLocal.isEmpty())
        val claims = ledger.claimsFor("owui:acct-1")
        assertFalse(claims.single { it.key == CALENDAR_KEY }.pushDelivered)
        assertEquals("77", claims.single { it.key == "owui:acct-1|chat:c1:m1" }.localNotificationId)
    }

    @Test
    fun aCalendarPushInTheLastSecondsBeforeItsReminderLeavesItTheAlert() {
        repeat(2) { ledger.claimReminder(CALENDAR_KEY, "1234", System.currentTimeMillis() + 2_000) }
        val (sid, body) = body("owui_calendar")
        core.handle(sid, body)
        // Its alarm may already be on its way: the reminder alerts, and keeps its claim.
        assertTrue(delivery.posted.isEmpty())
        assertTrue(delivery.cancelledLocal.isEmpty())
        val held = ledger.claimsFor("owui:acct-1").single { it.key == CALENDAR_KEY }
        assertEquals("1234", held.localNotificationId)
        assertFalse(held.pushDelivered)
    }

    @Test
    fun aCalendarPushAfterItsReminderAlertedIsDropped() {
        delivery.foreground = true
        repeat(2) { ledger.claimReminder(CALENDAR_KEY, "1234", System.currentTimeMillis() - 60_000) }
        val (sid, body) = body("owui_calendar")
        core.handle(sid, body)
        assertTrue(delivery.posted.isEmpty())
        assertTrue(delivery.forwarded.isEmpty())
        assertTrue(delivery.cancelledLocal.isEmpty())
    }

    @Test
    fun aCalendarPushThatCouldNotBePostedLeavesThePendingReminder() {
        delivery.notificationsAllowed = false
        ledger.claimReminder(CALENDAR_KEY, "1234", System.currentTimeMillis() + 600_000)
        val (sid, body) = body("owui_calendar")
        core.handle(sid, body)
        assertTrue(delivery.cancelledLocal.isEmpty())
        val held = ledger.claimsFor("owui:acct-1").single { it.key == CALENDAR_KEY }
        assertEquals("1234", held.localNotificationId)
        assertFalse(held.pushDelivered)
        assertTrue(ledger.claimReminder(CALENDAR_KEY, "1234", System.currentTimeMillis() + 600_000))
    }

    @Test
    fun aTestPushRecordsItsNonce() {
        // Even with test notifications hidden, the device proves delivery.
        config.save(PushDisplayConfig.DEFAULT.copy(enabledKinds = emptySet()))
        val (sid, body) = body("test")
        core.handle(sid, body)
        assertEquals(listOf(sid to "Nn3wq0Xk"), delivery.tests)
        assertEquals(listOf("Nn3wq0Xk"), config.takeNonces(sid))
        assertTrue(config.takeNonces(sid).isEmpty())
        assertTrue(delivery.posted.isEmpty())
    }

    private companion object {
        /** `ts` of every shared cp/1 vector, in milliseconds. */
        const val VECTOR_TS_MILLIS = 1_760_000_000_000L
    }
}
