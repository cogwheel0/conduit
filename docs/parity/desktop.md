# What the desktop app still owes

Features that landed in the core and are not in the desktop app yet. The
pull request that lands one removes its row. An empty table is not a claim
that nothing differs: only what was recorded here is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| An answer's footer actions (`assistantFooterActions`) | #1486 | Its own `AnswerActions::offered` in `views/chat/rows.rs`, not held to `transcript/footer_actions.json`: it hides actions while an answer streams where the core disables them, and keeps Retry in the error banner |
| Follow-ups and the Thinking label (`assistantFollowUpsView`, `assistantShowsThinkingLabel`) | #1483 | Both are decided inside the row's drawing (`AssistantRow::render`, `draws_anything`), so `transcript/follow_ups.json` and `transcript/thinking_label.json` cannot run against them |
| The Scheduled Agents row's summary (`hermesSchedulesSummary`) | #1489 | No line under the row (loading, unavailable, none, or how many of how many are on); `hermes_schedules_summary.json` is not run |
