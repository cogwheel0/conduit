final _written = RegExp('&(amp|lt|gt|quot);');

/// [text] without the HTML escapes a stored answer has around tags, each taken
/// off once: `&amp;lt;` is `&lt;`, as the answer says.
///
/// For what markdown doesn't decode itself. Whoever takes it shows it as text:
/// a tag that comes out of it must not be parsed again.
String unescapeStoredText(String text) => text.contains('&')
    ? text.replaceAllMapped(
        _written,
        (match) => switch (match[1]) {
          'amp' => '&',
          'lt' => '<',
          'gt' => '>',
          _ => '"',
        },
      )
    : text;
