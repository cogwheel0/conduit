package app.cogwheel.conduit.push

import java.text.DateFormat
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/** What a shown push looks like. Plain data, so the rules are unit-testable. */
data class PushNotificationContent(
    /** `scope|dk`: a repeat of the same message replaces the notification. */
    val tag: String,
    /** `scope|g`, so threads from different accounts never merge. */
    val group: String?,
    val title: String,
    val body: String,
    /** The account or connection name, when the user has several. */
    val subtitle: String?,
    val silent: Boolean,
    /**
     * A waiting prompt too old to answer (PROTOCOL section 7): posted without
     * sound or heads-up, and never handed to Dart, which would alert.
     */
    val quiet: Boolean = false,
    /**
     * A calendar alert's id, shared with the app's own reminder for the same
     * occurrence (same [tag] too), so whichever comes second replaces the
     * first without alerting again. Null: the usual push id.
     */
    val notificationId: Int? = null,
    val onlyAlertOnce: Boolean = false,
    /**
     * The channel to post on, when not the messages one: a calendar alert
     * goes on the calendar reminders' channel, so its system settings govern
     * both.
     */
    val channelId: String? = null,
    /** The lock-screen stand-in when the user hides sensitive content. */
    val publicTitle: String,
    val publicBody: String,
    val timestampMillis: Long?,
) {
    companion object {
        /** The channel the app's calendar reminders post on. */
        const val CALENDAR_CHANNEL_ID = "conduit_calendar"
    }
}

sealed class PushDecision {
    data class Drop(val reason: String) : PushDecision()
    data class Show(val content: PushNotificationContent) : PushDecision()
}

/** Decides whether and how a decrypted push is shown (PROTOCOL section 7). */
object PushPresenter {
    fun tag(scope: String, dedupKey: String): String = "$scope|$dedupKey"

    /** A waiting prompt older than this has very likely expired on its server. */
    const val WAITING_FRESH_FOR_MILLIS = 15 * 60_000L

    fun decide(
        scope: String,
        payload: PushPayload,
        config: PushDisplayConfig,
        nowMillis: Long = System.currentTimeMillis(),
        zone: TimeZone = TimeZone.getDefault(),
        locale: Locale = Locale.getDefault(),
        use24Hour: Boolean = false,
    ): PushDecision {
        if (!config.enabled) return PushDecision.Drop("push disabled")
        if (payload.kind !in config.enabledKinds) return PushDecision.Drop("kind ${payload.kind} disabled")
        if (scope in config.disabledScopes) return PushDecision.Drop("scope disabled")
        if (config.scopeDisables(scope, payload.kind)) {
            return PushDecision.Drop("kind ${payload.kind} disabled for scope")
        }

        val isTest = payload.kind == PushPayload.KIND_TEST
        val lateWaiting = payload.kind == PushPayload.KIND_WAITING &&
            payload.timestamp > 0 &&
            nowMillis - payload.timestamp * 1000 > WAITING_FRESH_FOR_MILLIS
        val tag = tag(scope, payload.dedupKey)
        val calendar = payload.kind == PushPayload.KIND_CALENDAR
        return PushDecision.Show(
            PushNotificationContent(
                tag = tag,
                group = payload.group?.let { "$scope|$it" },
                title = if (isTest) config.string(PushDisplayConfig.TEST_TITLE) else title(payload, config),
                body = when {
                    isTest -> config.string(PushDisplayConfig.TEST_BODY)
                    calendar -> startsAt(payload, config, zone, locale, use24Hour)
                    else -> body(payload, config)
                },
                subtitle = if (config.showScopeLabel) {
                    config.scopeLabels[scope]?.takeIf { it.isNotBlank() }
                } else {
                    null
                },
                silent = !config.sound || lateWaiting,
                quiet = lateWaiting,
                notificationId = if (calendar) calendarNotificationId(tag) else null,
                onlyAlertOnce = calendar,
                channelId = if (calendar) PushNotificationContent.CALENDAR_CHANNEL_ID else null,
                publicTitle = config.string(PushDisplayConfig.FALLBACK_TITLE),
                publicBody = config.string(PushDisplayConfig.FALLBACK_BODY),
                timestampMillis = payload.timestamp.takeIf { it > 0 }?.let { it * 1000 },
            )
        )
    }

    private fun title(payload: PushPayload, config: PushDisplayConfig): String {
        val title = payload.title.trim()
        val author = payload.author?.trim()?.takeIf { it.isNotEmpty() }
        if (payload.kind == PushPayload.KIND_CHANNEL && author != null) {
            // Matches the in-app channel notification: "Author (#channel)".
            return if (title.isEmpty()) author else "$author ($title)"
        }
        if (title.isNotEmpty()) return title
        return config.string(
            when (payload.kind) {
                PushPayload.KIND_REPLY -> PushDisplayConfig.REPLY_TITLE
                PushPayload.KIND_REPLY_FAILED -> PushDisplayConfig.REPLY_FAILED_TITLE
                PushPayload.KIND_CHANNEL -> PushDisplayConfig.CHANNEL_TITLE
                PushPayload.KIND_CRON -> PushDisplayConfig.CRON_TITLE
                PushPayload.KIND_WAITING -> PushDisplayConfig.WAITING_TITLE
                PushPayload.KIND_CALENDAR -> PushDisplayConfig.CALENDAR_TITLE
                else -> PushDisplayConfig.FALLBACK_TITLE
            }
        )
    }

    /**
     * The id a calendar alert posts under, from its `scope|dk` tag (FNV-1a
     * 32-bit, low 30 bits with bit 30 set); the app computes the same for its
     * reminder (push/test-vectors/calendar_notification_ids.json).
     */
    fun calendarNotificationId(tag: String): Int {
        var hash = 0x811c9dc5.toInt()
        for (byte in tag.toByteArray(Charsets.UTF_8)) {
            hash = (hash xor (byte.toInt() and 0xff)) * 0x01000193
        }
        return 0x40000000 or (hash and 0x3fffffff)
    }

    /** Never the server's text for a calendar alert: the device writes when it starts. */
    /**
     * As the app's own reminder writes it: `HH:mm` when the device uses a
     * 24-hour clock, else the locale's short time.
     */
    private fun startsAt(
        payload: PushPayload,
        config: PushDisplayConfig,
        zone: TimeZone,
        locale: Locale,
        use24Hour: Boolean,
    ): String {
        val start = payload.ids["start"]?.toLongOrNull() ?: return ""
        val format = (
            if (use24Hour) SimpleDateFormat("HH:mm", locale) else DateFormat.getTimeInstance(DateFormat.SHORT, locale)
            ).apply { timeZone = zone }
        val time = format.format(Date(start / 1_000_000))
        return config.string(PushDisplayConfig.CALENDAR_STARTS_AT).replace("{time}", time)
    }

    private fun body(payload: PushPayload, config: PushDisplayConfig): String {
        // Never the server's text for a waiting prompt: the prompt stays on the server.
        if (payload.kind == PushPayload.KIND_WAITING) return config.string(PushDisplayConfig.WAITING_BODY)
        val body = payload.body.trim()
        if (body.isNotEmpty()) return body
        return if (payload.kind == PushPayload.KIND_REPLY_FAILED) {
            config.string(PushDisplayConfig.REPLY_FAILED_BODY)
        } else {
            ""
        }
    }
}
