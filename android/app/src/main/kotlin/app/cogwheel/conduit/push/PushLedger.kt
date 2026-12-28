package app.cogwheel.conduit.push

import android.util.Log
import java.io.IOException
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/**
 * Which notifications this device already showed, by app-wide dedup key
 * (`scope|dk`). Pushes and the app's own socket notifications both claim a
 * key before they post, so a reply never notifies twice.
 *
 * Claims expire after [retentionMillis] (3 days, the longest push TTL); a
 * calendar alert's after [CALENDAR_RETENTION_MILLIS], because the app claims
 * one when it schedules the reminder, up to two weeks ahead.
 */
/** What a push's claim on its dedup key found. */
sealed class PushClaim {
    /** Nothing showed it yet: show it. */
    data object Claimed : PushClaim()

    /**
     * The app's reminder under this id holds it and has not alerted yet, or
     * the app never said the system has it: the push alerts, and the reminder
     * is taken back.
     */
    data class TakesOverPending(val localNotificationId: String) : PushClaim()

    /** A push, or the app's own notification, already alerted it. */
    data object Duplicate : PushClaim()
}

class PushLedger internal constructor(
    private val file: AtomicBytesFile?,
    private val clock: () -> Long = System::currentTimeMillis,
    private val retentionMillis: Long = RETENTION_MILLIS,
    private val maxEntries: Int = MAX_ENTRIES,
) {
    class Claim(
        val key: String,
        val claimedAtMillis: Long,
        val localNotificationId: String?,
        /** When the app's scheduled reminder alerts; until then the claim is pending. */
        val alertsAtMillis: Long? = null,
        /** A push alerted after the app claimed it under [localNotificationId]. */
        val pushDelivered: Boolean = false,
        /**
         * The app meant to hand this reminder over, and has not said yet that
         * the system took it. An entry without the mark was handed over.
         */
        val planned: Boolean = false,
    ) {
        /** The app's own, and no push has shown it. */
        val heldByApp: Boolean get() = localNotificationId != null && !pushDelivered
    }

    private var claims: LinkedHashMap<String, Claim>? = null

    /**
     * Records [key] as shown. Returns false when it was already claimed, by a
     * push or by the app. [localNotificationId] is the id of a notification
     * the app posted itself, so [claimsFor] can find it again.
     */
    @Synchronized
    fun claim(key: String, localNotificationId: String?): Boolean {
        val entries = load()
        val now = clock()
        prune(entries, now)
        if (entries.containsKey(key)) return false
        entries[key] = Claim(key, now, localNotificationId)
        while (entries.size > maxEntries) {
            entries.remove(entries.keys.first())
        }
        persist(entries)
        return true
    }

    /**
     * Claims [key] for a push. One the app's notification already alerted is
     * a duplicate; one whose reminder is only planned, or has not alerted yet,
     * is the push's to alert.
     */
    @Synchronized
    fun claimForPush(key: String): PushClaim {
        val entries = load()
        val now = clock()
        prune(entries, now)
        val existing = entries[key] ?: return if (claim(key, null)) PushClaim.Claimed else PushClaim.Duplicate
        val localId = existing.localNotificationId
        val alertsAt = existing.alertsAtMillis
        // One due within the lead is left to its alarm, which may already be
        // on its way to this process: it alerts, and keeps the claim.
        // One only planned may never alert.
        val pending = existing.planned || (alertsAt != null && alertsAt > now + TAKE_OVER_LEAD_MILLIS)
        if (!existing.heldByApp || localId == null || !pending) return PushClaim.Duplicate
        // Recorded by [takeOver] once the push is shown, not here.
        return PushClaim.TakesOverPending(localId)
    }

    /**
     * Records that a push alerted for [key] in place of the app's reminder,
     * once it was shown, and returns the id that is under: the app may have
     * set it anew since the push found it, or given its claim up.
     */
    @Synchronized
    fun takeOver(key: String): String? {
        val entries = load()
        val existing = entries[key]
        if (existing == null) {
            entries[key] = Claim(key, clock(), null, pushDelivered = true)
            persist(entries)
            return null
        }
        if (!existing.heldByApp) return null
        val id = existing.localNotificationId
        entries[key] = Claim(key, existing.claimedAtMillis, id, existing.alertsAtMillis, pushDelivered = true)
        persist(entries)
        return id
    }

    /**
     * Claims [key] for the app's reminder under [localNotificationId], which
     * alerts at [alertsAtMillis]. The first claim under an id says it is
     * planned, the next that the system has it. Until it has, and until it
     * alerts, a push takes the claim over and alerts. True when the reminder
     * may be handed over, or stay: the key was free, or held by the app's own
     * reminder, planned or pending.
     */
    @Synchronized
    fun claimReminder(key: String, localNotificationId: String, alertsAtMillis: Long): Boolean {
        val entries = load()
        val now = clock()
        prune(entries, now)
        val existing = entries[key]
        val again = existing?.localNotificationId == localNotificationId
        if (existing != null) {
            val own = again || existing.planned || (existing.alertsAtMillis ?: 0) > now
            if (!existing.heldByApp || !own) return false
            if (again && !existing.planned && existing.alertsAtMillis == alertsAtMillis) return true
        }
        entries.remove(key)
        entries[key] = Claim(key, now, localNotificationId, alertsAtMillis, planned = !again)
        persist(entries)
        return true
    }

    /**
     * Gives back the app's claim under [localNotificationId], for a reminder
     * that was not handed over or was taken back before it alerted. A claim a
     * push took over stays.
     */
    @Synchronized
    fun releaseReminder(key: String, localNotificationId: String) {
        val entries = load()
        val existing = entries[key] ?: return
        if (!existing.heldByApp || existing.localNotificationId != localNotificationId) return
        entries.remove(key)
        persist(entries)
    }

    /**
     * Gives back a push's claim on [key] when its notification was not shown
     * after all, so the message can still show later. A claim the app took
     * for its own notification stays, and so does one whose push was shown.
     */
    @Synchronized
    fun release(key: String) {
        val entries = load()
        val claim = entries[key] ?: return
        if (claim.localNotificationId != null || claim.pushDelivered) return
        entries.remove(key)
        persist(entries)
    }

    /** Live claims whose key belongs to [scope]. */
    @Synchronized
    fun claimsFor(scope: String): List<Claim> {
        val entries = load()
        prune(entries, clock())
        val prefix = "$scope|"
        return entries.values.filter { it.key.startsWith(prefix) }
    }

    private fun prune(entries: LinkedHashMap<String, Claim>, now: Long) {
        // A clock that jumped backwards would otherwise pin entries forever.
        entries.values.removeAll {
            val keep = if (it.key.contains("|calendar:")) CALENDAR_RETENTION_MILLIS else retentionMillis
            now - it.claimedAtMillis !in 0..keep
        }
    }

    private fun load(): LinkedHashMap<String, Claim> {
        claims?.let { return it }
        val loaded = LinkedHashMap<String, Claim>()
        try {
            file?.readOrNull()?.let { bytes ->
                val array = JSONObject(String(bytes, Charsets.UTF_8)).getJSONArray("claims")
                for (index in 0 until array.length()) {
                    val item = array.getJSONObject(index)
                    val key = item.getString("k")
                    loaded[key] = Claim(
                        key = key,
                        claimedAtMillis = item.getLong("t"),
                        localNotificationId = if (item.isNull("l")) null else item.optString("l"),
                        alertsAtMillis = if (item.has("a")) item.getLong("a") else null,
                        pushDelivered = item.optBoolean("p"),
                        planned = item.optBoolean("n"),
                    )
                }
            }
        } catch (error: JSONException) {
            Log.w(TAG, "Push ledger corrupt, starting empty", error)
            loaded.clear()
        } catch (error: IOException) {
            Log.w(TAG, "Push ledger unreadable, starting empty", error)
            loaded.clear()
        }
        claims = loaded
        return loaded
    }

    private fun persist(entries: LinkedHashMap<String, Claim>) {
        val target = file ?: return
        val array = JSONArray()
        entries.values.forEach { claim ->
            val item = JSONObject()
                .put("k", claim.key)
                .put("t", claim.claimedAtMillis)
                .put("l", claim.localNotificationId ?: JSONObject.NULL)
            claim.alertsAtMillis?.let { item.put("a", it) }
            if (claim.pushDelivered) item.put("p", true)
            if (claim.planned) item.put("n", true)
            array.put(item)
        }
        try {
            target.write(JSONObject().put("v", 1).put("claims", array).toString().toByteArray(Charsets.UTF_8))
        } catch (error: IOException) {
            // The in-memory claim still dedupes for the life of the process.
            Log.w(TAG, "Could not persist push ledger", error)
        }
    }

    companion object {
        private const val TAG = "PushLedger"
        const val RETENTION_MILLIS = 3L * 24 * 60 * 60 * 1000
        const val CALENDAR_RETENTION_MILLIS = 15L * 24 * 60 * 60 * 1000
        const val MAX_ENTRIES = 2000
        const val TAKE_OVER_LEAD_MILLIS = 5_000L
    }
}
