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
| Chat page | Chosen in Labs together with the chat list, never in a release build | Release builds. A voice call's screen, which the page steps aside to once the call is up: the phone's host does not offer `calls.*`. A retry for a failed file in the queue sheet, which Flutter's queue sheet has in app code and which needs the app's upload controller in the core first (`media_upload_controller.dart`, `retryQueuedAttachment`); neither page's message box retries one. An MCP App in an answer or a tool call, which opens Flutter's page until the page draws prompts. The audio and video an HTML embed names on the Open WebUI server, which Flutter's page plays in the app's own players (`extractWebEmbedServerMedia`) and the page's embed sheet leaves in the page as written, without the account's sign-in, so they do not play there. A draft holding an `@` model or `$` skill mention, which opens Flutter's page. Retry Without Reasoning Effort on an earlier version of an answer, which Flutter's bar offers when that version's error was the effort refused: the core reads the refusal for the message only (`ChatMessageDto.retryWithoutEffort`), so the page offers it on the message itself and never on a version (#1723). Maths inside a sentence, still as written while its pictures are made (#1729). A display formula MathJax cannot draw, which keeps its source and Open in Standard Page, and one in an answer still being written, which shows as its source until its part of the answer settles. A diagram the core will not lay out, which keeps its code and Open in Standard Page, and one in an answer still being written, which shows as its code until its part of the answer settles. A diagram's full-size view, which Flutter's page opens on a tap: the page fits a diagram to the text's width and scrolls a wider one sideways (#1726). An image an Open WebUI server holds, which shows as a chip that opens in Quick Look, not as its picture (#1720). A picture with nothing on the wire to load it by (a LibreChat one, or a Hermes one), which opens Flutter's page: no route brings LibreChat's files to the page (#1720). Editing a question in a temporary chat or while the tray holds anything, and Regenerate in a temporary chat, which open Flutter's page. The Hermes error card's kind, reset time and fix, which the page leaves to Open in Standard Page beside the error's text. The Hermes plan and background work and Open WebUI's task list above the message box, server-written rows (`ChatMessageDto.serverRows`), and an HTML or SVG code block's Preview, which the page does not show and does not mention. |
| Settings | A native sheet that Flutter app code describes | Its description from the core, over the protocol. |
| Folder page | No | The whole page, including paged knowledge search through `composer.knowledge` and a new draft that uses both saved models when `folders.draftModel` returns `compare` and explains a partial fallback when it returns `comparisonFallback`. |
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
| Model name in the empty composer | `composer.options` | Use `placeholderName` when `showModelNameInComposer` is on, including the Hermes bot title. Fall back to the generic hint when absent. |
| Message Actions | `chats.get` | Use the current answer’s `inlineActionIds` and `moreActionIds` in order, with availability from `footerActions`. Refresh after `settings.changed`. |
| Where an attached file goes, decided by the core | #1544 | When the composer attaches files: show the core's verdict for each backend (destination, refusal, Direct limits), with the files held in the app's tray. |
| Settings › Chats and every page under it (Message Actions, Quick Actions, Default Model, Default Image Generation Model, Prompt Overrides and each model's prompt), described by the core | #1548, #1553 | The native sheet to read the core's description of these pages itself, over the protocol, instead of through Flutter, which today maps it into the sheet's form. |
| Settings › Tailscale, described by the core | #1572 | The native sheet to read the core's description of this page itself instead of through Flutter, with `pending` and the symbol tint drawn natively. Sending a typed auth key through `settingsPages.act` is not decided yet. |
| Share Chat: the link the chat's server holds and whether this account may make one (`chats.share`'s `confirmed`, `canPublish`, `audienceOffered`, `unavailable`) | #1565 | The chat page's Share in its More menu, drawn from these: making or updating a link only where `canPublish` (an existing link is still copied as it is where it is not), Who Has Access (the audience alone) only where `audienceOffered`, the reason where `unavailable`, and a publish after an unconfirmed read sending `unconfirmedShareId`. |
| Day separators in a channel and a Hermes Group Chat (`timelineDays`) | #1568 | When the Channels and Hermes Group Chats pages are built: a day label between messages of different days, and the day being read stuck under the top bar while the list scrolls, from the core's `timelineDays`. |
| A sent message's text flies from the message box into its bubble | No | On the native chat page: the typed text moves on a spring into the new bubble when a message is sent from the message box, and not under Reduce Motion. |
| Mark All as Read on Hermes's side (`hermes.markAllRead`) | No | The Hermes list draws a room's unread dot but no session's, and nothing marks them read. Draw a session's dot (`HermesSessionDto.unread`) as the chat list draws one, and offer Mark All as Read, which marks every listed session (archived ones too) and every room read in one call. |
| Search and sections when picking a model for Compare Models | #1700 | The chat page's Compare Models setup picks each slot's model from a plain menu of the server's own models, in the picker's order. Flutter's setup opens its model picker for a slot, with its search field and its pinned and More Models sections (`ModelSelectorSheet`). |
| Regenerate on a Compare Models column other than the chat's own answer | #1691 | The chat page draws another column's answer but offers no Regenerate on it: `turns.regenerate` finds only the transcript's own message, where Flutter's page regenerates that column (`onRegenerateColumn`). Once the services take a column's answer, the bar offers it there. |
| Merge Responses while an earlier run of a column is shown | #1691 | The chat page offers Merge on each column's latest answer, the ones `mergeableIds` names. Flutter's page also merges onto an earlier run of a column shown, with that run as the column's source (`mergeableAnswers(shownId:)`). Once the chat says which answers a merge reads for the answer shown, the bar offers it there. |
| A Hermes plan's cost multiplier where the usage level was (`model.options` `usage_multipliers`, Hermes 0.23.6+) | `hermes.context.get` | The chat page's Context & Usage (`ChatContextModel.swift`) shows the usage level only. Against Hermes 0.23.6 or later that is a free model's "free" and nothing for any other model. The phone shows "This model draws about 3× as much of the plan per request as <base model>" (`hermesContextUsageMultiplier`). `HermesProviderPlanDto` carries only `usageLevel`: the multiplier and the base model's name need fields there first, then that line. |
| Chats under date sections, as Open WebUI's sidebar dates them (`sidebarDateSections`) | #1778 | The chat list (`SidebarSections.swift`, `ChatListModel.swift`) puts every chat outside Pinned and Folders under one Recent header, which collapses (`drawerShowRecent`). Split them into the core's date sections: Today, Yesterday, Previous 7 Days, Previous 30 Days, then each earlier month, newest first, only those with chats, by `updatedAtMs` in the device's zone, dated again at midnight and on coming back to the app. Run `packages/conduit_core/test/fixtures/sidebar_date_sections.json` against the Swift copy. Once no list reads `drawerShowRecent`, it can leave the protocol. |
| Reasoning, tool calls and code-interpreter runs with nothing between them shown as one group, as Open WebUI 0.14 shows them (`MessageBlockDto.group`) | #1786 | The chat page draws each block on its own, and a `toolCalls` block's calls under one header. Draw the blocks that carry the same `group` under one header, closed at first: while `step` is set it names that section with the section's own title (each call counted on its own), otherwise it sums up `tools`, `analyses`, `failed` and `denied`. A call with `waiting` shows under the closed header. |
| A chart or diagram the model drew with Open WebUI's `render_visualization` tool, inline in the answer (`ToolCallDto.visualization`) | #1792 | The chat page shows the call as a plain tool row. Draw `visualization` in its place: `html` with scripts off while `streaming` (incomplete once the answer stops), run once when `accepted`, a line when `invalid`, the row above it when `showsToolRow`, named by `title`. The frame's page (`visualizationHostPage`) and the server's libraries (`visualizationLibrariesProvider`) reach no UI over the protocol yet: a method for each first. |
| A link in a message to a file on the account's own Open WebUI server opens that file (`openWebUiLinkedFileId`) | #1969 | `openAllowed` in `ChatTranscriptController.swift` ignores a relative link and shows an absolute one in Safari's view, which is not signed in. Open it as the file does when attached: in a channel message, in a row the server wrote, and in an answer whose links are Open WebUI's (`answerLinksAreOpenWebUi`). Take any saved address of the server, and run `openwebui_file_link.json`. |
| An answer's error in the app's language when it is a file refusal that names a file or a number (`fileRefusalOfStoredText`) | #1988 | `TranscriptWords.error` shows the stored English: the block's `type` names only a refusal without either. Give the block the name and the number, then word it with `fileRefusal(_:name:limit:)`. |
| The server's line in an answer it gave without a tool that wants a sign-in, in the app's words (`ToolSummary.needsSignIn`) | `composer.beginToolSignIn` | The chat page shows Open WebUI's own English line ("Failed to connect to MCP server '…'"), as `TranscriptWords.status` gives it. |
