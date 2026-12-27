package app.cogwheel.conduit

import java.io.FileNotFoundException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import org.json.JSONArray
import org.json.JSONObject

internal data class PendingSharePayloadQueue(
    val backlog: List<String> = emptyList(),
    val current: String? = null
) {
    fun retireCurrent(
        replacementId: String? = null,
        idForRaw: (String) -> String?
    ): PendingSharePayloadQueue {
        val raw = current ?: return this
        val currentId = idForRaw(raw)
        if (replacementId != null && currentId == replacementId) {
            return copy(current = null)
        }
        val alreadyQueued = backlog.any { queued ->
            queued == raw || (currentId != null && idForRaw(queued) == currentId)
        }
        return PendingSharePayloadQueue(
            backlog = if (alreadyQueued) backlog else backlog + raw,
            current = null
        )
    }

    fun withCurrent(raw: String?): PendingSharePayloadQueue = copy(current = raw)

    /**
     * Admits a completed payload only while both durable queue budgets hold.
     * Existing records are never evicted to make room for a newer share.
     */
    fun admitCurrent(
        raw: String?,
        replacementId: String? = null,
        idForRaw: (String) -> String?,
        stagedBytesForRaw: (String) -> Long?,
        maxRecords: Int = MAX_PENDING_SHARE_PAYLOAD_RECORDS,
        maxStagedBytes: Long = MAX_PENDING_SHARE_STAGED_BYTES
    ): PendingSharePayloadAdmission {
        require(maxRecords > 0)
        require(maxStagedBytes >= 0L)

        val retired = retireCurrent(
            replacementId = replacementId,
            idForRaw = idForRaw
        )
        if (raw == null) {
            return PendingSharePayloadAdmission(retired, true)
        }

        val candidate = retired.withCurrent(raw)
        val records = candidate.backlog + listOfNotNull(candidate.current)
        if (records.size > maxRecords) {
            return PendingSharePayloadAdmission(retired, false)
        }

        var totalBytes = 0L
        for (record in records) {
            val recordBytes = stagedBytesForRaw(record)
                ?.takeIf { it >= 0L }
                ?: return PendingSharePayloadAdmission(retired, false)
            if (recordBytes > maxStagedBytes - totalBytes) {
                return PendingSharePayloadAdmission(retired, false)
            }
            totalBytes += recordBytes
        }
        return PendingSharePayloadAdmission(candidate, true)
    }

    fun peek(): PendingSharePayloadSelection? {
        return if (backlog.isNotEmpty()) {
            PendingSharePayloadSelection(backlog.first(), 0)
        } else {
            current?.let { PendingSharePayloadSelection(it, null) }
        }
    }

    fun removing(selection: PendingSharePayloadSelection): PendingSharePayloadQueue {
        val index = selection.backlogIndex
        if (index == null) {
            return if (current == selection.raw) copy(current = null) else this
        }
        if (backlog.getOrNull(index) != selection.raw) return this
        return copy(backlog = backlog.toMutableList().apply { removeAt(index) })
    }

    fun acknowledge(
        expectedId: String,
        idForRaw: (String) -> String?
    ): PendingSharePayloadAcknowledgement {
        val selection = peek()
            ?: return PendingSharePayloadAcknowledgement(this, false)
        val acknowledged = idForRaw(selection.raw) == expectedId
        return PendingSharePayloadAcknowledgement(
            queue = if (acknowledged) removing(selection) else this,
            acknowledged = acknowledged
        )
    }

    val hasRecords: Boolean
        get() = backlog.isNotEmpty() || current != null
}

/**
 * Serializes share-import ownership changes with their durable mutations.
 *
 * URI staging happens on background threads while new Android intents arrive
 * on the activity thread. Keeping the final current-id check inside the same
 * monitor as the durable state write prevents an older import from
 * publishing its payload after a newer import has taken ownership.
 */
internal class PendingShareImportCoordinator {
    private val monitor = Any()
    private var activeImportId: String? = null

    fun begin(
        id: String,
        onBeforeOwnershipLock: () -> Unit = {},
        durableBegin: () -> Boolean
    ): Boolean {
        // Test-visible admission boundary: a waiter can prove it reached the
        // ownership monitor while another durable transition still holds it.
        onBeforeOwnershipLock()
        return synchronized(monitor) {
            // The source URI grant is not itself durable. Keep an in-flight import
            // as the sole owner; callers preserve a newer original Intent when
            // this returns false, allowing Flutter's share plugin to consume it.
            if (activeImportId != null) return@synchronized false
            durableBegin().also { began ->
                if (began) activeImportId = id
            }
        }
    }

    fun finalizeIfCurrent(
        id: String,
        durableFinalize: () -> Boolean
    ): PendingShareFinalization = synchronized(monitor) {
        if (activeImportId != id) {
            PendingShareFinalization.SUPERSEDED
        } else if (durableFinalize()) {
            PendingShareFinalization.COMMITTED
        } else {
            PendingShareFinalization.FAILED
        }
    }

    fun runIfCurrent(id: String, action: () -> Unit): Boolean = synchronized(monitor) {
        if (activeImportId != id) return@synchronized false
        action()
        true
    }

    fun finishIfCurrent(id: String, action: () -> Unit): Boolean = synchronized(monitor) {
        if (activeImportId != id) return@synchronized false
        try {
            action()
        } finally {
            activeImportId = null
        }
        true
    }

    /**
     * Runs restart recovery only when this process has no live import worker.
     * Activity recreation shares this coordinator and therefore cannot reclaim
     * files from the process-wide worker that still owns them.
     */
    fun reconcileIfIdle(action: () -> Boolean): Boolean = synchronized(monitor) {
        if (activeImportId != null) return@synchronized false
        action()
    }

    fun <T> locked(action: () -> T): T = synchronized(monitor, action)
}

/** Process-wide import ownership survives FlutterActivity recreation. */
internal object PendingShareImportRuntime {
    val coordinator = PendingShareImportCoordinator()
    val executor: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "conduit-share-import")
    }

    @Volatile
    var isImportInProgress: Boolean = false
}

internal data class PendingShareDurableState(
    val queue: PendingSharePayloadQueue = PendingSharePayloadQueue(),
    val status: String? = null
)

internal fun encodePendingShareState(state: PendingShareDurableState): String {
    return JSONObject()
        .put("version", 1)
        .put("backlog", JSONArray(state.queue.backlog))
        .apply {
            state.queue.current?.let { put("current", it) }
            state.status?.let { put("status", it) }
        }
        .toString()
}

internal fun decodePendingShareState(raw: String): PendingShareDurableState? {
    return try {
        val json = JSONObject(raw)
        if (json.optInt("version", -1) != 1) return null
        val backlogJson = json.optJSONArray("backlog") ?: JSONArray()
        val backlog = buildList(backlogJson.length()) {
            for (index in 0 until backlogJson.length()) {
                val record = backlogJson.opt(index) as? String ?: return null
                if (record.isEmpty()) return null
                add(record)
            }
        }
        val currentValue = json.opt("current")
        val current = when (currentValue) {
            null, JSONObject.NULL -> null
            is String -> currentValue.takeIf { it.isNotEmpty() } ?: return null
            else -> return null
        }
        val statusValue = json.opt("status")
        val status = when (statusValue) {
            null, JSONObject.NULL -> null
            is String -> statusValue.takeIf { it.isNotEmpty() } ?: return null
            else -> return null
        }
        PendingShareDurableState(
            queue = PendingSharePayloadQueue(backlog = backlog, current = current),
            status = status
        )
    } catch (_: Exception) {
        null
    }
}

/**
 * Loads the durable pending-share state, self-healing an undecodable file.
 *
 * A state file that exists but no longer decodes (corruption, or a version
 * this build does not understand after an upgrade/downgrade) would otherwise
 * disable native share staging forever: durable begins fail, takes and acks
 * return nothing, and the bare file keeps hasPendingStagedSharePayload()
 * true, so Dart polls for a payload that can never be taken. Healing
 * atomically rewrites an empty state instead of deleting the file, because a
 * deleted file would re-enter the legacy SharedPreferences migration and
 * could resurrect already-consumed payloads.
 *
 * Callers hold the import coordinator monitor for both the read and the
 * healing write, so the contents being judged cannot belong to a concurrent
 * writer. Transient read failures ([readRaw] throwing after the file was
 * found) are never healed destructively; only successfully read contents
 * that fail to decode are reset.
 */
internal fun loadPendingShareState(
    readRaw: () -> String,
    migrateLegacy: () -> PendingShareDurableState?,
    writeState: (PendingShareDurableState) -> Boolean,
    logWarning: (String) -> Unit
): PendingShareDurableState? {
    val raw = try {
        readRaw()
    } catch (_: FileNotFoundException) {
        return migrateLegacy()
    } catch (error: Exception) {
        logWarning("Pending share state read failed (${error.javaClass.simpleName})")
        return null
    }
    decodePendingShareState(raw)?.let { return it }

    val healed = PendingShareDurableState()
    if (!writeState(healed)) {
        logWarning("Pending share state was malformed; healing reset was deferred")
        return null
    }
    logWarning("Pending share state was malformed; reset to an empty state")
    return healed
}
