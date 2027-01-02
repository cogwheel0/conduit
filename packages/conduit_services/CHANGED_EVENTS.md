# Service change events

These counts describe publication before session gates and subscription filters.
One operation can trigger several independent rows or several sources in a row.
A new subscriber gets no replay, except what is still open: on each
`events.subscribe` the session is sent again every `ui.request` and
`handoff.requested` still waiting and every `notifications.waiting` opening
not yet closed. A `notes.changed` that says a note could not be deleted, and
that no window heard, goes to the first session that subscribes to it, once,
if the note's account is still in charge; otherwise nothing is said. The same
goes for a `chats.changeRefused` and a `folders.changeRefused`, each published
once for a change of a chat or of a folder that the server refused.
Read other initial state explicitly. A scoped event uses the named scope, all
others are unscoped unless directed to one session.

| Event | When the service publishes |
| --- | --- |
| `accounts.changed` | Once per distinct settled account list signature. Compare active IDs, adding-account flag, primary backend, LibreChat session state and each ordered list of IDs, session flags and display names. A handover goes straight to the replacement. Removing the last account publishes a null active ID. |
| `auth.changed` | One 150 ms timer starts on the first change of status, token presence or two-step state. Further changes share that deadline. Token rotation alone is silent. Disposal cancels the timer. |
| `servers.changed` | One per successful save, rename or address edit, plus one per changed server/endpoint pair when both server IDs are known. |
| `chats.changed` | List and access changes share one trailing 250 ms debounce. Direct edits, folder changes, turns, queued completions and Hermes updates can each publish separately. |
| `notes.changed` | One per list notification with a value and per newly resolved or changed sharing permission. Note edits and distinct recording snapshots can also publish a note ID. One per delete the server refused, with the note's title. |
| `channels.changed` | One per list notification with a value, including a refresh retaining the previous list. |
| `settings.changed` | One per unequal app settings DTO. Setter and observer share the last announced value. |
| `notifications.changed` | One per unequal notification settings DTO. Unrelated settings are silent. |
| `capabilities.changed` | One per unequal computed capabilities snapshot, including an initial difference, plus one per Tether device update. |
| `models.changed` | One per selected model ID, terminal ID or Tether device change. First catalog seeds comparison, then one per change to ordered ID/name pairs or image generation availability. Picking suppresses intermediate emissions and announces once. Consuming or losing a New Chat pick also announces. So does each finished look-up of the model a New Chat draft is kept for (`Draft.model`), when no list on hand has it. |
| `workspace.changed` | One per announced resource mutation with kind and optional ID. A batch import announces its kind once. |
| `hermes.changed` | One per configuration, session, job or admin mutation announcement. The same operation may also invalidate chats. |
| `hermes.work.changed` | At most one unequal work snapshot per watched chat per scheduled microtask, scoped to the chat ID. |
| `hermes.rooms.changed` | At most one unequal view per watched room per scheduled microtask, scoped by hermesRoomScope. Silent while opening or without a watching window. |
| `voice.changed` | One model snapshot per local download progress callback, download failure or deletion. |
| `speech.changed` | One progress snapshot per text-to-speech state callback. |
| `terminal.changed` | One per files or ports notification for a still-open handle. The handle is in the payload. |
| `queue.changed` | One per unequal or explicitly forced queue snapshot with a nonempty chat ID, scoped to that ID. |
| `chatPrompts.changed` | One per prompt publication or removal, scoped to the chat ID. Moving a prompt publishes for the old and new IDs. |
| `calls.changed` | One per unequal call state. |
| `calendar.changed` | From the first available agenda request, one per agenda notification except loading without a value. |
| `automations.changed` | Once watching, one per list notification except loading without a value. Also one per batch changing any known terminal agent record. |
| `tailscale.changed` | One per controller snapshot notification after listener attachment, including bootstrap updates. |
| `settingsPages.changed` | One direct send to the owning session per unequal, non-null open page snapshot outside an action. Closed pages are silent. |

## Cross-client ordering

Preserve publication order within each dependency below. Subscription filters
can omit events. A dependency does not require both events to be delivered.

- **Boundary** starts a new epoch. After `accounts.changed`, read
  `accounts.list` and compare `primary` and that backend's active ID
  (`activeAccountId` for Open WebUI, `activeLibreChatAccountId` for
  LibreChat) with the last ones the client saw. The payload names only the
  Open WebUI ID, which stays null across a switch between LibreChat
  accounts. A change to either starts a new account epoch: discard all
  pending events from the old epoch and clear cached
  `settingsPages.changed` snapshots and turn state. This applies to every
  row. An `accounts.changed` that keeps both, such as one for removing an
  inactive account, only updates the account list.
  For a remapped chat, deliver old-ID frames before `route.remap` and new-ID
  frames after it. Rewrite the route before applying new-ID frames. A
  `turn.delta` or `turn.blocks` an in-process session held back while its
  client was behind is the one exception: it arrives after `route.remap`,
  rewritten to the new ID in both its scope and `chatId`, unless a newer
  frame of the same kind for that answer was held under the new ID.
- **Turn** is one strictly ordered sequence per chat and message across all
  seven rows, including merge progress. Preserve the interleaving of deltas
  and blocks. Deliver `turn.finished` after stream and terminal frames even
  though it is unscoped.
- **Refetch** signals are independent across event names once backing state
  is committed. Clients can refetch in any order during a burst, subject to
  the account and chat ID boundaries.
- **Scoped** events preserve cause and effect within the indicated family
  and key. **Pair** events preserve request before settlement for the same
  request ID. Neither family requires ordering against turn frames. Keys
  describe ordering even when the envelope has no subscription scope.

| Event | Class | Depends on order with |
| --- | --- | --- |
| `accounts.changed` | Boundary | All events across account epochs |
| `route.remap` | Boundary | Same chat's `turn.*`, `messages.merge`, `chats.changed(chatId)` and `chats.openChanged` |
| `turn.started` | Turn | Same chat and message, before stream frames |
| `turn.delta` | Turn | Same chat and message, including block snapshots |
| `turn.blocks` | Turn | Same chat and message, including deltas |
| `turn.completed` | Turn | Same chat and message, after stream frames |
| `turn.failed` | Turn | Same chat and message, after any stream frames |
| `turn.finished` | Turn | Same chat and message, after completion or failure when emitted |
| `messages.merge` | Turn | Same chat and message, including all turn frames |
| `notes.changed` | Refetch | No other signal |
| `chats.changed` | Refetch | Only the matching `route.remap` when a chat ID is present |
| `channels.changed` | Refetch | No other signal |
| `capabilities.changed` | Refetch | No other signal |
| `models.changed` | Refetch | No other signal |
| `models.renamed` | Refetch | No other signal |
| `socket.health` | Refetch | No other signal |
| `notifications.changed` | Refetch | No other signal |
| `calendar.changed` | Refetch | No other signal |
| `automations.changed` | Refetch | No other signal |
| `ui.request` | Pair | Before `ui.settled` for the same `requestId` |
| `ui.settled` | Pair | After `ui.request` for the same `requestId` |
| `handoff.requested` | Pair | Before `handoff.settled` for the same `requestId` |
| `handoff.settled` | Pair | After `handoff.requested` for the same `requestId` |
| `notifications.waiting` | Pair | An opening (`open: true`) before its close for the same `key` |
| `auth.changed` | Scoped | Session transitions for the active account |
| `servers.changed` | Scoped | Saved server and endpoint changes for the same server |
| `settings.changed` | Scoped | App settings changes |
| `settings.interfaceChanged` | Scoped | Interface changes for the same account |
| `settingsPages.changed` | Scoped | Snapshots for the same session and `pageId` |
| `sync.status` | Scoped | Sync transitions for the same account |
| `queue.changed` | Scoped | Queue snapshots for the same chat |
| `chatPrompts.changed` | Scoped | Prompt additions and removals for the same chat |
| `chats.openChanged` | Scoped | Open-chat transitions on the same host and matching `route.remap` |
| `chats.changeRefused` | Scoped | Refusals for the same account |
| `folders.changeRefused` | Scoped | Refusals for the same account |
| `channels.message` | Scoped | Message updates in the same channel |
| `channels.typing` | Scoped | Typing snapshots in the same channel |
| `channels.appReply` | Scoped | App replies under the same channel message |
| `channels.posted` | Scoped | Post notices for the same channel |
| `channels.answerGone` | Scoped | Answered-message notices for the same channel |
| `notifications.answered` | Scoped | Answer notices for the same chat |
| `notify.show` | Scoped | Notification requests to the same shell |
| `shell.openUrl` | Scoped | URL requests to the same shell |
| `workspace.changed` | Scoped | Changes to the same resource kind and ID, including batches for that kind |
| `hermes.changed` | Scoped | Hermes mutations for the same account |
| `hermes.work.changed` | Scoped | Work snapshots for the same chat |
| `hermes.rooms.changed` | Scoped | Views of the same room |
| `hermes.rooms.listChanged` | Scoped | Room lists for the same account |
| `voice.changed` | Scoped | Local voice model snapshots |
| `terminal.displayFile` | Scoped | File display requests for the same chat |
| `terminal.changed` | Scoped | Watch updates for the same handle |
| `mcpApps.event` | Scoped | Lifecycle and messages for the same chat and `appId` |
| `speech.changed` | Scoped | Progress and commands for the same reading |
| `speech.command` | Scoped | Commands and progress for the same reading |
| `calls.changed` | Scoped | State and commands for the same call |
| `calls.command` | Scoped | Commands and state for the same call |
| `automations.runProgress` | Scoped | Run phases for the same automation ID |
| `apple.command` | Scoped | Commands for the same model operation or run |
| `location.command` | Scoped | Location requests to the same window |
| `composer.insertText` | Scoped | Insertions into the same chat composer |
| `tailscale.changed` | Scoped | Controller snapshots for the same session |
