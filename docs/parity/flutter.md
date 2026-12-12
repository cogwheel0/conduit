# What the Flutter app still owes

The Flutter app is the UI on Android, on the iPad, and on the iPhone wherever
a native screen is not shown. Features that landed in the core and are not in
it yet are listed here. The pull request that lands one removes its row. An
empty table is not a claim that nothing differs: only what was recorded here
is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| Where an attached file goes, decided by the core | #1544 | Take each file's destination and a Direct file's verdict from the core (`attachmentRouteFor`, `directFileVerdict`) instead of deciding them in its upload controller. Three cases change: with no model chosen a file waits instead of going to Open WebUI; a Direct connection reached through Open WebUI sends its files to that server instead of keeping them on the device; a LibreChat chat with a model that is not LibreChat's refuses them instead of sending them to Open WebUI. |
| Mark All as Read on Hermes's side (`hermes.markAllRead`) | #1597 | Hermes's sessions draw no unread dot and nothing marks them read. Draw a session's dot where the gateway keeps read state (`HermesSessionDto.unread`), and offer Mark All as Read, which marks every listed session (archived ones too) and every room read in one call. |
| A Hermes chat's session commands in the chat page's More (`chatPageMoreItems`: `pin`/`unpin`, `archive`/`unarchive`, `markRead`/`markUnread`, `rename`, `delete`) | #1626 | `chat_page_more_menu.dart` skips these items for a Hermes chat until they are bound: pass `temporary: false` for a Hermes session (its chat id is `local:hermes_<id>`, which `isTemporaryChat` counts as temporary, and the rule gives a temporary chat none of its own items), pass the open session's `HermesSessionSummary` (pinned, archived, unread) into the rule, run each through `HermesSessionsController` (`setPinned`, `setArchived`, `setUnread`, `rename`, `deleteHermesSessionLeavingIt`), with the rename prompt and delete confirmation shared with `HermesSessionTile` rather than copied. Mark as Read's string is `markAsRead`. |
| Open WebUI's compaction rows: the `compaction` block in an answer (running, failed, done with its summary) and `ChatMessageDto.contextSummary` on the message where the chat was compacted | #1362, #1379 | Flutter's page draws neither. Draw the block's line in the answer ("Compacting context…", "Context compaction failed", "Context compacted", strings `compactingContext`, `contextCompactionFailed`, `contextCompacted`), and "Context compacted" above a message that carries a `contextSummary`; a done line opens to its summary as plain, selectable text. The native iPhone page has drawn both since #NNNN. |
