import 'package:conduit_core/models/openwebui_elicitation.dart';

/// What the person has filled in so far on an MCP server's form, and what
/// Submit sends from it, as the web form (and the Mac's card) sends it: a
/// field never set is left out; words typed, or given by the server's
/// default, go as they read, emptied too; an emptied number is left out (no
/// number schema takes the web's `null`); a list whose every choice was let
/// go goes empty.
class OpenWebUiElicitationDraft {
  OpenWebUiElicitationDraft(this.form) {
    for (final field in form.fields) {
      final value = field.defaultValue;
      switch (field.kind) {
        case OpenWebUiElicitationFieldKind.text:
          if (value is String) {
            _texts[field.name] = value;
            _set.add(field.name);
          }
        case OpenWebUiElicitationFieldKind.number:
          if (value is num) _texts[field.name] = value.toString();
        case OpenWebUiElicitationFieldKind.boolean:
          if (value is bool) _booleans[field.name] = value;
        case OpenWebUiElicitationFieldKind.choice:
        case OpenWebUiElicitationFieldKind.choices:
          final picked = field.defaultChoices;
          if (picked.isNotEmpty) _choices[field.name] = [...picked];
      }
    }
  }

  final OpenWebUiElicitation form;
  final Map<String, String> _texts = <String, String>{};

  /// Text fields typed in, or given a default.
  final Set<String> _set = <String>{};
  final Map<String, bool> _booleans = <String, bool>{};
  final Map<String, List<int>> _choices = <String, List<int>>{};

  OpenWebUiElicitationField? _field(String name) =>
      form.fields.where((f) => f.name == name).firstOrNull;

  /// The field [name]'s title, for the line naming one that fails.
  String title(String name) => _field(name)?.title ?? name;

  /// A text or number field's words.
  String text(String name) => _texts[name] ?? '';

  void type(String name, String text) {
    _texts[name] = text;
    _set.add(name);
  }

  /// The field let go as if never set: left out of what Submit sends (the
  /// native card's date picker clears a date this way).
  void clear(String name) {
    _texts.remove(name);
    _set.remove(name);
    _booleans.remove(name);
    _choices.remove(name);
  }

  /// A Yes-or-No field's answer; null until one is picked.
  bool? boolean(String name) => _booleans[name];

  /// Picks [value]; picked again, the field is unset.
  void pickBoolean(String name, bool value) {
    if (_booleans[name] == value) {
      _booleans.remove(name);
    } else {
      _booleans[name] = value;
    }
  }

  /// A choice field's picked option indices, in order.
  List<int> choices(String name) => List.unmodifiable(_choices[name] ?? []);

  /// Picks option [index]: the one choice of a list (picked again, the
  /// field is unset), or one more of several (picked again, let go).
  void pick(String name, int index) {
    final field = _field(name);
    if (field == null || index < 0 || index >= field.options.length) return;
    if (field.kind == OpenWebUiElicitationFieldKind.choice) {
      final now = _choices[name];
      if (now != null && now.length == 1 && now.first == index) {
        _choices.remove(name);
      } else {
        _choices[name] = [index];
      }
    } else if (field.kind == OpenWebUiElicitationFieldKind.choices) {
      final picked = _choices.putIfAbsent(name, () => <int>[]);
      if (!picked.remove(index)) {
        picked
          ..add(index)
          ..sort();
      }
    }
  }

  /// What an accept sends, field by field.
  List<OpenWebUiElicitationValue> values() => <OpenWebUiElicitationValue>[
    for (final field in form.fields)
      ?switch (field.kind) {
        OpenWebUiElicitationFieldKind.text ||
        OpenWebUiElicitationFieldKind.number => switch (text(field.name)) {
          final words
              when words.isNotEmpty ||
                  (field.kind == OpenWebUiElicitationFieldKind.text &&
                      _set.contains(field.name)) =>
            OpenWebUiElicitationValue(name: field.name, text: words),
          _ => null,
        },
        OpenWebUiElicitationFieldKind.boolean =>
          switch (_booleans[field.name]) {
            final value? => OpenWebUiElicitationValue(
              name: field.name,
              boolean: value,
            ),
            null => null,
          },
        OpenWebUiElicitationFieldKind.choice => switch (_choices[field.name]) {
          final picked? when picked.isNotEmpty => OpenWebUiElicitationValue(
            name: field.name,
            choices: List.unmodifiable(picked),
          ),
          _ => null,
        },
        OpenWebUiElicitationFieldKind.choices => switch (_choices[field.name]) {
          final picked? => OpenWebUiElicitationValue(
            name: field.name,
            choices: List.unmodifiable(picked),
          ),
          null => null,
        },
      },
  ];

  /// The accept answer, or the first field that does not pass.
  OpenWebUiElicitationCheck check() =>
      checkOpenWebUiElicitation(form, values());
}
