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
| Chat page | Chosen in Labs together with the chat list, never in a release build | Release builds. Compare Models in the attach panel, which opens Flutter's page. Pasting an image into the message box. A voice call from the send button. The saved-recording repair row, which opens Flutter's page. A retry for a failed file in the queue sheet, which Flutter's queue sheet has in app code and which needs the app's upload controller in the core first (`media_upload_controller.dart`, `retryQueuedAttachment`); neither page's message box retries one. A suggested follow-up tapped while files are attached, which opens Flutter's page. Saying when speech recognition is refused, which Flutter's page does not say either. Embeds, changed files and compaction, which open Flutter's page. A tool call's embeds, which the page draws nowhere and does not mention. Chat Settings and Context & Usage in its More menu, which open Flutter's sheets over the chat. Approvals and questions over the message box (a Hermes approval or question, a Direct MCP approval, an Open WebUI tool prompt, a LibreChat pending action), which open Flutter's page. A draft holding an `@` model or `$` skill mention, which opens Flutter's page. The answer bar's Retry Without Reasoning Effort, Fork, Merge and Stop Merge, Hermes Branch and Undo, reached only through Open in Standard Page in More. Formulas and diagrams, whose boxes offer Open in Standard Page. A question's non-image file, and an image with no inline data, which open Flutter's page. Editing a question in a temporary chat or while the tray holds anything, and Regenerate in a temporary chat, which open Flutter's page. The Hermes error card's kind, reset time and fix, which the page leaves to Open in Standard Page beside the error's text. The Hermes plan and background work and Open WebUI's task list above the message box, server-written rows (`ChatMessageDto.serverRows`), and an HTML or SVG code block's Preview, which the page does not show and does not mention. The temporary chat switch is the app's composer's setting, which the page hands to Flutter: it needs a home in the core before Flutter's composer goes. |
| Settings | A native sheet that Flutter app code describes | Its description from the core, over the protocol. |
| Folder page | No | All of it. |
| Sign-in, adding a server, the backend chooser, connection issues | No | All of it. |
| Notes | No | All of it. |
| Channels | No | All of it. |
| Hermes Group Chats page | No | All of it. |
| Terminal | No | All of it, Computer included, which the chat page's bar opens as Flutter's page over the chat. |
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
| Chat Settings for the app's new chat, before its first message (`chatSettings.*` with `openChat`) | #1661 | The chat page's Chat Settings sheet, drawn natively over these instead of handed to Flutter: on a new chat it reads and saves the settings the app keeps for the chat's first message; it closes on `conflict`, once that message has made the chat or another chat has opened. |
| A sent message's text flies from the message box into its bubble | No | On the native chat page: the typed text moves on a spring into the new bubble when a message is sent from the message box, and not under Reduce Motion. |
| Mark All as Read on Hermes's side (`hermes.markAllRead`) | No | The Hermes list draws a room's unread dot but no session's, and nothing marks them read. Draw a session's dot (`HermesSessionDto.unread`) as the chat list draws one, and offer Mark All as Read, which marks every listed session (archived ones too) and every room read in one call. |
| The page an HTML or web page embed is shown as, and the navigation rules it is held to (`embeds.document`, `web_embed/navigation.json`) | #1657 | The chat page's embed card and its sheet to load the core's page instead of stepping aside, with a Swift copy of the navigation rules that runs `navigation.json`. |
| The temporary chat switch and its lock from the core (`composer.setTemporary`, `chatBarActions`' `temporaryLocked`) | #NNNN | The chat page's switch calls `composer.setTemporary` instead of handing `setTemporary` to Flutter over Pigeon, then plays the haptic and the announcement itself; a `conflict` (`temporaryLocked`) changes nothing. The Pigeon kind goes. |
| A suggested follow-up tapped while files are in the tray (`SendTurn.followUp`) | #NNNN | The chat page sends a follow-up with `followUp`: its words go with the tray's context, its files stay for the next message, and the page no longer steps aside for `composerHolds`. |
| Compare Models with the tray the page showed (`turns.send` with `compareModels` and `shownTray`) | #NNNN | The chat page's own Compare Models: a setup sheet over `models.list` that sends the field's text and the tray it shows with `compareModels`, instead of stepping aside to Flutter's page. |
| A voice call from the round button (`composerBusyActions`' `voiceCall`, the voice-call cases of `chat_page/busy_composer.json`) | #NNNN | `ChatComposerRules.busyActions` to take `voiceCall` and check its output on those cases; the disc a waveform where a call is offered and nothing is typed, attached or answering, starting the call and then stepping aside to Flutter's page, which shows it. |
