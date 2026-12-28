package app.cogwheel.conduit.push

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], manifest = Config.NONE)
class PushLedgerTest {
    private var now = 1_760_000_000_000L

    private fun ledger(file: AtomicBytesFile? = null, maxEntries: Int = PushLedger.MAX_ENTRIES) =
        PushLedger(file, clock = { now }, maxEntries = maxEntries)

    @Test
    fun aKeyIsClaimedOnce() {
        val ledger = ledger()
        assertTrue(ledger.claim("owui:a|chat:c:m", null))
        assertFalse(ledger.claim("owui:a|chat:c:m", null))
        assertFalse(ledger.claim("owui:a|chat:c:m", "17"))
        // Same dk under another account is a different message.
        assertTrue(ledger.claim("owui:b|chat:c:m", null))
    }

    @Test
    fun theAppsSecondClaimChangesNothing() {
        // Dart claims again right after posting; on Android a push never
        // took the key over, so the answer is just false.
        val ledger = ledger()
        assertTrue(ledger.claim("owui:a|chat:c:m", "17"))
        assertFalse(ledger.claim("owui:a|chat:c:m", "17"))
        assertEquals("17", ledger.claimsFor("owui:a").single().localNotificationId)
        assertFalse(ledger.claim("owui:a|chat:c:m", null))
    }

    /** Claims [key] before and after the reminder is handed over, as the app does. */
    private fun PushLedger.handOver(key: String, id: String, alertsAt: Long) {
        assertTrue(claimReminder(key, id, alertsAt))
        assertTrue(claimReminder(key, id, alertsAt))
    }

    @Test
    fun aPushAlertsForAReminderTheSystemNeverGot() {
        val file = AtomicBytesFile(tempFile("ledger-planned.json"))
        val alertsAt = now + 600_000
        val stopped = ledger(file)
        listOf("pushed", "reopened").forEach { assertTrue(stopped.claimReminder(it, "7", alertsAt)) }

        // The app was stopped before it handed the reminder over.
        now = alertsAt + 60_000
        val later = ledger(file)
        assertEquals(PushClaim.TakesOverPending("7"), later.claimForPush("pushed"))
        // Not shown after all: the next push still alerts, and once only.
        assertEquals(PushClaim.TakesOverPending("7"), later.claimForPush("pushed"))
        later.takeOver("pushed")
        assertEquals(PushClaim.Duplicate, ledger(file).claimForPush("pushed"))

        // Opened again, the app reminds under a new id.
        later.handOver("reopened", "9", now)
        assertEquals(PushClaim.Duplicate, ledger(file).claimForPush("reopened"))
    }

    @Test
    fun aPushTakesOverTheReminderSetAnewWhileItWasPrepared() {
        val ledger = ledger(AtomicBytesFile(tempFile("ledger-anew.json")))
        assertTrue(ledger.claimReminder("k", "7", now + 600_000))
        assertEquals(PushClaim.TakesOverPending("7"), ledger.claimForPush("k"))
        // The app, opened again, sets one under a new id meanwhile.
        ledger.handOver("k", "9", now + 600_000)
        assertEquals("9", ledger.takeOver("k"))
        assertFalse(ledger.claimReminder("k", "9", now + 600_000))
        assertEquals(PushClaim.Duplicate, ledger.claimForPush("k"))
    }

    @Test
    fun aPushShownForAReminderGivenUpMeanwhileIsRecorded() {
        val ledger = ledger(AtomicBytesFile(tempFile("ledger-given-up.json")))
        assertTrue(ledger.claimReminder("k", "7", now + 600_000))
        assertEquals(PushClaim.TakesOverPending("7"), ledger.claimForPush("k"))
        // The system refused the reminder, so the app gave its claim back.
        ledger.releaseReminder("k", "7")
        assertNull(ledger.takeOver("k"))
        // A repeat of it that is not shown takes nothing back.
        ledger.release("k")
        assertFalse(ledger.claimReminder("k", "9", now + 600_000))
        assertEquals(PushClaim.Duplicate, ledger.claimForPush("k"))
    }

    @Test
    fun entriesWithoutThePlannedMarkCountAsHandedOver() {
        val raw = tempFile("ledger-before-planned.json")
        raw.writeText("""{"v":1,"claims":[{"k":"k","t":${now - 100_000},"l":"7","a":${now - 50_000}}]}""")
        val ledger = ledger(AtomicBytesFile(raw))
        assertFalse(ledger.claimReminder("k", "9", now))
        assertEquals(PushClaim.Duplicate, ledger.claimForPush("k"))
    }

    @Test
    fun aPushBeforeAPendingReminderTakesItOverAndAfterItIsADuplicate() {
        val ledger = ledger()
        val alertsAt = now + 600_000
        ledger.handOver("pending", "7", alertsAt)
        ledger.handOver("fired", "8", alertsAt)

        assertEquals(PushClaim.TakesOverPending("7"), ledger.claimForPush("pending"))
        // Shown: the app's next claim finds the push alerted, and takes its
        // reminder back.
        ledger.takeOver("pending")
        assertFalse(ledger.claimReminder("pending", "7", alertsAt))

        now = alertsAt
        assertEquals(PushClaim.Duplicate, ledger.claimForPush("fired"))
    }

    @Test
    fun theAppsOwnPendingClaimCanBeRenewedOrGivenBack() {
        val file = AtomicBytesFile(tempFile("ledger-reminder.json"))
        val ledger = ledger(file)
        val key = "owui:a|calendar:e:1"
        val later = now + 600_000
        assertTrue(ledger.claimReminder(key, "7", later))
        // Each sync asks again for a reminder it keeps, and a replacement takes
        // the place of the one it replaces.
        assertTrue(ledger.claimReminder(key, "7", later))
        assertTrue(ledger(file).claimReminder(key, "9", later))

        // Not handed over: given back, so a push for that start alerts.
        val reread = ledger(file)
        reread.releaseReminder(key, "7")
        assertEquals("9", reread.claimsFor("owui:a").single().localNotificationId)
        reread.releaseReminder(key, "9")
        assertEquals(PushClaim.Claimed, reread.claimForPush(key))

        // A take-over that was not shown gives the reminder its claim back; one
        // that was shown is not the app's to give back.
        // A push's take-over is only recorded once it was shown: until then
        // the reminder's claim stands as it was, and no release removes it.
        val pending = "owui:a|calendar:e:2"
        assertTrue(reread.claimReminder(pending, "3", later))
        assertEquals(PushClaim.TakesOverPending("3"), reread.claimForPush(pending))
        reread.release(pending)
        val held = reread.claimsFor("owui:a").single { it.key == pending }
        assertEquals("3", held.localNotificationId)
        assertEquals(later, held.alertsAtMillis)
        assertFalse(held.pushDelivered)

        // Shown: the push's for good, and not the app's to give back.
        reread.takeOver(pending)
        reread.releaseReminder(pending, "3")
        assertFalse(reread.claimReminder(pending, "3", later))
        assertEquals(PushClaim.Duplicate, ledger(file).claimForPush(pending))
    }

    @Test
    fun aReleasedPushClaimFreesTheKey() {
        val file = AtomicBytesFile(tempFile("ledger-release.json"))
        val ledger = ledger(file)
        assertTrue(ledger.claim("owui:a|chat:c:m", null))
        ledger.release("owui:a|chat:c:m")
        assertTrue(ledger(file).claim("owui:a|chat:c:m", "17"))
    }

    @Test
    fun releasingNeverFreesTheAppsOwnClaim() {
        val ledger = ledger()
        assertTrue(ledger.claim("owui:a|chat:c:m", "17"))
        ledger.release("owui:a|chat:c:m")
        ledger.release("owui:a|chat:c:other")
        assertFalse(ledger.claim("owui:a|chat:c:m", null))
    }

    @Test
    fun claimsExpireAfterThreeDays() {
        val ledger = ledger()
        assertTrue(ledger.claim("k", null))
        now += PushLedger.RETENTION_MILLIS
        assertFalse(ledger.claim("k", null))
        now += 1
        assertTrue(ledger.claim("k", null))
    }

    @Test
    fun aCalendarAlertsClaimOutlastsItsReminder() {
        // The app claims an occurrence when it schedules the reminder, up to
        // fourteen days ahead; a push for it must still find that claim.
        val ledger = ledger()
        val key = "owui:a|calendar:e:1"
        assertTrue(ledger.claim(key, "7"))
        now += PushLedger.CALENDAR_RETENTION_MILLIS
        assertFalse(ledger.claim(key, null))
        now += 1
        assertTrue(ledger.claim(key, null))
        assertTrue(PushLedger.CALENDAR_RETENTION_MILLIS > 14L * 24 * 60 * 60 * 1000)
    }

    @Test
    fun aClockGoingBackwardsDoesNotPinClaims() {
        val ledger = ledger()
        assertTrue(ledger.claim("k", null))
        now -= 60_000
        assertTrue(ledger.claim("k", null))
    }

    @Test
    fun claimsSurviveAProcessRestart() {
        val file = AtomicBytesFile(tempFile("ledger.json"))
        assertTrue(ledger(file).claim("owui:a|chat:c:m", "42"))

        val reloaded = ledger(file)
        assertFalse(reloaded.claim("owui:a|chat:c:m", null))
        val claims = reloaded.claimsFor("owui:a")
        assertEquals(1, claims.size)
        assertEquals("42", claims.single().localNotificationId)
    }

    @Test
    fun claimsForMatchesTheWholeScope() {
        val ledger = ledger()
        ledger.claim("owui:a|chat:c:1", "1")
        ledger.claim("owui:ab|chat:c:2", "2")
        ledger.claim("hermes:x|hermes:s:t", null)
        assertEquals(listOf("owui:a|chat:c:1"), ledger.claimsFor("owui:a").map { it.key })
    }

    @Test
    fun oldestClaimsGoFirstPastTheCap() {
        val ledger = ledger(maxEntries = 3)
        (1..4).forEach { ledger.claim("k$it", null) }
        assertTrue(ledger.claim("k1", null))
        assertFalse(ledger.claim("k4", null))
    }

    @Test
    fun aCorruptFileStartsEmpty() {
        val raw = tempFile("ledger-corrupt.json")
        raw.writeText("{not json")
        val ledger = ledger(AtomicBytesFile(raw))
        assertTrue(ledger.claim("k", null))
        assertFalse(ledger(AtomicBytesFile(raw)).claim("k", null))
    }

    @Test
    fun concurrentClaimsHaveExactlyOneWinner() {
        val ledger = ledger(AtomicBytesFile(tempFile("ledger-race.json")))
        val pool = Executors.newFixedThreadPool(8)
        val start = CountDownLatch(1)
        val winners = AtomicInteger()
        repeat(32) {
            pool.execute {
                start.await()
                if (ledger.claim("owui:a|chat:c:m", null)) winners.incrementAndGet()
            }
        }
        start.countDown()
        pool.shutdown()
        assertTrue(pool.awaitTermination(10, TimeUnit.SECONDS))
        assertEquals(1, winners.get())
    }
}
