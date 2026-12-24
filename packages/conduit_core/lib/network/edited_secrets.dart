/// A secret with a field of its own in a connection's form.
enum SecretField { key, token, memoryKey }

/// A header as the form lists it at the server its address names. One that is
/// [asked] is known from another server and needs a value of its own here.
typedef EditedHeader = ({String value, bool asked});

/// The secrets a connection's form holds, and the one rule for them: each
/// belongs to the server the address named when it was typed, a saved one to
/// the server it was saved for. It is shown and sent only there. Until
/// something is saved, the form is one draft for whatever address it ends with.
final class EditedSecrets {
  EditedSecrets({this.savedFor, Map<String, String> headers = const {}})
    : server = savedFor,
      _saved = Map.of(headers);

  /// The origin of the saved connection's server, null for a new one.
  final String? savedFor;
  final Map<String, String> _saved;

  /// The origin the address names now, null while it can't be read.
  String? server;

  /// What was typed for each server, by [SecretField] or header name. A header
  /// that is null was removed there. What was typed while the address could
  /// not be read is under null: it goes with the address until [claim].
  final Map<String?, Map<Object, String?>> _typed = {};

  bool get elsewhere => server != savedFor;

  /// The server that what is typed now belongs to, if to one.
  String? get _owner => savedFor == null ? null : server;

  Map<Object, String?> get _here => {...?_typed[_owner], ...?_typed[null]};

  /// The form does something with [server]: what is under no server is its.
  void claim() {
    final loose = _owner == null ? null : _typed.remove(null);
    if (loose != null) (_typed[_owner] ??= {}).addAll(loose);
  }

  /// Types [value] for a [SecretField] or a header; null removes a header.
  void type(Object secret, String? value) {
    claim();
    (_typed[_owner] ??= {})[secret] = value;
  }

  bool isTyped(SecretField field) => _here.containsKey(field);

  String text(SecretField field) => _here[field] ?? '';

  bool get headersEdited => _here.keys.any((secret) => secret is String);

  /// The headers here, by their exact names, in an order that stays.
  Map<String, EditedHeader> get headers => {
    for (final name in {
      ..._saved.keys,
      for (final typed in _typed.values) ...typed.keys.whereType<String>(),
    })
      name: ?_header(name),
  };

  EditedHeader? _header(String name) {
    final here = _here;
    if (here.containsKey(name) && here[name] == null) return null;
    final value = here[name] ?? (elsewhere ? null : _saved[name]);
    final asked =
        elsewhere &&
        {
          savedFor,
          ..._typed.keys,
        }.any((other) => other != null && other != server && _has(other, name));
    return value == null && !asked ? null : (value: value ?? '', asked: asked);
  }

  bool _has(String server, String name) {
    final typed = _typed[server] ?? const {};
    return typed.containsKey(name)
        ? typed[name] != null
        : server == savedFor && _saved.containsKey(name);
  }

  /// The headers that still ask for a value.
  List<String> get asking => [
    for (final MapEntry(:key, value: (:value, :asked)) in headers.entries)
      if (asked && value.trim().isEmpty) key,
  ];

  /// The headers to send to [server].
  Map<String, String> get toSend => {
    for (final MapEntry(:key, value: (:value, :asked)) in headers.entries)
      if (!asked || value.trim().isNotEmpty) key: value,
  };
}
