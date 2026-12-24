/// The headers in a connection's form. A saved one the form only kept goes to
/// the saved server alone; one typed in the form goes wherever it is saved.
final class FormHeaders {
  FormHeaders([Map<String, String> saved = const {}]) : _all = {...saved};

  final Map<String, String> _all;
  final Set<String> _typed = {};

  Map<String, String> toSend({required bool anotherServer}) => {
    for (final MapEntry(:key, :value) in _all.entries)
      if (!anotherServer || _typed.contains(key)) key: value,
  };

  /// The saved headers left behind, which the form has to name.
  List<String> notSent({required bool anotherServer}) => [
    for (final name in _all.keys)
      if (anotherServer && !_typed.contains(name)) name,
  ];

  /// Adds [name] over one that is not sent, in any spelling of it.
  void add(String name, String value, {required bool anotherServer}) {
    notSent(anotherServer: anotherServer)
        .where((left) => left.toLowerCase() == name.toLowerCase())
        .forEach(_all.remove);
    _all[name] = value;
    _typed.add(name);
  }

  void remove(String name) {
    _all.remove(name);
    _typed.remove(name);
  }
}
