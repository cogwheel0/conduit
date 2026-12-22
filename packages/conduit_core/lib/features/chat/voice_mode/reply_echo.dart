import 'dart:math' as math;

/// Whether [transcript] reads as the reply whose [spoken] chunks were played,
/// oldest first, coming back through the microphone.
///
/// It is compared with the last chunk and the one before it, since a
/// recognizer finishes an utterance after a pause. A few words could as well
/// be the caller repeating the reply, so they count only as the whole end of
/// one of those chunks: an echo is finalized after the pause that ends a
/// sentence.
///
/// A [stillCaption] is not ended by a pause. It can hold the reply from its
/// first word on, so it is compared with as many words further back as it has
/// itself. While the reply is still [playing] it can also be a few words from
/// inside those two chunks; once the reply is over, a few words are more
/// likely the answer to it.
bool isReplyEcho(
  String transcript,
  List<String> spoken, {
  required bool playing,
  required bool stillCaption,
}) {
  final heard = _speechWords(transcript);
  if (heard.isEmpty) return false;
  final earlier = math.max(0, spoken.length - 2);
  final recent = spoken.sublist(earlier);
  if (heard.length > _shortEchoWords) {
    final before = stillCaption
        ? _speechWords(spoken.take(earlier).join(' '))
        : const <String>[];
    return _isEcho(heard, [
      ...before.skip(math.max(0, before.length - heard.length)),
      ..._speechWords(recent.join(' ')),
    ]);
  }
  return playing && stillCaption
      ? _isEcho(heard, _speechWords(recent.join(' ')))
      : recent.any((chunk) => _endsWithWords(_speechWords(chunk), heard));
}

final _speechWordPattern = RegExp(
  r"[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*",
  unicode: true,
);

/// [text]'s words, lower case, without punctuation, as recognizers write them.
List<String> _speechWords(String text) => _speechWordPattern
    .allMatches(text.toLowerCase())
    .map((match) => match[0]!.replaceAll('’', "'"))
    .toList(growable: false);

/// Transcripts this short count as echo only as the end of a chunk.
const _shortEchoWords = 3;

/// Whether [words] ends with [tail].
bool _endsWithWords(List<String> words, List<String> tail) {
  if (tail.length > words.length) return false;
  final offset = words.length - tail.length;
  for (var i = 0; i < tail.length; i++) {
    if (words[offset + i] != tail[i]) return false;
  }
  return true;
}

/// Whether [heard] reads as a run of [spoken]: one word in four may be
/// misheard, dropped or added, as a recognizer does with speech it hears
/// through a loudspeaker. Three words or fewer must match exactly.
bool _isEcho(List<String> heard, List<String> spoken) {
  if (heard.isEmpty || spoken.isEmpty) return false;
  // Word edit distance from [heard] to the closest run of [spoken] (Sellers):
  // a run may start and end anywhere, so the first row and the minimum over
  // the last row are free.
  var previous = List<int>.filled(spoken.length + 1, 0);
  for (var i = 1; i <= heard.length; i++) {
    final current = List<int>.filled(spoken.length + 1, i);
    for (var j = 1; j <= spoken.length; j++) {
      final substitution =
          previous[j - 1] + (heard[i - 1] == spoken[j - 1] ? 0 : 1);
      current[j] = math.min(
        substitution,
        math.min(previous[j], current[j - 1]) + 1,
      );
    }
    previous = current;
  }
  return previous.reduce(math.min) <= heard.length ~/ 4;
}
