/// Whether [transcript] is nothing but "ah", "uh", "um" or "hm", once or
/// several times: what a recognizer writes for a cough, a yawn or a breath.
///
/// [language] is the one this device's recognizer listens in (`de`, `de-AT`),
/// which adds the sounds as that language spells them. Without it, as for a
/// server's transcript, only the four above count.
///
/// A drawn-out sound ("Hmm", "Ummm") is the same sound. A hyphen joins a word
/// of its own, since "uh-uh" is a no and "uh-huh" a yes. "Mm hm" is one, too,
/// however it is written.
bool isOnlyFillerSounds(String transcript, {String? language}) {
  final code = language?.split(RegExp('[-_]')).first.toLowerCase();
  final more = _soundsByLanguage[code];
  bool isSound(String word) =>
      !(code == 'pt' && word == 'um') && // "One".
      (_fillerSound.hasMatch(word) || (more?.hasMatch(word) ?? false));
  final words = [
    for (final word in _word.allMatches(transcript.toLowerCase())) word[0]!,
  ];
  return words.isNotEmpty &&
      words.every(isSound) &&
      !_mmHm.hasMatch(words.join(' '));
}

final _word = RegExp(
  r"[\p{L}\p{M}\p{N}\p{S}]+(?:[-‐‑'’][\p{L}\p{M}\p{N}\p{S}]+)*",
  unicode: true,
);
final _fillerSound = RegExp(r'^(?:a+h+|u+h+|u+m+|h+m+)$');
final _mmHm = RegExp(r'(?:^| )(?:mm+ h+m+|мм+ хм+)(?: |$)');

/// Left out are sounds that also answer something: "eh" in Spanish ("what?")
/// and Italian ("well, yes"), "а" in Russian, and all of Japanese, Korean and
/// Chinese, where such a sound and a yes are written nearly alike.
final _soundsByLanguage = {
  'en': RegExp(r'^(?:o+h+|e+h+|er+m*|uh+m+|mm+)$'),
  'de': RegExp(r'^(?:o+h+|[äö]+h+m*|mm+)$'),
  'fr': RegExp(r'^(?:o+h+|e+u+h+|h+e+u+)$'),
  'nl': RegExp(r'^(?:e+h+m*|uh+m+|e+u+h+)$'),
  'cs': RegExp(r'^e+h+m+$'),
  'sk': RegExp(r'^e+h+m+$'),
  'pl': RegExp(r'^(?:yy+|ee+|e+h+m+|mm+)$'),
  'it': RegExp(r'^(?:e+h+m+|uh+m+|mm+)$'),
  'es': RegExp(r'^(?:e+h*m+|mm+)$'),
  'ru': RegExp(r'^(?:э+м*|[хг]м+|мм+)$'),
};
