# What the Flutter app still owes

The Flutter app is the UI on Android, on the iPad, and on the iPhone wherever
a native screen is not shown. Features that landed in the core and are not in
it yet are listed here. The pull request that lands one removes its row. An
empty table is not a claim that nothing differs: only what was recorded here
is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| Where an attached file goes, decided by the core | #1544 | Take each file's destination and a Direct file's verdict from the core (`attachmentRouteFor`, `directFileVerdict`) instead of deciding them in its upload controller. Three cases change: with no model chosen a file waits instead of going to Open WebUI; a Direct connection reached through Open WebUI sends its files to that server instead of keeping them on the device; a LibreChat chat with a model that is not LibreChat's refuses them instead of sending them to Open WebUI. |
| Settings › Chats and every page under it (Message Actions, Quick Actions, Default Model, Default Image Generation Model, Prompt Overrides and each model's prompt), described by the core | #1548, this pull request | To draw these pages from the core's description (`settingsPageProvider`, read in process) on the iPhone's sheet, the iPad and Android, and to drop Flutter's own description of them. |
