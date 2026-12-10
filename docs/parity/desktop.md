# What the desktop app still owes

Features that landed in the core and are not in the desktop app yet. The
pull request that lands one removes its row. An empty table is not a claim
that nothing differs: only what was recorded here is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| An answer's footer actions (`assistantFooterActions`) | #1486 | Its own `AnswerActions::offered` in `views/chat/rows.rs`, not held to `transcript/footer_actions.json`: it hides actions while an answer streams where the core disables them, and keeps Retry in the error banner |
| Follow-ups and the Thinking label (`assistantFollowUpsView`, `assistantShowsThinkingLabel`) | #1483 | Both are decided inside the row's drawing (`AssistantRow::render`, `draws_anything`), so `transcript/follow_ups.json` and `transcript/thinking_label.json` cannot run against them |
| The Scheduled Agents row's summary (`hermesSchedulesSummary`) | #1489 | No line under the row (loading, unavailable, none, or how many of how many are on); `hermes_schedules_summary.json` is not run |
| An answer's model name in its header (`transcriptRowModelPresentation`) | #1483 | Its own `answer_model_name` in `stores/composer.rs` differs on 7 cases of `transcript/model_names.json`: no provider prefix dropped, no trimming, no bot title, a Direct model reached through Open WebUI, a coding agent named from its id, and one kept odd case. Needs the header's display name on the wire, core first |
| Regenerate decided per answer (`assistantAllowsRegenerate`) | #1486 | `RowFlags::can_regenerate` reads only the chat, so a coding agent's answer in an ordinary chat can be regenerated (`transcript/message_gates.json`). Needs a per-answer flag on the wire |
| Midnight six days back on a Hermes room's row (`hermes_room_activity.json`) | #1479 | The desktop counts calendar days, so 00:00 six days back is a weekday; the core gives the date. Awaiting a decision |
| Direct and Apple attachments: where a file goes, decided by the core | #1544 | Hold the file on the computer and send it with the model's own request, as the core's verdict says (`device`, with its limits and file verdicts), in place of the composer's own refusal of Direct and Apple files. |
| LibreChat attachments: where a file goes, decided by the core | #1544 | Upload the file to the LibreChat account's server, as the core's verdict says (`libreChat`), in place of the composer's own refusal of LibreChat files. |
| MCP Content's limit and prompt arguments (`directMcpInsertionFitsComposer`, `directMcpArgumentValueTooLarge`) | #1557 | Insert adds the item's text whatever the message field already holds, where the core refuses one that would take the field past 256 KiB; and a prompt is always asked for with no arguments, where the core takes each argument's value (up to 16 KiB). The `fits` and `argumentTooLarge` cases of `direct_mcp_content/insertion.json` have no copy to run against |
| Share Chat: the link the chat's server holds and whether this account may make one (`ChatShare.confirmed`, `canPublish`, `audienceOffered`; `ShareChat.unconfirmedShareId`) | #1565 | `views/chat/share_sheet.rs` asks for a publish whatever `canPublish` says, which the host now refuses where it is false, so an existing link there cannot be copied yet (it should copy the `url` it was given without publishing), decides Who Has Access from the account in charge rather than `audienceOffered`, and publishes after an unconfirmed read without `unconfirmedShareId` |
| Day separators in a channel and a Hermes Group Chat (`timelineDays`) | #1568 | A day label between messages of different days in both timelines, and the day being read stuck at the top while the list scrolls, from the core's `timelineDays`. |
| A sent message's text flies from the composer into its bubble | No | The typed text moves on a spring into the new bubble when a message is sent from the composer, and not under Reduce Motion. |
