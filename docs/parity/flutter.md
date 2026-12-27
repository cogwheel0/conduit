# What the Flutter app still owes

The Flutter app is the UI on Android, on the iPad, and on the iPhone wherever
a native screen is not shown. Features that landed in the core and are not in
it yet are listed here. The pull request that lands one removes its row. An
empty table is not a claim that nothing differs: only what was recorded here
is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| Mark All as Read on Hermes's side (`hermes.markAllRead`) | #1597 | Hermes's sessions draw no unread dot and nothing marks them read. Draw a session's dot where the gateway keeps read state (`HermesSessionDto.unread`), and offer Mark All as Read, which marks every listed session (archived ones too) and every room read in one call. |
| Transcribe on Device shown dimmed with why, where it cannot run (`DictationStatus.localUnavailable`) | #1687 | The saved-recording row (`composer_recordings.dart`) offers Transcribe on Device everywhere. Where it cannot run (iOS before 26, Android before 12, a language the device's recognizer does not support, the F-Droid build, or Speech Recognition refused in Settings), it fails with "Transcription failed. Recording saved." Show the item dimmed with the reason under it, from the same reasons the bridge gives the core (`recordingTranscriptionAvailability`), as the native iPhone row will. The words are in the ARB files (`transcribeOnDeviceNeedsNewerIos`, `transcribeOnDeviceLanguageNotSupported`, `transcribeOnDeviceNotAvailable`, `transcribeOnDeviceSpeechRecognitionOff`), as the native iPhone row says them. |
| A date or date-time field of an Open WebUI MCP server's form, picked with the system's date picker | #1759 | Flutter's card takes a date or a date-time as typed text, with its pattern as a placeholder, and so does the Mac's. The native iPhone card uses the compact date picker, with Add and Clear so a field can stay unset, and shows a server's default it can't read as written. It sends a date as `YYYY-MM-DD` and a date-time in RFC 3339 with seconds and the device's offset (`Z` at zero). Give the field a date picker that writes the same, and run the shared cases' `dates` and `defaults` (`packages/conduit_core/test/fixtures/transcript/elicitation_draft.json`). |
| A link to a chat on a LibreChat server of the user's (`/c/{id}`), and to a shared one (`/share/{id}`), opens it in the app | No | Such a link opens in the browser, which is not signed in; shared to Conduit it becomes text. The core's `parseChatLink` reads only Open WebUI's addresses, and `chatLinkAccount` looks only at Open WebUI accounts. The core comes first: find the LibreChat account on the link's server, open one's own chat as the list does, and read a shared one (`GET /api/share/{id}`). The Mac and the native iPhone page owe the same. |
