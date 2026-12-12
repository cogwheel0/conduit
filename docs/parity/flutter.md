# What the Flutter app still owes

The Flutter app is the UI on Android, on the iPad, and on the iPhone wherever
a native screen is not shown. Features that landed in the core and are not in
it yet are listed here. The pull request that lands one removes its row. An
empty table is not a claim that nothing differs: only what was recorded here
is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| Where an attached file goes, decided by the core | #1544 | Take each file's destination and a Direct file's verdict from the core (`attachmentRouteFor`, `directFileVerdict`) instead of deciding them in its upload controller. Three cases change: with no model chosen a file waits instead of going to Open WebUI; a Direct connection reached through Open WebUI sends its files to that server instead of keeping them on the device; a LibreChat chat with a model that is not LibreChat's refuses them instead of sending them to Open WebUI. |
| Mark All as Read on Hermes's side (`hermes.markAllRead`) | #1597 | Hermes's sessions draw no unread dot and nothing marks them read. Draw a session's dot where the gateway keeps read state (`HermesSessionDto.unread`), and offer Mark All as Read, which marks every listed session (archived ones too) and every room read in one call. |
| A voice call from the round button (`composerBusyActions`' `voiceCall`) | #1674 | The message box decides it in `_buildPrimaryButton` (`modern_chat_input.dart`), not from the core's rule, and does not run the voice-call cases of `chat_page/busy_composer.json`. It agrees with them today: with nothing typed or attached the waveform shows where Stop does not, and starts a call only while no answer runs. |
| Open WebUI's compaction rows: the `compaction` block in an answer (running, failed, done with its summary) and `ChatMessageDto.contextSummary` on the message where the chat was compacted | #1362, #1379 | Flutter's page draws neither. Draw the block's line in the answer ("Compacting context…", "Context compaction failed", "Context compacted", strings `compactingContext`, `contextCompactionFailed`, `contextCompacted`), and "Context compacted" above a message that carries a `contextSummary`; a done line opens to its summary as plain, selectable text. The native iPhone page has drawn both since #1667. |
| Transcribe on Device shown dimmed with why, where it cannot run (`DictationStatus.localUnavailable`) | #1687 | The saved-recording row (`composer_recordings.dart`) offers Transcribe on Device everywhere. Where it cannot run (iOS before 26, Android before 12, a language the device's recognizer does not support, the F-Droid build, or Speech Recognition refused in Settings), it fails with "Transcription failed. Recording saved." Show the item dimmed with the reason under it, from the same reasons the bridge gives the core (`recordingTranscriptionAvailability`), as the native iPhone row will. |
