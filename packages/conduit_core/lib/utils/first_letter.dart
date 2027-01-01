/// Month and weekday names are lowercase in many languages ("septiembre",
/// "mardi"), but a header or a list item starts with a capital, as iOS
/// writes them.
String capitalizeFirstLetter(String text) {
  if (text.isEmpty) return text;
  final first = text.runes.first;
  final head = String.fromCharCode(first);
  return '${head.toUpperCase()}${text.substring(head.length)}';
}
