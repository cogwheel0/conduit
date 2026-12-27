/// [text] as a search compares it: case and accents make no difference, so
/// `resume` finds `Résumé` and `résumé` finds `Resume`.
///
/// For Latin, modern Greek and Cyrillic this is Foundation's case and
/// diacritic insensitive search, which the native iPhone lists use. As there,
/// a letter of its own (`ø`, `ł`) is not an accented one.
String foldForSearch(String text) {
  final folded = StringBuffer();
  for (final rune in text.toLowerCase().runes) {
    if (rune >= 0x300 && rune <= 0x36f) continue;
    if (rune < 0x80) {
      folded.writeCharCode(rune);
      continue;
    }
    final letter = String.fromCharCode(rune);
    folded.write(_plain[letter] ?? letter);
  }
  return folded.toString();
}

final Map<String, String> _plain = {
  'ß': 'ss',
  'ς': 'σ',
  for (final MapEntry(key: plain, value: accented) in _accented.entries)
    for (final rune in accented.runes) String.fromCharCode(rune): plain,
};

/// Each letter's precomposed accented forms, in lower case.
const Map<String, String> _accented = {
  'a': 'àáâãäåāăąǎǟǡǻȁȃȧḁạảấầẩẫậắằẳẵặ',
  'b': 'ḃḅḇ',
  'c': 'çćĉċčḉ',
  'd': 'ďḋḍḏḑḓ',
  'e': 'èéêëēĕėęěȅȇȩḕḗḙḛḝẹẻẽếềểễệ',
  'f': 'ḟ',
  'g': 'ĝğġģǧǵḡ',
  'h': 'ĥȟḣḥḧḩḫẖ',
  'i': 'ìíîïĩīĭįǐȉȋḭḯỉị',
  'j': 'ĵǰ',
  'k': 'ķǩḱḳḵ',
  'l': 'ĺļľḷḹḻḽ',
  'm': 'ḿṁṃ',
  'n': 'ñńņňǹṅṇṉṋ',
  'o': 'òóôõöōŏőơǒǫǭȍȏȫȭȯȱṍṏṑṓọỏốồổỗộớờởỡợ',
  'p': 'ṕṗ',
  'r': 'ŕŗřȑȓṙṛṝṟ',
  's': 'śŝşšșṡṣṥṧṩ',
  't': 'ţťțṫṭṯṱẗ',
  'u': 'ùúûüũūŭůűųưǔǖǘǚǜȕȗṳṵṷṹṻụủứừửữự',
  'v': 'ṽṿ',
  'w': 'ŵẁẃẅẇẉẘ',
  'x': 'ẋẍ',
  'y': 'ýÿŷȳẏẙỳỵỷỹ',
  'z': 'źżžẑẓẕ',
  'α': 'ά',
  'ε': 'έ',
  'η': 'ή',
  'ι': 'ΐίϊ',
  'ο': 'ό',
  'υ': 'ΰϋύ',
  'ω': 'ώ',
  'г': 'ѓ',
  'е': 'ѐё',
  'и': 'йѝ',
  'к': 'ќ',
  'у': 'ў',
  'і': 'ї',
};
