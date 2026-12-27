import 'dart:convert';

import 'package:meta/meta.dart';

/// The app's own scheme: `conduit://chat/{id}`, `conduit://new?q={text}`.
const String kConduitLinkScheme = 'conduit';

/// The longest text a [ConduitNewChatLink] carries, in characters.
const int kConduitLinkMaxText = 8000;

/// What a link in the app's own scheme asks for ([parseConduitLink]).
@immutable
sealed class ConduitLink {
  const ConduitLink();
}

/// `conduit://chat/{id}`: a chat of the account in use, or one kept on the
/// device.
final class ConduitChatLink extends ConduitLink {
  const ConduitChatLink(this.chatId);

  final String chatId;
}

/// `conduit://new?q={text}`: a new chat with [text] in its message box. Any
/// page or app can open such a link, so it is never sent by itself.
final class ConduitNewChatLink extends ConduitLink {
  const ConduitNewChatLink(this.text);

  /// Null when the link brings none.
  final String? text;
}

final RegExp _chatId = RegExp(r'^[A-Za-z0-9:_.-]{1,128}$');

/// What [link] asks for, or null when it is neither a chat's link nor a new
/// chat's: the widget's other actions, sign-in's redirect, any other name.
///
/// The Mac app has the same rule (`deep_link.rs`), and runs the same cases:
/// `test/fixtures/conduit_link.json`. Read by hand, as `Uri` resolves `..`
/// into another link that looks valid.
ConduitLink? parseConduitLink(String link) {
  final text = link.trim();
  final colon = text.indexOf(':');
  if (colon < 0 ||
      text.substring(0, colon).toLowerCase() != kConduitLinkScheme) {
    return null;
  }
  final address = text.substring(colon + 1).split('#').first;
  final mark = address.indexOf('?');
  final path = mark < 0 ? address : address.substring(0, mark);
  // `conduit:chat/x` too: both are seen in the wild.
  final segments = [
    for (final segment in path.split('/'))
      if (segment.isNotEmpty) _decoded(segment),
  ];
  if (segments.isEmpty ||
      segments.length > 2 ||
      segments.any((segment) => segment == '.' || segment == '..')) {
    return null;
  }
  final id = segments.elementAtOrNull(1);
  switch (segments.first) {
    case 'chat' when id != null && _chatId.hasMatch(id):
      return ConduitChatLink(id);
    // `new_chat` is the widget's.
    case 'new' || 'new_chat' when id == null:
      return ConduitNewChatLink(
        _newChatText(mark < 0 ? '' : address.substring(mark + 1)),
      );
  }
  return null;
}

String? _newChatText(String query) {
  final pairs = [
    for (final pair in query.split('&'))
      if (pair.split('=') case [final key, ...final value])
        (_formDecoded(key), _formDecoded(value.join('='))),
  ];
  String? first(String key) => pairs.where((p) => p.$1 == key).firstOrNull?.$2;
  final text = first('q') ?? first('prompt');
  if (text == null || text.trim().isEmpty) return null;
  final characters = text.runes;
  return characters.length <= kConduitLinkMaxText
      ? text
      : String.fromCharCodes(characters.take(kConduitLinkMaxText));
}

String _formDecoded(String text) => _decoded(text.replaceAll('+', ' '));

final RegExp _escape = RegExp('%([0-9A-Fa-f]{2})');

/// [text] with its `%XX` escapes decoded. `Uri` throws at a lone `%`, which
/// a link typed by hand can have.
String _decoded(String text) {
  final bytes = <int>[];
  var from = 0;
  for (final escape in _escape.allMatches(text)) {
    bytes
      ..addAll(utf8.encode(text.substring(from, escape.start)))
      ..add(int.parse(escape[1]!, radix: 16));
    from = escape.end;
  }
  bytes.addAll(utf8.encode(text.substring(from)));
  return utf8.decode(bytes, allowMalformed: true);
}
