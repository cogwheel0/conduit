/// One event of a call, as either engine hears it.
enum CallStep {
  /// The user asks for something.
  asks,

  /// The same, with the words known only later.
  beginsAsking,
  endsAsking,

  /// The voice answers the latest words by itself: "Done.", as the chat's
  /// model does.
  answers,

  /// The same in two parts: "Still on it."
  beginsAnswer,
  endsAnswer,

  /// The voice's reply has no words.
  answersNothing,

  /// The voice passes the latest words on.
  passesOn,

  /// The chat's model is done, with "Done.", and the voice says so.
  finishes,
  tells,

  /// The voice is about to say so, and nothing of it is heard yet.
  isAboutToTell,

  /// The chat's model fails, or the user stops its work.
  fails,
  stopsWork,

  /// The user pauses the call.
  pauses,

  /// The system takes the call's audio, as for a phone call.
  holds,
}

/// What the call says of the user's latest words.
enum CallSays {
  nothing,

  /// The voice answered them by itself.
  answeredByVoice,

  /// They went to nobody, while the chat's model works on a request.
  modelMissed,
}

/// What the call says after these events. The same for every kind of realtime
/// call.
const callSaysCases = <(List<CallStep>, CallSays)>[
  ([.asks], .nothing),
  ([.asks, .answersNothing], .nothing),
  ([.asks, .answers], .answeredByVoice),
  ([.asks, .answers, .asks], .nothing),
  ([.asks, .answers, .asks, .beginsAnswer], .nothing),
  ([.asks, .answers, .asks, .passesOn], .nothing),
  // Nobody answered the first; the second counts for itself.
  ([.asks, .asks, .answers], .answeredByVoice),
  // Cut off by a pause, and paused only afterwards.
  ([.asks, .beginsAnswer, .pauses], .nothing),
  ([.asks, .beginsAnswer, .pauses, .endsAnswer], .nothing),
  ([.asks, .answers, .pauses], .answeredByVoice),
  ([.asks, .beginsAnswer, .holds], .nothing),
  ([.asks, .answers, .holds], .answeredByVoice),
  ([.asks, .passesOn, .finishes, .tells], .nothing),
  // Asked while the chat works: it goes on without them, until it is done,
  // the voice passes them on after all, or the user stops it or speaks.
  ([.asks, .passesOn, .asks, .answers], .modelMissed),
  ([.asks, .passesOn, .asks, .answersNothing], .modelMissed),
  ([.asks, .passesOn, .asks, .beginsAnswer], .nothing),
  ([.asks, .passesOn, .asks, .answers, .holds], .modelMissed),
  ([.asks, .passesOn, .asks, .answers, .asks, .beginsAnswer], .nothing),
  ([.asks, .passesOn, .asks, .answers, .asks, .answers], .modelMissed),
  ([.asks, .passesOn, .asks, .answers, .passesOn], .nothing),
  ([.asks, .passesOn, .asks, .answers, .stopsWork], .nothing),
  ([.asks, .passesOn, .asks, .answers, .fails], .nothing),
  ([.asks, .passesOn, .stopsWork], .nothing),
  ([.asks, .passesOn, .stopsWork, .tells, .asks, .answers], .answeredByVoice),
  (
    [.asks, .passesOn, .stopsWork, .tells, .asks, .passesOn, .asks, .answers],
    .modelMissed,
  ),
  ([.asks, .passesOn, .asks, .answers, .finishes], .nothing),
  ([.asks, .passesOn, .asks, .answers, .finishes, .tells], .nothing),
  ([.asks, .passesOn, .asks, .beginsAnswer, .finishes, .endsAnswer], .nothing),
  (
    [.asks, .passesOn, .asks, .beginsAnswer, .finishes, .endsAnswer, .tells],
    .nothing,
  ),
  // Known only once the result was said.
  (
    [.asks, .passesOn, .beginsAsking, .finishes, .tells, .endsAsking, .answers],
    .nothing,
  ),
  // Begun before the request before it was passed on.
  (
    [.asks, .beginsAsking, .passesOn, .endsAsking, .answers, .finishes],
    .nothing,
  ),
  // Asked while the result waits to be said.
  ([.asks, .passesOn, .finishes, .asks, .answers], .nothing),
  (
    [
      .asks,
      .passesOn,
      .asks,
      .beginsAnswer,
      .finishes,
      .endsAnswer,
      .asks,
      .answers,
    ],
    .nothing,
  ),
  ([.asks, .passesOn, .finishes, .asks, .answers, .tells], .nothing),
  // Asked just before the result is heard, which then never is.
  ([.asks, .passesOn, .finishes, .isAboutToTell, .asks, .answers], .nothing),
  (
    [
      .asks,
      .passesOn,
      .finishes,
      .isAboutToTell,
      .asks,
      .answers,
      .asks,
      .answers,
    ],
    .answeredByVoice,
  ),
  // A new task, answered in the words of the last result.
  ([.asks, .passesOn, .finishes, .tells, .asks, .answers], .answeredByVoice),
  ([.asks, .passesOn, .finishes, .tells, .asks, .answers, .asks], .nothing),
  // A second request in place of the first.
  ([.asks, .passesOn, .asks, .passesOn, .finishes, .tells], .nothing),
  (
    [.asks, .passesOn, .asks, .passesOn, .finishes, .tells, .asks, .answers],
    .answeredByVoice,
  ),
];

/// Whether the call shows words of its voice after these events: those of the
/// reply being said, and of an answer of its own until somebody speaks.
const shownWordsCases = <(List<CallStep>, bool)>[
  ([.asks], false),
  ([.asks, .beginsAnswer], true),
  ([.asks, .answers], true),
  ([.asks, .answersNothing], false),
  ([.asks, .beginsAnswer, .pauses], false),
  ([.asks, .answers, .pauses], true),
  ([.asks, .beginsAnswer, .holds], false),
  ([.asks, .answers, .holds], true),
  ([.asks, .answers, .beginsAsking, .holds], false),
  // From the first sound, not once the words are known.
  ([.asks, .beginsAnswer, .beginsAsking], false),
  ([.asks, .answers, .beginsAsking], false),
  ([.asks, .answers, .beginsAsking, .endsAsking], false),
  ([.asks, .answers, .asks, .beginsAnswer], true),
  ([.asks, .answers, .passesOn], false),
  ([.asks, .passesOn, .finishes, .tells], false),
];
