import 'package:meta/meta.dart';

import 'openwebui_chat_prompt.dart' show boundedOpenWebUiString;

/// An MCP server's request for input, as Open WebUI forwards it over the
/// socket (`request:elicitation`) and its web client's `ElicitationDialog`
/// builds a form from it.
///
/// Everything here is the MCP server's text: callers draw it as plain text.
/// Lengths are bounded so a server cannot fill the screen.
@immutable
class OpenWebUiElicitation {
  const OpenWebUiElicitation({
    required this.serverName,
    required this.message,
    required this.fields,
    required this.supported,
    this.url,
    this.interactionId,
  });

  /// The MCP server's name, as Open WebUI names it.
  final String serverName;
  final String message;

  /// Set in URL mode: the page the server asks the user to open, instead
  /// of a form. Open WebUI has already checked it is http(s) with a host.
  final String? url;

  /// Open WebUI's id for this request; `request:interaction:done` names it
  /// when the server stops waiting.
  final String? interactionId;
  final List<OpenWebUiElicitationField> fields;

  /// Whether every field is a kind the form can draw. Otherwise the user
  /// can only decline or cancel, as on the web.
  final bool supported;

  bool get urlMode => url != null;

  /// The answer to give when the user cancels, or nobody answers.
  static const Map<String, dynamic> cancelled = <String, dynamic>{
    'action': 'cancel',
  };

  /// The answer to give when the user declines.
  static const Map<String, dynamic> declined = <String, dynamic>{
    'action': 'decline',
  };
}

/// What a field takes, and how the form draws it.
enum OpenWebUiElicitationFieldKind {
  /// Words (a `string` with no choices); [OpenWebUiElicitationField.format]
  /// may narrow it.
  text,

  /// A number; [OpenWebUiElicitationField.integer] for a whole one.
  number,

  /// Yes or No.
  boolean,

  /// One of [OpenWebUiElicitationField.options].
  choice,

  /// Any of [OpenWebUiElicitationField.options] (an `array` of choices).
  choices,
}

/// The `format` of a text field the form checks, as the web's input types
/// do.
enum OpenWebUiElicitationFormat { none, email, uri, date, dateTime }

@immutable
class OpenWebUiElicitationOption {
  const OpenWebUiElicitationOption({required this.value, required this.label});

  /// The schema's own value, sent back as it came.
  final Object? value;
  final String label;
}

@immutable
class OpenWebUiElicitationField {
  const OpenWebUiElicitationField({
    required this.name,
    required this.title,
    required this.description,
    required this.required,
    required this.kind,
    this.format = OpenWebUiElicitationFormat.none,
    this.integer = false,
    this.options = const <OpenWebUiElicitationOption>[],
    this.minLength,
    this.maxLength,
    this.minimum,
    this.maximum,
    this.minItems,
    this.maxItems,
    this.defaultValue,
  });

  /// The key its answer goes under.
  final String name;

  /// The schema's `title`, else [name].
  final String title;
  final String description;
  final bool required;
  final OpenWebUiElicitationFieldKind kind;
  final OpenWebUiElicitationFormat format;
  final bool integer;
  final List<OpenWebUiElicitationOption> options;
  final int? minLength;
  final int? maxLength;
  final num? minimum;
  final num? maximum;
  final int? minItems;
  final int? maxItems;

  /// The schema's `default`, as it came.
  final Object? defaultValue;

  /// [defaultValue] as option indices, for a choice field.
  List<int> get defaultChoices {
    final value = defaultValue;
    if (kind == OpenWebUiElicitationFieldKind.choice) {
      final index = options.indexWhere((o) => o.value == value);
      return index < 0 ? const <int>[] : <int>[index];
    }
    if (kind == OpenWebUiElicitationFieldKind.choices && value is List) {
      return <int>[
        for (var i = 0; i < options.length; i++)
          if (value.contains(options[i].value)) i,
      ];
    }
    return const <int>[];
  }
}

/// One field's value as the user left it: typed [text] (text and number
/// fields), a [boolean], or the picked [choices] (option indices). A field
/// the user never set is absent (or null). As in the web form, a text field
/// the user emptied holds `""` and a multi-choice field with every choice
/// let go holds `[]`; both are answered as such.
@immutable
class OpenWebUiElicitationValue {
  const OpenWebUiElicitationValue({
    required this.name,
    this.text,
    this.boolean,
    this.choices,
  });

  final String name;
  final String? text;
  final bool? boolean;
  final List<int>? choices;
}

/// The outcome of checking a filled-in form: the `accept` answer, or the
/// first field that does not pass.
@immutable
class OpenWebUiElicitationCheck {
  const OpenWebUiElicitationCheck._(this.answer, this.invalidField);

  final Map<String, dynamic>? answer;

  /// The name of the first field that does not pass.
  final String? invalidField;
}

const int _maxFields = 50;
const int _maxOptions = 200;

/// The form [data] (a `request:elicitation` event's payload) asks for, or
/// null when it is not one.
OpenWebUiElicitation? parseOpenWebUiElicitation(Object? data) {
  if (data is! Map) return null;
  final mode = data['mode'];
  final rawUrl = data['url'];
  final url = mode == 'url' && rawUrl is String ? rawUrl.trim() : null;
  final interaction = data['interaction_id'];
  final serverName = boundedOpenWebUiString(data['server_name'], 100);
  final message = boundedOpenWebUiString(data['message'], 4000);
  final interactionId = interaction is String ? interaction : null;
  if (url != null) {
    final uri = Uri.tryParse(url);
    final usable =
        uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        url.length <= 2048;
    return OpenWebUiElicitation(
      serverName: serverName,
      message: message,
      url: usable ? url : null,
      interactionId: interactionId,
      fields: const <OpenWebUiElicitationField>[],
      supported: usable,
    );
  }
  final schema = data['requestedSchema'];
  final properties = schema is Map ? schema['properties'] : null;
  final requiredNames = schema is Map && schema['required'] is List
      ? (schema['required'] as List).whereType<String>().toSet()
      : const <String>{};
  final fields = <OpenWebUiElicitationField>[];
  var supported = properties is Map && properties.length <= _maxFields;
  if (properties is Map && supported) {
    for (final entry in properties.entries) {
      final field = _field(
        entry.key.toString(),
        entry.value,
        requiredNames.contains(entry.key),
      );
      if (field == null) {
        supported = false;
        break;
      }
      fields.add(field);
    }
  }
  return OpenWebUiElicitation(
    serverName: serverName,
    message: message,
    interactionId: interactionId,
    fields: supported
        ? List<OpenWebUiElicitationField>.unmodifiable(fields)
        : const <OpenWebUiElicitationField>[],
    supported: supported,
  );
}

/// The choices `ElicitationDialog` offers for [schema]: `enum` (titled by
/// `enumNames`), else `oneOf`, else `anyOf`; null when there are too many.
List<OpenWebUiElicitationOption>? _options(Object? schema) {
  if (schema is! Map) return const <OpenWebUiElicitationOption>[];
  final values = schema['enum'];
  if (values is List) {
    final names = schema['enumNames'];
    if (values.length > _maxOptions) return null;
    return <OpenWebUiElicitationOption>[
      for (var i = 0; i < values.length; i++)
        OpenWebUiElicitationOption(
          value: values[i],
          label: boundedOpenWebUiString(
            names is List && i < names.length && names[i] != null
                ? names[i]
                : values[i],
            200,
          ),
        ),
    ];
  }
  for (final key in const ['oneOf', 'anyOf']) {
    final list = schema[key];
    if (list is! List) continue;
    if (list.length > _maxOptions) return null;
    return <OpenWebUiElicitationOption>[
      for (final item in list)
        if (item is Map)
          OpenWebUiElicitationOption(
            value: item['const'],
            label: boundedOpenWebUiString(item['title'] ?? item['const'], 200),
          ),
    ];
  }
  return const <OpenWebUiElicitationOption>[];
}

int? _int(Object? value) => value is int
    ? value
    : value is double && value == value.roundToDouble()
    ? value.toInt()
    : null;

OpenWebUiElicitationField? _field(String name, Object? raw, bool required) {
  if (raw is! Map) return null;
  final type = raw['type'];
  final title = boundedOpenWebUiString(raw['title'] ?? name, 200);
  final description = boundedOpenWebUiString(raw['description'], 1000);
  if (type == 'array') {
    final options = _options(raw['items']);
    if (options == null || options.isEmpty) return null;
    return OpenWebUiElicitationField(
      name: name,
      title: title,
      description: description,
      required: required,
      kind: OpenWebUiElicitationFieldKind.choices,
      options: List.unmodifiable(options),
      minItems: _int(raw['minItems']),
      maxItems: _int(raw['maxItems']),
      defaultValue: raw['default'],
    );
  }
  if (type is! String ||
      !const {'string', 'number', 'integer', 'boolean'}.contains(type)) {
    return null;
  }
  final options = _options(raw);
  if (options == null) return null;
  final OpenWebUiElicitationFieldKind kind;
  if (type == 'boolean') {
    kind = OpenWebUiElicitationFieldKind.boolean;
  } else if (options.isNotEmpty) {
    kind = OpenWebUiElicitationFieldKind.choice;
  } else if (type == 'string') {
    kind = OpenWebUiElicitationFieldKind.text;
  } else {
    kind = OpenWebUiElicitationFieldKind.number;
  }
  final minimum = raw['minimum'];
  final maximum = raw['maximum'];
  return OpenWebUiElicitationField(
    name: name,
    title: title,
    description: description,
    required: required,
    kind: kind,
    format: switch (raw['format']) {
      'email' => OpenWebUiElicitationFormat.email,
      'uri' => OpenWebUiElicitationFormat.uri,
      'date' => OpenWebUiElicitationFormat.date,
      'date-time' => OpenWebUiElicitationFormat.dateTime,
      _ => OpenWebUiElicitationFormat.none,
    },
    integer: type == 'integer',
    options: kind == OpenWebUiElicitationFieldKind.choice
        ? List.unmodifiable(options)
        : const <OpenWebUiElicitationOption>[],
    minLength: _int(raw['minLength']),
    maxLength: _int(raw['maxLength']),
    minimum: minimum is num ? minimum : null,
    maximum: maximum is num ? maximum : null,
    defaultValue: raw['default'],
  );
}

final RegExp _email = RegExp(r'^[^@\s]+@[^@\s]+$');
final RegExp _date = RegExp(r'^\d{4}-\d{2}-\d{2}$');

bool _validDate(String text) {
  if (!_date.hasMatch(text)) return false;
  final parsed = DateTime.tryParse(text);
  if (parsed == null) return false;
  // `DateTime.tryParse` rolls 2026-02-30 over into March.
  final month = int.parse(text.substring(5, 7));
  final day = int.parse(text.substring(8, 10));
  return parsed.month == month && parsed.day == day;
}

/// Checks [values] against [request]'s fields the way the web form does
/// (required fields, lengths, bounds, whole numbers, email, link and date
/// formats, how many choices) and builds the `accept` answer: every field
/// with a value, the rest left out.
OpenWebUiElicitationCheck checkOpenWebUiElicitation(
  OpenWebUiElicitation request,
  List<OpenWebUiElicitationValue> values,
) {
  // No form to fill: only Decline and Cancel answer it.
  if (!request.supported || request.urlMode) {
    return const OpenWebUiElicitationCheck._(null, null);
  }
  final byName = <String, OpenWebUiElicitationValue>{
    for (final value in values) value.name: value,
  };
  final content = <String, dynamic>{};
  OpenWebUiElicitationCheck invalid(OpenWebUiElicitationField field) =>
      OpenWebUiElicitationCheck._(null, field.name);
  for (final field in request.fields) {
    final value = byName[field.name];
    switch (field.kind) {
      case OpenWebUiElicitationFieldKind.text:
        final text = value?.text;
        if (text == null || text.isEmpty) {
          if (field.required) return invalid(field);
          // An emptied field is sent empty, unchecked, as the browser's own
          // checks skip an empty value.
          if (text != null) content[field.name] = text;
          continue;
        }
        final length = text.runes.length;
        if ((field.minLength != null && length < field.minLength!) ||
            (field.maxLength != null && length > field.maxLength!)) {
          return invalid(field);
        }
        final ok = switch (field.format) {
          OpenWebUiElicitationFormat.email => _email.hasMatch(text),
          OpenWebUiElicitationFormat.uri => () {
            final uri = Uri.tryParse(text);
            return uri != null && uri.hasScheme && uri.scheme.isNotEmpty;
          }(),
          OpenWebUiElicitationFormat.date => _validDate(text),
          _ => true,
        };
        if (!ok) return invalid(field);
        content[field.name] = text;
      case OpenWebUiElicitationFieldKind.number:
        final text = value?.text?.trim() ?? '';
        if (text.isEmpty) {
          if (field.required) return invalid(field);
          continue;
        }
        final num? number = field.integer
            ? int.tryParse(text)
            : num.tryParse(text);
        if (number == null ||
            (number is double && !number.isFinite) ||
            (field.minimum != null && number < field.minimum!) ||
            (field.maximum != null && number > field.maximum!)) {
          return invalid(field);
        }
        content[field.name] = number;
      case OpenWebUiElicitationFieldKind.boolean:
        final boolean = value?.boolean;
        if (boolean == null) {
          if (field.required) return invalid(field);
          continue;
        }
        content[field.name] = boolean;
      case OpenWebUiElicitationFieldKind.choice:
        final picked = value?.choices ?? const <int>[];
        if (picked.isEmpty) {
          if (field.required) return invalid(field);
          continue;
        }
        final index = picked.first;
        if (picked.length != 1 || index < 0 || index >= field.options.length) {
          return invalid(field);
        }
        content[field.name] = field.options[index].value;
      case OpenWebUiElicitationFieldKind.choices:
        final chosen = value?.choices;
        if (chosen == null) {
          if (field.required) return invalid(field);
          continue;
        }
        final picked = chosen.toSet().toList()..sort();
        if (picked.any((i) => i < 0 || i >= field.options.length)) {
          return invalid(field);
        }
        // A required list takes at least one choice, as the browser has it.
        if (picked.isEmpty && field.required) return invalid(field);
        if (picked.length < (field.minItems ?? 0) ||
            (field.maxItems != null && picked.length > field.maxItems!)) {
          return invalid(field);
        }
        content[field.name] = <Object?>[
          for (final i in picked) field.options[i].value,
        ];
    }
  }
  return OpenWebUiElicitationCheck._(<String, dynamic>{
    'action': 'accept',
    'content': content,
  }, null);
}
