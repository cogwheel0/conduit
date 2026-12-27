/// Whether [text] reads right to left: as its first letter does (Hebrew,
/// Arabic, Syriac, Thaana, NKo and the other right-to-left scripts), or a
/// direction mark before it. Null for a text without either, such as a number.
///
/// `reading_direction.json` has the cases; the Mac runs them against its copy.
bool? readsRightToLeft(String text) {
  final match = _firstLetter.firstMatch(text);
  if (match == null) return null;
  final letter = match[0]!.runes.first;
  return letter == 0x200F ||
      letter >= 0x0590 && letter <= 0x08FF ||
      letter >= 0xFB1D && letter <= 0xFDFF ||
      letter >= 0xFE70 && letter <= 0xFEFF ||
      letter >= 0x10800 && letter <= 0x10FFF ||
      letter >= 0x1E800 && letter <= 0x1EFFF;
}

/// A letter, unless it is drawn as an emoji (ℹ️), or one of the marks LRM,
/// RLM and ALM.
final _firstLetter = RegExp(
  r'[\p{Alphabetic}\u200E\u200F\u061C](?!\uFE0F)',
  unicode: true,
);
