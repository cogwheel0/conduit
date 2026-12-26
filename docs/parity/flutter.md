# What the Flutter app still owes

The Flutter app is the UI on Android, on the iPad, and on the iPhone wherever
a native screen is not shown. Features that landed in the core and are not in
it yet are listed here. The pull request that lands one removes its row. An
empty table is not a claim that nothing differs: only what was recorded here
is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| Skip on a Hermes sudo password or secret card | #1744 | The native iPhone page and the Mac skip one with an empty value, which Hermes reads as none given; Flutter's card (`HermesDecisionCard`) refuses an empty answer and offers no Skip. Awaiting the maintainer's decision on whether Flutter's card gets it. |
| Mark All as Read on Hermes's side (`hermes.markAllRead`) | #1597 | Hermes's sessions draw no unread dot and nothing marks them read. Draw a session's dot where the gateway keeps read state (`HermesSessionDto.unread`), and offer Mark All as Read, which marks every listed session (archived ones too) and every room read in one call. |
| A date or date-time field of an Open WebUI MCP server's form, picked with the system's date picker | #1759 | Flutter's card takes a date or a date-time as typed text, with its pattern as a placeholder, and so does the Mac's. The native iPhone card uses the compact date picker, with Add and Clear so a field can stay unset, and shows a server's default it can't read as written. It sends a date as `YYYY-MM-DD` and a date-time in RFC 3339 with seconds and the device's offset (`Z` at zero). Give the field a date picker that writes the same, and run the shared cases' `dates` and `defaults` (`packages/conduit_core/test/fixtures/transcript/elicitation_draft.json`). |
| Whether a LibreChat server is reached through Tailscale (`saveLibreChatRouting`, `LibreChatRegistry.asSaved`) | #2051 | The sign-in can't pick Automatic, Always or Direct only for a server not saved yet, and a saved server's setting can't be seen or changed. Offer it under the sign-in's Advanced Settings, where a saved server shows its own and can't be changed, and give each LibreChat server a page from Accounts that saves another once the server has answered that way, asking first (`libreChatConnectionChangeStopsReply`) when a reply would stop. Settings on the iPhone shows the same page. |
| A link to a chat on a LibreChat server of the user's (`/c/{id}`), and to a shared one (`/share/{id}`), opens it in the app | No | Such a link opens in the browser, which is not signed in; shared to Conduit it becomes text. The core's `parseChatLink` reads only Open WebUI's addresses, and `chatLinkAccount` looks only at Open WebUI accounts. The core comes first: find the LibreChat account on the link's server, open one's own chat as the list does, and read a shared one (`GET /api/share/{id}`). The Mac and the native iPhone page owe the same. |
