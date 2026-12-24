/// Characters that make a name read as another one: control characters, and
/// the marks that turn the reading direction round (U+202E shows `gnp.exe`
/// as `exe.png`).
final _disguising = RegExp(
  r'[\x00-\x1F\x7F\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069]',
);

/// [name], a file's name or path from a server or a tool, as it is shown:
/// each character that could disguise it is a `_`. For showing and saving
/// only; what is asked for goes by the exact name. Letters of every script
/// stay, so two names stay two.
String undisguisedName(String name) => name.replaceAll(_disguising, '_');
