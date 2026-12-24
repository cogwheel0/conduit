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

  /// The user pauses the call.
  pauses,

  /// The system takes the call's audio, as for a phone call.
  holds,
}

/// Whether the call says, after these events, that its voice answered by
/// itself. The same for every kind of realtime call.
const ownAnswerCases = <(List<CallStep>, bool)>[
  ([.asks], false),
  ([.asks, .answersNothing], false),
  ([.asks, .answers], true),
  ([.asks, .answers, .asks], false),
  ([.asks, .answers, .asks, .beginsAnswer], false),
  ([.asks, .answers, .asks, .passesOn], false),
  // Nobody answered the first; the second counts for itself.
  ([.asks, .asks, .answers], true),
  // Cut off by a pause, and paused only afterwards.
  ([.asks, .beginsAnswer, .pauses], false),
  ([.asks, .beginsAnswer, .pauses, .endsAnswer], false),
  ([.asks, .answers, .pauses], true),
  ([.asks, .beginsAnswer, .holds], false),
  ([.asks, .answers, .holds], true),
  ([.asks, .passesOn, .finishes, .tells], false),
  // Asked while the chat works, however late the voice's reply ends.
  ([.asks, .passesOn, .asks, .answers], false),
  ([.asks, .passesOn, .asks, .answers, .finishes], false),
  ([.asks, .passesOn, .asks, .answers, .finishes, .tells], false),
  ([.asks, .passesOn, .asks, .beginsAnswer, .finishes, .endsAnswer], false),
  (
    [.asks, .passesOn, .asks, .beginsAnswer, .finishes, .endsAnswer, .tells],
    false,
  ),
  // Known only once the result was said.
  (
    [
      .asks,
      .passesOn,
      .beginsAsking,
      .finishes,
      .tells,
      .endsAsking,
      .answers,
    ],
    false,
  ),
  // Begun before the request before it was passed on.
  (
    [.asks, .beginsAsking, .passesOn, .endsAsking, .answers, .finishes],
    false,
  ),
  // Asked while the result waits to be said.
  ([.asks, .passesOn, .finishes, .asks, .answers], false),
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
    false,
  ),
  ([.asks, .passesOn, .finishes, .asks, .answers, .tells], false),
  // Asked just before the result is heard, which then never is.
  ([.asks, .passesOn, .finishes, .isAboutToTell, .asks, .answers], false),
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
    true,
  ),
  // A new task, answered in the words of the last result.
  ([.asks, .passesOn, .finishes, .tells, .asks, .answers], true),
  ([.asks, .passesOn, .finishes, .tells, .asks, .answers, .asks], false),
  // A second request in place of the first.
  ([.asks, .passesOn, .asks, .passesOn, .finishes, .tells], false),
  ([.asks, .passesOn, .asks, .passesOn, .finishes, .tells, .asks, .answers], true),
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
