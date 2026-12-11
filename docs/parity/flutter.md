# What the Flutter app still owes

The Flutter app is the UI on Android, on the iPad, and on the iPhone wherever
a native screen is not shown. Features that landed in the core and are not in
it yet are listed here. The pull request that lands one removes its row. An
empty table is not a claim that nothing differs: only what was recorded here
is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| Where an attached file goes, decided by the core | #1544 | Take each file's destination and a Direct file's verdict from the core (`attachmentRouteFor`, `directFileVerdict`) instead of deciding them in its upload controller. Three cases change: with no model chosen a file waits instead of going to Open WebUI; a Direct connection reached through Open WebUI sends its files to that server instead of keeping them on the device; a LibreChat chat with a model that is not LibreChat's refuses them instead of sending them to Open WebUI. |
| Settings › Tailscale, described by the core | #1572 | Draw it from the core's description through the Settings adapter on the iPhone sheet, the iPad and Android, and drop its own description of the page (`tailscale_settings_pages.dart`) and the hand-built page at `Routes.tailscale`. The typed auth key is never sent back to a renderer; Sign In and the copies are the core's acts; `pending` and the symbol tint map to the renderers' spinner and green. |
| Mark All as Read on Hermes's side (`hermes.markAllRead`) | #1597 | Hermes's sessions draw no unread dot and nothing marks them read. Draw a session's dot where the gateway keeps read state (`HermesSessionDto.unread`), and offer Mark All as Read, which marks every listed session (archived ones too) and every room read in one call. |
