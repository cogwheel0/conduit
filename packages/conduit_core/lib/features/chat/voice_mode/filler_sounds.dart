/// Whether [transcript] is nothing but "ah", "uh", "um" or "hm", once or
/// several times: what a recognizer writes for a cough, a yawn or a breath.
///
/// A drawn-out sound ("Hmm", "Ummm") is the same sound. A hyphen joins a word
/// of its own, since "uh-uh" is a no and "uh-huh" a yes.
bool isOnlyFillerSounds(String transcript) {
  final words = _word.allMatches(transcript.toLowerCase());
  return words.isNotEmpty &&
      words.every((word) => _fillerSound.hasMatch(word[0]!));
}

final _word = RegExp(
  r"[\p{L}\p{M}\p{N}\p{S}]+(?:[-‐‑'’][\p{L}\p{M}\p{N}\p{S}]+)*",
  unicode: true,
);
final _fillerSound = RegExp(r'^(?:a+h+|u+h+|u+m+|h+m+)$');
