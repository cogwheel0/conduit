# What the native iPhone app still owes

The iPhone is moving from Flutter's screens to native ones in
[`ios/ConduitScreens`](../../ios/ConduitScreens). A row is something the
native side does not have yet. The pull request that lands it removes the
row.

## Where native screens show

| Where | Owes |
| --- | --- |
| App Store builds | Carry no native screens. |
| iPad | Not offered native screens. |
| The window | A Swift root holds Flutter's view, always attached, with the native chat page, a pushed screen (Archived chats) and the drawer as its children. Flutter's view is still in the window under them all. |

## Screens

| Screen | Native today | Owes |
| --- | --- | --- |
| Archived chats | Chosen in Labs | To be the default. |
| Chat list, with the Hermes history | Chosen in Labs | To be the default. |
| Chat page | Chosen in Labs together with the chat list, never in a release build | Release builds. Compare Models in the attach panel, which opens Flutter's page. Pasting an image into the message box. A voice call from the send button. The saved-recording repair row, which opens Flutter's page. A retry and a reason for a failed upload, which Flutter's page lacks too. A suggested follow-up tapped while files are attached, which opens Flutter's page. Saying when speech recognition is refused, which Flutter's page does not say either. Queueing, sending next and steering while an answer runs. Embeds, changed files and compaction, which open Flutter's page. Chat Settings and Context & Usage in its More menu, and Computer in its bar, which open Flutter's sheets and page over the chat. The temporary chat switch is the app's composer's setting, which the page hands to Flutter: it needs a home in the core before Flutter's composer goes. |
| Settings | A native sheet that Flutter app code describes | Its description from the core, over the protocol. |
| Folder page | No | All of it. |
| Sign-in, adding a server, the backend chooser, connection issues | No | All of it. |
| Notes | No | All of it. |
| Channels | No | All of it. |
| Hermes Group Chats page | No | All of it. |
| Terminal | No | All of it. |
| Workspace | No | All of it. |
| Calendar | No | All of it. |

## Features

Features that landed in the core and are not on the native iPhone screens
yet.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| Where an attached file goes, decided by the core | #1544 | When the composer attaches files: show the core's verdict for each backend (destination, refusal, Direct limits), with the files held in the app's tray. |
| Settings › Chats and every page under it (Message Actions, Quick Actions, Default Model, Default Image Generation Model, Prompt Overrides and each model's prompt), described by the core | #1548, #1553 | The native sheet to read the core's description of these pages itself, over the protocol, instead of through Flutter, which today maps it into the sheet's form. |
| Settings › Tailscale, described by the core | #1572 | The native sheet to read the core's description of this page itself instead of through Flutter, with `pending` and the symbol tint drawn natively. Sending a typed auth key through `settingsPages.act` is not decided yet. |
| Share Chat: the link the chat's server holds and whether this account may make one (`chats.share`'s `confirmed`, `canPublish`, `audienceOffered`, `unavailable`) | #1565 | The chat page's Share in its More menu, drawn from these: making or updating a link only where `canPublish` (an existing link is still copied as it is where it is not), Who Has Access (the audience alone) only where `audienceOffered`, the reason where `unavailable`, and a publish after an unconfirmed read sending `unconfirmedShareId`. |
| Day separators in a channel and a Hermes Group Chat (`timelineDays`) | #1568 | When the Channels and Hermes Group Chats pages are built: a day label between messages of different days, and the day being read stuck under the top bar while the list scrolls, from the core's `timelineDays`. |
| A sent message's text flies from the message box into its bubble | No | On the native chat page: the typed text moves on a spring into the new bubble when a message is sent from the message box, and not under Reduce Motion. |
| Mark All as Read on Hermes's side (`hermes.markAllRead`) | No | The Hermes list draws a room's unread dot but no session's, and nothing marks them read. Draw a session's dot (`HermesSessionDto.unread`) as the chat list draws one, and offer Mark All as Read, which marks every listed session (archived ones too) and every room read in one call. |
| What the message box offers while an answer runs, and the queue's Undo, file removal and upload state, decided by the core | #1607 | On the native chat page: Stop, Queue, Steer and Send Next, and what Return does, from `QueueState`'s `answering`, `stop`, `offer` and `hermes` by the core's rule (`chat_page/busy_composer.json`); queueing in the app's open chat with `queue.add`'s `openChat` and `shownTray`; each queued file's state, Remove File (`queue.removeFile`) and Undo (`queue.restore`); and the once-only note from `firstInSession`. |
| A queue on every backend, held after a failed answer, and why a batch was refused | #1628 | On the native chat page's queue: `QueueState.held` (the answer failed: the row says so and offers Send, `queue.retry`) and `refusal` (the send's own words for a refused batch, beside Try Again), Stop & Send on a queued message only where `sendNowOffered` says, and no upload again for a file kept on the device. |
| Hermes's queued messages and Redirect | #1614 | On the native chat page, for a Hermes Desktop Gateway chat: the gateway's queued messages from `hermes.work.watch` (`queueListed`, `queue`, `connection`) in the queue row and sheet, with Edit where a row is `editable` (`hermes.work.editQueued`, saved again under its `editId` when Hermes did not answer) and Delete (`hermes.work.removeQueued`), each outcome's notice (`hermesQueueEdit…`, `hermesQueueRemove…`), the words going to the message box when an edit was not used, and the sheet closing on another `connection`; and Redirect (`turns.steer` with `redirect`) where `ComposerOptions.redirect` offers it. |
| A Hermes chat's session commands in the chat page's More (`chatPageMoreItems`: `pin`/`unpin`, `archive`/`unarchive`, `markRead`/`markUnread`, `rename`, `delete`) | #1626 | `ChatPageMenu.swift`'s copy gives a Hermes chat these items, and `chatPageMoreItems(_ facts:)` filters them out until they are bound: read the open session's pinned, archived and unread from `HermesSessionsModel` into `ChatMenuFacts`, and run each through `HermesSessionsModel` (`pin`, archive, `rename`, `delete`, and `hermes.sessions.update` with `unread`) instead of the Open WebUI row actions. |
