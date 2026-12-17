package app.cogwheel.conduit.push

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PushPresenterTest {
    private val strings = mapOf(
        PushDisplayConfig.FALLBACK_TITLE to "Conduit",
        PushDisplayConfig.FALLBACK_BODY to "Nouvelle notification",
        PushDisplayConfig.REPLY_TITLE to "Nouvelle réponse",
        PushDisplayConfig.REPLY_FAILED_TITLE to "Échec",
        PushDisplayConfig.REPLY_FAILED_BODY to "La réponse a échoué.",
        PushDisplayConfig.CHANNEL_TITLE to "Canal",
        PushDisplayConfig.CRON_TITLE to "Tâche planifiée",
        PushDisplayConfig.CRON_FAILED_BODY to "Tâche échouée",
        PushDisplayConfig.TEST_TITLE to "Test réussi",
        PushDisplayConfig.TEST_BODY to "Chiffré de bout en bout.",
        PushDisplayConfig.WAITING_TITLE to "Une discussion attend",
        PushDisplayConfig.WAITING_BODY to "Votre réponse est attendue",
        PushDisplayConfig.CALENDAR_STARTS_AT to "Commence à {time}",
    )
    private val config = PushDisplayConfig.DEFAULT.copy(
        scopeLabels = mapOf("owui:acct-1" to "Work", "owui:acct-2" to "Home"),
        strings = strings,
    )

    private fun case(name: String): Pair<String, PushPayload> {
        val case = PushVectors.cases().first { it.getString("name") == name }
        return case.getString("scope") to PushPayload.parse(case.bytes("plaintext"))!!
    }

    private fun show(name: String, config: PushDisplayConfig = this.config): PushNotificationContent {
        val (scope, payload) = case(name)
        val decision = PushPresenter.decide(scope, payload, config)
        assertTrue("$name: $decision", decision is PushDecision.Show)
        return (decision as PushDecision.Show).content
    }

    private fun drop(name: String, config: PushDisplayConfig): String {
        val (scope, payload) = case(name)
        val decision = PushPresenter.decide(scope, payload, config)
        assertTrue("$name: $decision", decision is PushDecision.Drop)
        return (decision as PushDecision.Drop).reason
    }

    @Test
    fun aReplyShowsItsTitleBodyTagAndGroup() {
        val content = show("owui_reply")
        assertEquals("Trip ideas", content.title)
        assertEquals("Here are three routes along the coast:", content.body)
        assertEquals("owui:acct-1|chat:4f1c2a7e:b9d0e3f1", content.tag)
        assertEquals("owui:acct-1|chat:4f1c2a7e", content.group)
        assertEquals(1_760_000_000_000L, content.timestampMillis)
        assertNull(content.subtitle)
        assertFalse(content.silent)
        assertEquals("Conduit", content.publicTitle)
        assertEquals("Nouvelle notification", content.publicBody)
    }

    @Test
    fun theTagMatchesTheAppDedupKey() {
        PushVectors.cases().forEach { case ->
            val payload = PushPayload.parse(case.bytes("plaintext"))!!
            val decision = PushPresenter.decide(case.getString("scope"), payload, config)
            assertEquals(case.getString("app_dedup_key"), (decision as PushDecision.Show).content.tag)
        }
    }

    @Test
    fun aFailedReplyWithoutPreviewUsesTheLocalizedBody() {
        val content = show("owui_reply_failed")
        assertEquals("Trip ideas", content.title)
        assertEquals("La réponse a échoué.", content.body)
    }

    @Test
    fun aChannelMessageLeadsWithItsAuthor() {
        val content = show("owui_channel_unicode")
        assertEquals("Zoë 🦊 (#général)", content.title)
        assertTrue(content.body.startsWith("Réunion"))
        assertEquals("owui:acct-2|channel:ch-9", content.group)
    }

    @Test
    fun aTestPushUsesTheTestStrings() {
        val content = show("test")
        assertEquals("Test réussi", content.title)
        assertEquals("Chiffré de bout en bout.", content.body)
        assertNull(content.group)
    }

    @Test
    fun emptyTitlesFallBackPerKind() {
        val scope = "hermes:c"
        fun titleOf(kind: String) = (PushPresenter.decide(
            scope,
            PushPayload.parse("""{"v":1,"k":"$kind","dk":"x"}""".toByteArray())!!,
            config,
        ) as PushDecision.Show).content.title
        assertEquals("Nouvelle réponse", titleOf("reply"))
        assertEquals("Échec", titleOf("reply_failed"))
        assertEquals("Canal", titleOf("channel"))
        assertEquals("Tâche planifiée", titleOf("cron"))
    }

    @Test
    fun aCalendarAlertShowsItsTitleAndWhenItStartsOnTheCalendarChannel() {
        val (scope, payload) = case("owui_calendar")
        val decision = PushPresenter.decide(
            scope, payload, config,
            zone = java.util.TimeZone.getTimeZone("UTC"), locale = java.util.Locale.UK,
        ) as PushDecision.Show
        val content = decision.content
        assertEquals("Design review", content.title)
        assertEquals("Commence à 09:53", content.body)
        // The device's 24-hour choice, as the app's own reminder reads it.
        fun startsAt(use24Hour: Boolean) = (PushPresenter.decide(
            scope, payload, config,
            zone = java.util.TimeZone.getTimeZone("UTC"), locale = java.util.Locale.US, use24Hour = use24Hour,
        ) as PushDecision.Show).content.body
        assertEquals("Commence à 09:53", startsAt(use24Hour = true))
        assertTrue(startsAt(use24Hour = false), startsAt(use24Hour = false).contains("AM"))
        assertEquals("owui:acct-1|calendar:e5a9c1d0:1760003600000000000", content.tag)
        // On the calendar's own channel, as the reminders, so its system
        // settings govern both.
        assertEquals(PushNotificationContent.CALENDAR_CHANNEL_ID, content.channelId)
        assertNull(show("owui_reply").channelId)
        // Never the server's text; an untitled event, and one without a start.
        val bare = PushPayload.parse("""{"v":1,"k":"calendar","dk":"c","b":"Room 4"}""".toByteArray())!!
        val plain = (PushPresenter.decide("s", bare, PushDisplayConfig.DEFAULT) as PushDecision.Show).content
        assertEquals("Untitled Event", plain.title)
        assertEquals("", plain.body)
    }

    @Test
    fun aFailedScheduledTaskNamesItAndSaysItFailed() {
        val content = show("owui_cron_failed")
        assertEquals("Weekly report", content.title)
        assertEquals("Tâche échouée", content.body)
        assertEquals("owui:acct-1|cron:7c4e2b9a", content.group)
        // Never a server's text, and a generic title for an unnamed task.
        val unnamed = PushPayload.parse("""{"v":1,"k":"cron_failed","dk":"c","b":"secret"}""".toByteArray())!!
        val decision = PushPresenter.decide("s", unnamed, PushDisplayConfig.DEFAULT) as PushDecision.Show
        // An unnamed task is titled as a finished one is.
        assertEquals("Scheduled task", decision.content.title)
        assertEquals("The scheduled task failed.", decision.content.body)
        // Gated with the scheduled tasks it belongs to.
        drop("owui_cron_failed", config.copy(enabledKinds = PushPayload.KINDS - PushPayload.KIND_CRON_FAILED))
    }

    @Test
    fun missingStringsFallBackToEnglish() {
        val content = show("owui_reply_failed", PushDisplayConfig.DEFAULT)
        assertEquals("The response could not be completed.", content.body)
        assertEquals("New notification", content.publicBody)
    }

    @Test
    fun theScopeLabelShowsOnlyWhenAsked() {
        assertNull(show("owui_reply").subtitle)
        assertEquals("Work", show("owui_reply", config.copy(showScopeLabel = true)).subtitle)
        assertNull(show("hermes_reply", config.copy(showScopeLabel = true)).subtitle)
    }

    @Test
    fun soundOffPostsSilently() {
        assertTrue(show("owui_reply", config.copy(sound = false)).silent)
    }

    @Test
    fun theMasterSwitchKindsAndScopesDrop() {
        drop("owui_reply", config.copy(enabled = false))
        drop("hermes_cron", config.copy(enabledKinds = PushPayload.KINDS - PushPayload.KIND_CRON))
        show("hermes_reply", config.copy(enabledKinds = PushPayload.KINDS - PushPayload.KIND_CRON))
        drop("owui_channel_unicode", config.copy(disabledScopes = setOf("owui:acct-2")))
        show("owui_reply", config.copy(disabledScopes = setOf("owui:acct-2")))
        drop("test", config.copy(enabledKinds = emptySet()))

        // A kind one scope has off itself, while another scope keeps it on.
        val hermes = "hermes:5d3e8c1a-0b7f-4c2e-9a6d-1f2e3d4c5b6a"
        val perScope = config.copy(
            scopeDisabledKinds = mapOf(
                hermes to setOf(PushPayload.KIND_CRON),
                "owui:acct-1" to setOf("channel"),
            ),
        )
        drop("hermes_cron", perScope)
        show("hermes_reply", perScope)
        show("owui_channel_unicode", perScope)
    }

    private fun showAt(payload: PushPayload, nowMillis: Long, scope: String = "hermes:c1"): PushNotificationContent {
        val decision = PushPresenter.decide(scope, payload, config, nowMillis)
        assertTrue("$decision", decision is PushDecision.Show)
        return (decision as PushDecision.Show).content
    }

    // A waiting prompt shows the chat's title and a line the device writes:
    // never text from the server, whatever it sent.
    @Test
    fun aWaitingPromptShowsTheChatAndTheDevicesOwnLine() {
        val (_, waiting) = case("hermes_waiting")
        val sent = waiting.timestamp * 1000
        val content = showAt(waiting, sent + 60_000)
        assertEquals("Refactor plan", content.title)
        assertEquals("Votre réponse est attendue", content.body)
        assertEquals("hermes:c1|hermes:20261010_101500_ab12cd", content.group)
        assertFalse(content.silent)

        val withText = PushPayload.parse(
            """{"v":1,"k":"waiting","dk":"w","ts":1760000000,"b":"rm -rf ~/work"}""".toByteArray(),
        )!!
        val untitled = showAt(withText, sent + 60_000)
        assertEquals("Une discussion attend", untitled.title)
        assertEquals("Votre réponse est attendue", untitled.body)
    }

    // The prompt has very likely expired by then: it lands silently.
    @Test
    fun aWaitingPromptOlderThanFifteenMinutesPostsSilently() {
        val (_, waiting) = case("hermes_waiting")
        val (_, reply) = case("hermes_reply")
        val sent = waiting.timestamp * 1000
        assertFalse(showAt(waiting, sent + 15 * 60_000).silent)
        assertTrue(showAt(waiting, sent + 15 * 60_000 + 1_000).silent)
        assertFalse(showAt(reply, sent + 24 * 60 * 60_000).silent)
    }
}
