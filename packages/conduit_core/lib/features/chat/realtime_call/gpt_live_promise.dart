/// Whether what GPT-Live said promises work only the chat's model can do.
///
/// GPT-Live sometimes says its hand-off line ("Sure, I'll check that.") and
/// opens no delegation, and its events have nothing else to tell that by.
///
/// The words are Hermes's own, English only, from `voice-live-promise.ts` in
/// its desktop client (`apps/desktop/src/lib`, v1.0.8): change them when it
/// does. What waits for the user ([_condition]) and a colon or question mark
/// inside a time or an address are read here only. The gateway names neither
/// the words nor the call's language.
library;

/// Hermes tells the voice to keep its hand-off line to twelve words; a much
/// longer reply is an answer.
const _maxWords = 16;

/// "Sure, ", "Okay. ": what a promise may open with.
const _lead =
    r'^(?:(?:sure|okay|ok|alright|all right|yes|yeah|yep|got it|great|right|of course)\b[\s,.!-]*)*';

/// Work with a tool; not what the voice does itself, as in "I'll switch to
/// Spanish".
const _work =
    '(?:check|look|find|search|pull|grab|fetch|dig|take a look|compare|add|save|send|schedule|book|write|draft|create|set up|'
    r'run(?! (?:you|through)\b)|get(?! (?:this|that|it) (?:straight|right)\b))';

final _promise = RegExp(
  [
    // "I'll check", "let me look that up", "I'm going to create it"
    r"\b(?:i'?ll|i will|let me|let's|i'?m going to|i'?m gonna)\s+"
        '(?:just\\s+|quickly\\s+|go\\s+(?:and\\s+)?)?$_work\\b',
    // "Checking that now", "Sure, looking it up", "On it."
    '$_lead'
        r"(?:(?:checking|comparing)(?=\s+(?!is\b|means\b|was\b|in\b)\w|\W*$)|on it(?!')|"
        r'(?:looking|pulling) (?:it|that|this|them|those) up|looking (?:into|for)|searching|grabbing|fetching)\b',
    // "One moment.", "Give me a sec"
    '$_lead'
        r'(?:one|just a|give me a)\s+(?:moment|sec|second|minute)\b(?!\s+(?:is|means|was|ago)\b)',
    // "Hang on."
    '$_lead'
        r'(?:hang on|hold on)\b(?! to\b)',
  ].join('|'),
  caseSensitive: false,
);

/// A question back, or a promise kept in the same breath ("Let me check:
/// fifty-six."); not "10:30" or an address.
final _notWaiting = RegExp(r'''\?(?=["')\]]*(?:\s|$))|:\s''');

/// A promise that waits for the user: "After you confirm, I'll send it",
/// "I'll send it once you say so".
final _condition = RegExp(
  r"^(?:.*[\s,.!])?(?:after|once|when|if|as soon as|unless|until|before)\b.*(?:i'?ll|i will|i'?m going to|i'?m gonna)\b"
  r'|\b(?:after|once|when|as soon as|unless|until) you\b'
  r'|\bif you (?:want|like|agree|confirm|approve|say)\b',
  caseSensitive: false,
);

bool gptLivePromisesWork(String reply) {
  final text = reply
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .replaceAll(RegExp('[’‘]'), "'");
  return text.isNotEmpty &&
      text.split(' ').length <= _maxWords &&
      !_notWaiting.hasMatch(text) &&
      !_condition.hasMatch(text) &&
      _promise.hasMatch(text);
}
