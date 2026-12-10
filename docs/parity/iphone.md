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
| The window | A Swift root holds Flutter's view, always attached, and Archived chats is pushed over it. The chat page and the drawer are still presented over it, and are to become its children. |

## Screens

| Screen | Native today | Owes |
| --- | --- | --- |
| Archived chats | Chosen in Labs | To be the default. |
| Chat list, with the Hermes history | Chosen in Labs | To be the default. |
| Chat page | Chosen in Labs together with the chat list, never in a release build | Release builds. Tool settings and MCP Content in the attach panel, and Compare Models, which open Flutter's page. Pasting an image into the message box. A voice call from the send button. The saved-recording repair row, which opens Flutter's page. A retry and a reason for a failed upload, which Flutter's page lacks too. Saying when a picked file could not be copied. A suggested follow-up tapped while files are attached, which opens Flutter's page. Saying when speech recognition is refused, which Flutter's page does not say either. Queueing, sending next and steering while an answer runs. Embeds, changed files, compaction and queued answers, which open Flutter's page. Everything in its More menu, which opens Flutter's page. |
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
