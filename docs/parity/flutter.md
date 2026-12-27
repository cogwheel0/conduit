# What the Flutter app still owes

The Flutter app is the UI on Android, on the iPad, and on the iPhone wherever
a native screen is not shown. Features that landed in the core and are not in
it yet are listed here. The pull request that lands one removes its row. An
empty table is not a claim that nothing differs: only what was recorded here
is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| A Hermes room's unread dot | #1597 | Rooms draw no dot, and Mark All as Read on Hermes's side reads the sessions only. What was seen of a room is kept by `HermesRoomsService` in `conduit_services`, which this app does not run for its own pages. Move that to the core, draw the dot, and let Mark All as Read (`HermesMarkAllRead`) read every room first, as `hermes.markAllRead` does. |
| A date or date-time field of an Open WebUI MCP server's form, picked with the system's date picker | #1759 | Flutter's card takes a date or a date-time as typed text, with its pattern as a placeholder, and so does the Mac's. The native iPhone card uses the compact date picker, with Add and Clear so a field can stay unset, and shows a server's default it can't read as written. It sends a date as `YYYY-MM-DD` and a date-time in RFC 3339 with seconds and the device's offset (`Z` at zero). Give the field a date picker that writes the same, and run the shared cases' `dates` and `defaults` (`packages/conduit_core/test/fixtures/transcript/elicitation_draft.json`). |
| A line with the time above a chat's first message, the first of a day and one after a pause of more than an hour (`transcriptTimeLines`) | #933 | Draw it between the messages, from the same rule: "Today" or "Yesterday" with the time, else the date with it, worded again after midnight. The text must not move when a line comes or goes as older messages load. |
| A link to a chat on a LibreChat server of the user's (`/c/{id}`), and to a shared one (`/share/{id}`), opens it in the app | No | Such a link opens in the browser, which is not signed in; shared to Conduit it becomes text. The core's `parseChatLink` reads only Open WebUI's addresses, and `chatLinkAccount` looks only at Open WebUI accounts. The core comes first: find the LibreChat account on the link's server, open one's own chat as the list does, and read a shared one (`GET /api/share/{id}`). The Mac and the native iPhone page owe the same. |
| The Mac's other `conduit://` links: a note (`note/{id}`), a channel (`channel/{id}`), a tab of Settings (`settings/{tab}`) and a shared chat (`shared?url=`) | No | Only `chat/{id}` and `new?q=` open. Read the others in `parseConduitLink`, with their cases in `conduit_link.json`, and take their hosts in Android's intent filter; the iPhone hands every such link over already. |
| Why a file was not uploaded to a LibreChat server saved with `http` that sends on to `https` (`LibreChatApiException.needsHttps`) | #2050 | The card says only that the file could not be uploaded: `serverTakesFilesHttpsOnly` names a page of addresses, which LibreChat's servers don't have. Once signing in again offers such an account its `https` address, say that in a sentence of its own. |
