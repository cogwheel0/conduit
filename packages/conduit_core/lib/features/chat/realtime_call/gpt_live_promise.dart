/// Whether what GPT-Live said is a promise of work only the chat's model can
/// do, and nothing else.
///
/// GPT-Live sometimes says its hand-off line ("Sure, I'll check that.") and
/// opens no delegation, and its events have nothing else to tell that by.
///
/// The verbs and stock phrases are Hermes's own, English only, from
/// `voice-live-promise.ts` in its desktop client (`apps/desktop/src/lib`,
/// v1.0.8): change them when it does. Hermes looks for one anywhere in a reply;
/// here the whole reply has to be made of them. One that is missed leaves
/// things as they were, one kept without the user's consent does not, so what
/// the patterns below do not describe is no promise.
library;

/// Hermes tells the voice to keep its hand-off line to twelve words; a much
/// longer reply is an answer.
const _maxWords = 16;

/// "Sure, ", "Okay. ": what a promise may open with.
const _lead =
    '(?:(?:sure|okay|ok|alright|all right|yes|yeah|yep|got it|great|right|'
    r'of course)(?:[,.!]+ | - | ))*';

const _number =
    '(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|'
    r'(?:thir|four|fif|six|seven|eigh|nine)teen|'
    r'(?:twen|thir|for|fif|six|seven|eigh|nine)ty(?:-\w+)?|hundred|thousand)';

const _determiner =
    r"(?:the|an?|my|your|our|their|his|her|this|that|these|those|some|all)";

/// What makes a clause, a condition or a consent of the words after it, and so
/// cannot be part of a thing's name.
const _notInName =
    '(?:$_determiner|$_number|i|you|he|she|it|we|they|me|him|us|them|who|what|'
    'which|whose|where|why|how|yours|mine|nothing|nobody|'
    'if|whether|once|when|whenever|while|after|before|until|till|unless|since|'
    'because|as|though|although|and|or|but|nor|so|then|than|first|later|yet|'
    'not|no|never|only|without|with|upon|on|at|by|to|in|into|of|for|from|about|'
    'out|up|down|over|back|through|per|via|'
    'pending|assuming|provided|providing|given|barring|subject|contingent|'
    'depending|case|willing|permitting|allowing|'
    'is|are|was|were|be|been|being|am|has|have|had|do|does|did|can|could|will|'
    'would|should|shall|must|may|might|needs?|wants?|gets?|got|says?|said|'
    'means?|meant|equals?|'
    'ok|okay|yes|agree(?:s|d|ment)?|approvals?|approved?|approves|permission|permit|consent|'
    'confirm|confirms|confirmed|confirmation|go-ahead|green|clearance|'
    'authorization|sign-off|say-so|signal)';

const _letters = r'[\p{L}\p{N}]+';

/// No more of a word follows.
const _wordEnds = r'(?![\p{L}\p{N}])';

/// One word of a name: letters and digits, with an apostrophe ("Anna's") or a
/// hyphen ("follow-up") inside, or an address. Any other sign ends it, so that
/// nothing hides behind a dash or a bracket.
const _word =
    '(?:'
    r'https?://(?:[\p{L}\p{N}_.~:/?#@&=%+]|-(?!-))*[\p{L}\p{N}/]|'
    'to-do|'
    '$_letters(?:[._-]$_letters)*@$_letters(?:[.-]$_letters)+|'
    '(?!$_notInName$_wordEnds)'
    "(?!(?:today|tomorrow|tonight|now|again|please)(?!'|[\\p{L}\\p{N}]))"
    '(?!\\d+$_wordEnds)'
    '$_letters'
    "(?:'(?!(?:t|ll|re|ve|d|m)$_wordEnds)$_letters|"
    '-(?:(?:up|in|out|down|over|back)$_wordEnds|'
    '(?!$_notInName$_wordEnds)$_letters))*'
    ')';
const _name = '$_word(?: $_word){0,3}';

/// "the shelf", "three eggs", "Obsidian".
const _thing = '(?:$_determiner |(?:$_number|\\d+) )?$_name';

const _clock =
    r"(?:\d{1,2}(?:[:.]\d\d)?(?: ?(?:[ap]m|[ap]\.m|o'clock))?|noon|midnight|"
    '$_number(?: thirty)?)';

const _them = '(?:it|that|this|them|those|these)';

/// When, where and for whom.
const _tail =
    '(?: (?:right now|right away|now|at once|immediately|quickly|real quick|'
    'shortly|again|once more|once again|today|tonight|tomorrow|too|as well|'
    'please|for you|to you|'
    '(?:this|next) (?:morning|afternoon|evening|week|month)|'
    '(?:on |for )?(?:mon|tues|wednes|thurs|fri|satur|sun)day|'
    '(?:at|for|by) $_clock|'
    'on the (?:web|internet)|on your (?:calendar|list)|'
    'for (?:today|tonight|tomorrow)|'
    // What it is for or in can be a condition ("in the event Anna agrees").
    'for $_them|(?:in|into) (?:your $_name|$_word)|'
    '(?:to|from|about|of) (?:$_thing|$_them))){0,4}';

const _object = '(?:(?:you )?$_thing|$_them(?: up| down| out| over)?)';

/// Work with a tool; not what the voice does itself, as in "I'll switch to
/// Spanish".
const _work =
    '(?:'
    '(?:check|look|search|take a look)$_tail|'
    '(?:look|take a look) (?:at|into|for|through|over|up) $_object$_tail|'
    '(?:search for|check on) $_object$_tail|'
    '(?:check|look up|find out) (?:if|whether) '
    "(?:$_thing (?:is|are|was|were|has|have)|it(?:'s| is)|there(?:'s| is| are))"
    ' $_thing$_tail|'
    '(?:look up|find out) when $_thing$_tail|'
    '(?:check|find|search|pull|pull up|grab|fetch|dig up|compare|add|save|send|'
    'schedule|book|write|draft|create|set up|run) $_object$_tail|'
    '(?:look|pull|set) (?:$_thing|$_them) up$_tail|'
    r'get (?!(?:this|that|it) (?:straight|right)\b)'
    '(?:(?:you )?$_determiner $_name|$_them)$_tail'
    ')';

/// The only conditions let through: what the voice does itself before.
const _afterOwnWork =
    "(?:once|when|after|as soon as) i(?:'ve)? "
    '(?:find|found|finish|finished|look up|looked up|check|checked) '
    '(?!your )$_object';

const _promise =
    '(?:'
    "(?:$_afterOwnWork,? )?(?:i'?ll|i will|let me|let's|i'?m going to|i'?m gonna) "
    '(?:just |quickly |go (?:and |ahead and )?)?$_work(?: $_afterOwnWork)?|'
    '(?:checking|comparing|searching|grabbing|fetching)(?: $_object)?$_tail|'
    '(?:looking|pulling) $_them up$_tail|'
    '(?:looking (?:into|for)|searching for) $_object$_tail|'
    'on it$_tail'
    ')';

/// Said beside a promise. Alone it names no work, so it is none.
const _wait =
    '(?:'
    '(?:one|just a|give me a) (?:moment|sec|second|minute)(?:,? please)?|'
    '(?:hang|hold) on(?: a (?:moment|sec|second|minute))?(?:,? please)?'
    ')';

final _onlyPromises = RegExp(
  '^$_lead(?:$_wait[,.!]+ )*$_promise(?:[,.!]+ (?:$_promise|$_wait))*[.!]*\$',
  caseSensitive: false,
  unicode: true,
);

bool gptLivePromisesWork(String reply) {
  final text = reply
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .replaceAll(RegExp('[’‘]'), "'")
      .replaceAll(RegExp(r'…(?=\s|$)'), '.');
  return text.split(' ').length <= _maxWords && _onlyPromises.hasMatch(text);
}
