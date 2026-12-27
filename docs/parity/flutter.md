# What the Flutter app still owes

The Flutter app is the UI on Android, on the iPad, and on the iPhone wherever
a native screen is not shown. Features that landed in the core and are not in
it yet are listed here. The pull request that lands one removes its row. An
empty table is not a claim that nothing differs: only what was recorded here
is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| Mark All as Read on Hermes's side (`hermes.markAllRead`) | #1597 | Hermes's sessions draw no unread dot and nothing marks them read. Draw a session's dot where the gateway keeps read state (`HermesSessionDto.unread`), and offer Mark All as Read, which marks every listed session (archived ones too) and every room read in one call. |
| A date or date-time field of an Open WebUI MCP server's form, picked with the system's date picker | #1759 | Flutter's card takes a date or a date-time as typed text, with its pattern as a placeholder, and so does the Mac's. The native iPhone card uses the compact date picker, with Add and Clear so a field can stay unset, and shows a server's default it can't read as written. It sends a date as `YYYY-MM-DD` and a date-time in RFC 3339 with seconds and the device's offset (`Z` at zero). Give the field a date picker that writes the same, and run the shared cases' `dates` and `defaults` (`packages/conduit_core/test/fixtures/transcript/elicitation_draft.json`). |
| A line with the time above a chat's first message, the first of a day and one after a pause of more than an hour (`transcriptTimeLines`) | #933 | Draw it between the messages, from the same rule: "Today" or "Yesterday" with the time, else the date with it, worded again after midnight. The text must not move when a line comes or goes as older messages load. |
| A link to a chat on a LibreChat server of the user's (`/c/{id}`), and to a shared one (`/share/{id}`), opens it in the app | No | Such a link opens in the browser, which is not signed in; shared to Conduit it becomes text. The core's `parseChatLink` reads only Open WebUI's addresses, and `chatLinkAccount` looks only at Open WebUI accounts. The core comes first: find the LibreChat account on the link's server, open one's own chat as the list does, and read a shared one (`GET /api/share/{id}`). The Mac and the native iPhone page owe the same. |
| Saying that a question ran out before it was answered (`openWebUiRanOutQuestionsProvider`) | #2637 | The card of an Open WebUI tool's question goes without a word when its time is up. Draw one quiet line under the answer the provider holds (`has`, with the id of its chat): "This question ran out before you answered.", in every language. Not for LibreChat, whose server ends an expired pause itself, with a reason of its own ("Approval expired before a decision was made"), nor for Hermes, whose end doesn't tell an expired question from one answered elsewhere and is said in its own words (`hermesClarifyAlreadySettled`). |
