# Service change events

These counts describe publication before session gates and subscription filters.
One operation can trigger several independent rows or several sources in a row.
A new subscriber gets no replay. Read initial state explicitly. A scoped event
uses the named scope, all others are unscoped unless directed to one session.

| Event | When the service publishes |
| --- | --- |
| `accounts.changed` | Once per distinct settled account list signature. Compare active IDs, adding-account flag, primary backend, LibreChat session state and each ordered list of IDs, session flags and display names. A handover goes straight to the replacement. Removing the last account publishes a null active ID. |
| `auth.changed` | One 150 ms timer starts on the first change of status, token presence or two-step state. Further changes share that deadline. Token rotation alone is silent. Disposal cancels the timer. |
| `servers.changed` | One per successful save, rename or address edit, plus one per changed server/endpoint pair when both server IDs are known. |
| `chats.changed` | List and access changes share one trailing 250 ms debounce. Direct edits, folder changes, turns, queued completions and Hermes updates can each publish separately. |
| `notes.changed` | One per list notification with a value and per newly resolved or changed sharing permission. Note edits and distinct recording snapshots can also publish a note ID. |
| `channels.changed` | One per list notification with a value, including a refresh retaining the previous list. |
| `settings.changed` | One per unequal app settings DTO. Setter and observer share the last announced value. |
| `notifications.changed` | One per unequal notification settings DTO. Unrelated settings are silent. |
| `capabilities.changed` | One per unequal computed capabilities snapshot, including an initial difference, plus one per Tether device update. |
| `models.changed` | One per selected model ID, terminal ID or Tether device change. First catalog seeds comparison, then one per change to ordered ID/name pairs or image generation availability. Picking suppresses intermediate emissions and announces once. Consuming or losing a New Chat pick also announces. |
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
