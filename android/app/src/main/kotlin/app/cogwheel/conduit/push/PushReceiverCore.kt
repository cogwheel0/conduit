package app.cogwheel.conduit.push

/** Where the receiver's decisions go. Android in production, fakes in tests. */
interface PushDelivery {
    /** Runs [block] on the main thread, returning once it ran. */
    fun runOnMain(block: () -> Unit)

    /**
     * Main thread. True while Conduit is resumed with its Flutter engine
     * attached, the same test Dart uses for "in the foreground".
     */
    fun canForwardToApp(): Boolean

    /** Main thread. Hands the push to Dart; [done] gets false when Dart did not take it. */
    fun forwardToApp(sid: String, scope: String, payloadJson: String, done: (Boolean) -> Unit)

    /** Main thread. Posts the system notification; false when it could not, say without permission. */
    fun post(scope: String, payload: PushPayload, content: PushNotificationContent): Boolean

    /** Main thread. Takes back the app's reminder scheduled under [localNotificationId]. */
    fun cancelLocal(localNotificationId: String)

    /**
     * Main thread. Removes what says that the chat [group] of [scope] waits for the user, but for a question asked
     * after [replyTime] (Unix seconds).
     */
    fun cancelWaiting(scope: String, group: String, replyTime: Long?)

    fun testReceived(sid: String, nonce: String)

    fun dropped(reason: String)
}

/**
 * Turns an encrypted push into a notification, for FCM and UnifiedPush alike
 * (docs/push/PROTOCOL.md section 7):
 *
 * 1. Find the subscription by sid. Unknown sids are dropped.
 * 2. Decrypt and parse `cp/1`. Anything malformed is dropped, as is a dedup
 *    key of the calendar form on another kind, or the reverse.
 * 3. Drop it if the user turned push, this kind or this account off.
 * 4. Claim the dedup key, unless something already showed this message.
 * 5. In the foreground, Dart decides (banner or nothing); it routes the push
 *    as already claimed. Otherwise, or when Dart does not take it, post. A
 *    quiet one is posted, never handed to Dart, which would alert, and so is
 *    a calendar alert, which may be its start's only one; one in place of
 *    the app's reminder, planned or pending, then takes the reminder back.
 *
 * Removing an account and changing settings happen on the main thread, so
 * steps 1 and 3 run again there, right before claiming and before posting.
 * A claim whose notification was not shown is given back.
 */
class PushReceiverCore(
    private val subscriptions: (String) -> PushSubscriptionRecord?,
    private val config: PushConfigStore,
    private val ledger: PushLedger,
    private val delivery: PushDelivery,
    /** The device's 24-hour clock choice, for a calendar alert's start. */
    private val use24Hour: () -> Boolean = { false },
    private val nowMillis: () -> Long = System::currentTimeMillis,
) {
    fun handle(sid: String, body: ByteArray) {
        val subscription = subscriptions(sid) ?: return delivery.dropped("unknown subscription")
        val plaintext = try {
            PushCrypto.decrypt(body, subscription.privateKey, subscription.publicKeyBytes, subscription.authBytes)
        } catch (error: PushDecryptException) {
            return delivery.dropped("undecryptable: ${error.message}")
        } catch (error: IllegalArgumentException) {
            return delivery.dropped("corrupt subscription")
        }
        val payload = PushPayload.parse(plaintext) ?: return delivery.dropped("invalid payload")
        val scope = subscription.scope

        if (payload.kind == PushPayload.KIND_TEST) {
            payload.nonce?.let { nonce ->
                config.recordNonce(sid, nonce)
                delivery.testReceived(sid, nonce)
            }
        }

        // Only a calendar alert may reach a calendar claim, and only through
        // one: a push of another kind could otherwise take the app's reminder.
        if ((payload.kind == PushPayload.KIND_CALENDAR) != payload.dedupKey.startsWith("calendar:")) {
            return delivery.dropped("dedup key does not match its kind")
        }

        if (currentContent(sid, scope, payload) == null) {
            // Not shown, it still says that its turn is over.
            if (payload.endsWaiting) delivery.runOnMain { endWaiting(sid, scope, payload) }
            return
        }

        val key = payload.appDedupKey(scope)
        delivery.runOnMain {
            endWaiting(sid, scope, payload)
            // The account may have gone, or its settings changed, since.
            val content = currentContent(sid, scope, payload) ?: return@runOnMain
            val claim = ledger.claimForPush(key)
            if (claim == PushClaim.Duplicate) {
                delivery.dropped("already shown")
                return@runOnMain
            }
            if (claim is PushClaim.TakesOverPending) {
                // In place of the app's reminder: posted as the reminder would
                // be, since Dart may show nothing in the foreground. The
                // reminder keeps the start until the push is shown.
                post(key, scope, payload, content) {
                    val held = ledger.takeOver(key)
                    setOfNotNull(claim.localNotificationId, held).forEach(delivery::cancelLocal)
                }
                return@runOnMain
            }
            // A calendar alert may be its start's only one: never left to
            // Dart, which may show nothing.
            if (delivery.canForwardToApp() && !content.quiet && payload.kind != PushPayload.KIND_CALENDAR) {
                delivery.forwardToApp(sid, scope, payload.json) { taken ->
                    if (taken) return@forwardToApp
                    // And again: Dart may have taken a while to answer.
                    val latest = currentContent(sid, scope, payload)
                    if (latest == null) ledger.release(key) else post(key, scope, payload, latest)
                }
            } else {
                post(key, scope, payload, content)
            }
        }
    }

    /** Main thread. Takes away what [payload] ends, shown itself or not, while its subscription is there. */
    private fun endWaiting(sid: String, scope: String, payload: PushPayload) {
        if (!payload.endsWaiting || subscriptions(sid)?.scope != scope) return
        payload.group?.let { delivery.cancelWaiting(scope, it, payload.replyTime) }
    }

    /** Main thread. Gives the claim on [key] back when nothing was posted. */
    private fun post(
        key: String,
        scope: String,
        payload: PushPayload,
        content: PushNotificationContent,
        shown: () -> Unit = {},
    ) {
        if (delivery.post(scope, payload, content)) return shown()
        delivery.dropped("not posted")
        ledger.release(key)
    }

    /**
     * What to show for [payload], or null, reported as dropped, when the
     * subscription is gone or the settings turn it away.
     */
    private fun currentContent(sid: String, scope: String, payload: PushPayload): PushNotificationContent? {
        if (subscriptions(sid)?.scope != scope) {
            delivery.dropped("subscription removed")
            return null
        }
        return when (
            val decision = PushPresenter.decide(scope, payload, config.config(), nowMillis(), use24Hour = use24Hour())
        ) {
            is PushDecision.Drop -> {
                delivery.dropped(decision.reason)
                null
            }
            is PushDecision.Show -> decision.content
        }
    }
}
