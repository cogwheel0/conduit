/// The headers in a connection's form. A saved one goes to the saved server
/// alone. One typed in the form goes wherever it is saved, but typed at another
/// server it leaves the saved one of its name in place for its own.
final class FormHeaders {
  FormHeaders([Map<String, String> saved = const {}]) : _saved = {...saved};

  final Map<String, String> _saved;
  final Map<String, String> _typed = {};

  Map<String, String> toSend({required bool anotherServer}) => {
    if (!anotherServer) ..._saved,
    for (final MapEntry(:key, :value) in _typed.entries)
      if (anotherServer || !_saved.keys.any(_named(key))) key: value,
  };

  /// The saved headers left behind, which the form has to name.
  List<String> notSent({required bool anotherServer}) => [
    for (final name in _saved.keys)
      if (anotherServer && !_typed.keys.any(_named(name))) name,
  ];

  void add(String name, String value, {required bool anotherServer}) {
    remove(name, anotherServer: anotherServer);
    _typed[name] = value;
  }

  void remove(String name, {required bool anotherServer}) {
    _typed.removeWhere((key, _) => _named(name)(key));
    if (!anotherServer) _saved.removeWhere((key, _) => _named(name)(key));
  }

  /// [saved] in place of the saved ones, once they changed beside the form.
  void replaceSaved(Map<String, String> saved) => _saved
    ..clear()
    ..addAll(saved);

  static bool Function(String) _named(String name) =>
      (other) => other.toLowerCase() == name.toLowerCase();
}
