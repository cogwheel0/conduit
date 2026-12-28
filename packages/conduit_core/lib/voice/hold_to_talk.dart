/// Holding the microphone button to talk, for calls and dictation in every UI.
library;

/// A touch shorter than this is a tap: the button does what it does without
/// Hold to Talk.
const holdToTalkTap = Duration(milliseconds: 300);

/// The longest hold: a listen of the device's own recognizer ends by then.
const longestHoldToTalk = Duration(minutes: 5);

/// What the end of a touch on the microphone button means.
enum HoldToTalkEnd {
  /// A tap: the button's own action.
  tap,

  /// Let go on the button: what was said goes.
  send,

  /// Let go beside the button, or taken away by the system: what was said is
  /// thrown away.
  discard,

  /// As [discard], too short to have been a hold: all is as before the touch.
  undo,
}

/// [held] goes by the times of the touch itself, not by when the app came to
/// hear of it: an app that stood still must not make a hold of a tap.
/// [takenAway]: the system ended the touch.
HoldToTalkEnd holdToTalkEnd({
  required Duration held,
  required bool onButton,
  bool takenAway = false,
}) => switch ((held < holdToTalkTap, onButton && !takenAway)) {
  (true, true) => HoldToTalkEnd.tap,
  (false, true) => HoldToTalkEnd.send,
  (true, false) => HoldToTalkEnd.undo,
  (false, false) => HoldToTalkEnd.discard,
};
