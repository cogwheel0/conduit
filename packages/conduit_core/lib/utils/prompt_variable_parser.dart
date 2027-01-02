import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/utils/openwebui_request_variables.dart';

/// Represents a parsed prompt variable.
///
/// Variables can be either system variables (auto-resolved) or custom input
/// variables (require user input).
///
/// Syntax: `{{variable_name}}` or `{{variable_name | type:property=value}}`
class PromptVariable {
  const PromptVariable({
    required this.fullMatch,
    required this.name,
    required this.type,
    required this.properties,
    required this.start,
    required this.end,
  });

  /// The full matched string including `{{` and `}}`.
  final String fullMatch;

  /// The variable name (e.g., "description", "CURRENT_DATE").
  final String name;

  /// The input type (e.g., "text", "textarea", "select", "number").
  /// Null for simple variables without type specification.
  final PromptVariableType type;

  /// Additional properties like placeholder, default, required, options.
  final Map<String, String> properties;

  /// Start index of the match in the original string.
  final int start;

  /// End index of the match in the original string.
  final int end;

  /// Whether it is a name alone, `{{variable_name}}`.
  bool get isPlain => !fullMatch.contains('|');

  /// Whether this variable requires user input.
  bool get requiresUserInput => !isSystemVariable;

  /// Whether this is a system variable that can be auto-resolved.
  bool get isSystemVariable {
    final upper = name.toUpperCase();
    return _systemVariableNames.contains(upper);
  }

  /// Whether this field is marked as required.
  bool get isRequired => switch (properties['required']?.toLowerCase()) {
    null || '' || 'false' => false,
    _ => true,
  };

  /// What the prompt calls the field, if it does.
  String? get label => properties['label'];

  /// Get the placeholder text, if specified.
  String? get placeholder => properties['placeholder'];

  /// Get the default value, if specified.
  String? get defaultValue => properties['default'];

  /// Get min value for number inputs.
  double? get min {
    final val = properties['min'];
    return val != null ? double.tryParse(val) : null;
  }

  /// Get max value for number inputs.
  double? get max {
    final val = properties['max'];
    return val != null ? double.tryParse(val) : null;
  }

  /// Get step value for number inputs.
  double? get step {
    final val = properties['step'];
    return val != null ? double.tryParse(val) : null;
  }

  /// Get options for select inputs.
  List<String> get options {
    final optionsStr = properties['options'];
    if (optionsStr == null) return const [];
    // Parse JSON array format: ["Option1","Option2"]
    final trimmed = optionsStr.trim();
    if (!trimmed.startsWith('[') || !trimmed.endsWith(']')) return const [];
    try {
      return [
        for (final option in jsonDecode(trimmed) as List)
          if (option is num && option == option.truncate())
            '${option.truncate()}'
          else if (option is String || option is num || option is bool)
            '$option',
      ].where((option) => option.isNotEmpty).toList();
    } on FormatException {
      // No JSON, as with single quotation marks: split at the commas.
    }
    final inner = trimmed.substring(1, trimmed.length - 1);
    return inner
        .split(',')
        .map((s) => s.trim())
        .map(
          (s) => s.length > 1 && s.startsWith("'") && s.endsWith("'")
              ? s.substring(1, s.length - 1)
              : _unquoted(s),
        )
        .where((s) => s.isNotEmpty)
        .toList();
  }

  /// Display label for the variable: its [label], else formatted from its name.
  String get displayLabel {
    if (label case final label? when label.isNotEmpty) return label;
    // Convert snake_case or camelCase to Title Case
    final words = name
        .replaceAllMapped(
          RegExp(r'([a-z])([A-Z])'),
          (m) => '${m.group(1)} ${m.group(2)}',
        )
        .replaceAll('_', ' ')
        .split(' ')
        .map(
          (w) => w.isNotEmpty
              ? '${w[0].toUpperCase()}${w.substring(1).toLowerCase()}'
              : '',
        )
        .join(' ');
    return words;
  }

  static const Set<String> _systemVariableNames = {
    'CLIPBOARD',
    'CURRENT_DATE',
    'CURRENT_DATETIME',
    'CURRENT_TIME',
    'CURRENT_TIMEZONE',
    'CURRENT_WEEKDAY',
    'USER_NAME',
    'USER_LANGUAGE',
    'USER_LOCATION',
  };
}

/// Types of prompt variable inputs.
enum PromptVariableType {
  /// Simple text input (single line).
  text,

  /// Multi-line text input.
  textarea,

  /// Dropdown select.
  select,

  /// Number input.
  number,
}

/// [value] without a pair of quotation marks around it. One that is escaped inside
/// stays as it is written, as Open WebUI leaves it.
String _unquoted(String value) =>
    value.length > 1 && value.startsWith('"') && value.endsWith('"')
    ? value.substring(1, value.length - 1)
    : value;

/// Parses prompt content to extract variables, as Open WebUI's
/// `extractInputVariables` (`src/lib/utils/index.ts`) reads them.
class PromptVariableParser {
  const PromptVariableParser();

  /// Regular expression to match prompt variables.
  /// Matches: {{variable_name}} or {{variable_name | type:prop=value:prop2=value2}}
  static final _variablePattern = RegExp(
    r'\{\{([^{}|]+?)(?:\s*\|\s*([^}]+?))?\}\}',
    multiLine: true,
  );

  /// Parse all variables from prompt content.
  List<PromptVariable> parse(String content) {
    final variables = <PromptVariable>[];
    final matches = _variablePattern.allMatches(content);

    for (final match in matches) {
      final fullMatch = match.group(0)!;
      final name = match.group(1)!.trim();
      final typeAndProps = match.group(2)?.trim();

      var type = PromptVariableType.text;
      final properties = <String, String>{};

      if (typeAndProps != null && typeAndProps.isNotEmpty) {
        // Parse type and properties: type:prop1=value1:prop2=value2
        final parts = _parseTypeAndProperties(typeAndProps);
        type = parts.type;
        properties.addAll(parts.properties);
      }

      variables.add(
        PromptVariable(
          fullMatch: fullMatch,
          name: name,
          type: type,
          properties: properties,
          start: match.start,
          end: match.end,
        ),
      );
    }

    return variables;
  }

  /// Parse type and properties from the part after `|`.
  _TypeAndProperties _parseTypeAndProperties(String input) {
    var type = PromptVariableType.text;
    final properties = <String, String>{};

    // Split by `:` but handle nested structures like options=["a","b"]
    final segments = _splitProperties(input);

    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i].trim();
      if (segment.isEmpty) continue;

      if (i == 0 && (!segment.contains('=') || segment.startsWith('type='))) {
        type = _parseType(segment.replaceFirst('type=', '').trim());
      } else if (segment.contains('=')) {
        // Property=value pair
        final eqIndex = segment.indexOf('=');
        final key = segment.substring(0, eqIndex).trim().toLowerCase();
        properties[key] = _unquoted(segment.substring(eqIndex + 1).trim());
      } else if (segment.toLowerCase() == 'required') {
        // Boolean flag
        properties['required'] = 'true';
      }
    }

    return _TypeAndProperties(type: type, properties: properties);
  }

  /// [input] split at each `:` that is in no quotation marks and no brackets.
  /// Apostrophes and round brackets are words' own.
  List<String> _splitProperties(String input) {
    final segments = <String>[];
    var start = 0;
    var depth = 0;
    var inQuotes = false;
    for (var i = 0; i < input.length; i++) {
      switch (input[i]) {
        case r'\':
          i++;
        case '"':
          inQuotes = !inQuotes;
        case '[' || '{' when !inQuotes:
          depth++;
        case ']' || '}' when !inQuotes:
          depth--;
        case ':' when !inQuotes && depth == 0:
          segments.add(input.substring(start, i));
          start = i + 1;
      }
    }
    return segments..add(input.substring(start));
  }

  PromptVariableType _parseType(String typeStr) {
    return switch (typeStr.toLowerCase()) {
      'select' => PromptVariableType.select,
      'number' => PromptVariableType.number,
      // Open WebUI has a field of its own for each of these but the first. Here they
      // are written out.
      'text' ||
      'checkbox' ||
      'color' ||
      'date' ||
      'datetime-local' ||
      'email' ||
      'map' ||
      'month' ||
      'range' ||
      'tel' ||
      'time' ||
      'url' => PromptVariableType.text,
      _ => PromptVariableType.textarea,
    };
  }

  /// Check if content has any variables that require user input.
  bool hasUserInputVariables(String content) {
    final variables = parse(content);
    return variables.any((v) => v.requiresUserInput);
  }

  /// Check if content has any variables (system or user input).
  bool hasVariables(String content) {
    return _variablePattern.hasMatch(content);
  }
}

class _TypeAndProperties {
  const _TypeAndProperties({required this.type, required this.properties});

  final PromptVariableType type;
  final Map<String, String> properties;
}

/// Resolves system variables to their actual values, those that a system prompt gets
/// ([buildOpenWebUiPromptVariables]).
class SystemVariableResolver {
  /// [clipboard] resolves `{{CLIPBOARD}}`. It defaults to an always-empty
  /// clipboard because reaching the system one is a host capability the core
  /// does not have — Flutter uses a platform channel, the renderer
  /// the async Clipboard API.
  const SystemVariableResolver({
    this.userName,
    this.userLanguage,
    this.userLocation,
    this.clipboard = const NullClipboardPort(),
  });

  final String? userName;
  final String? userLanguage;
  final String? userLocation;
  final ClipboardPort clipboard;

  /// Resolve a system variable to its value.
  /// Returns null if the variable cannot be resolved.
  Future<String?> resolve(String variableName) async {
    final upper = variableName.toUpperCase();

    switch (upper) {
      case 'CLIPBOARD':
        return _getClipboard();
      case 'USER_LOCATION':
        return userLocation ?? '';
      // Only those that are filled in ([PromptVariable.isSystemVariable]): what else
      // the map has of the person is theirs to give.
      case _ when PromptVariable._systemVariableNames.contains(upper):
        return buildOpenWebUiPromptVariables(
              now: clock.now(),
              userName: userName ?? '',
              userEmail: '',
              userLanguage: userLanguage ?? '',
            )['{{$upper}}']
            as String?;
      default:
        return null;
    }
  }

  /// Empty string rather than null on failure: `{{CLIPBOARD}}` should
  /// disappear from the prompt, not leave the variable unresolved and block
  /// the send.
  Future<String?> _getClipboard() async => await clipboard.readText() ?? '';
}

/// Result of processing a prompt with variables.
class ProcessedPrompt {
  const ProcessedPrompt({
    required this.content,
    required this.userInputVariables,
  });

  /// The prompt content with system variables already resolved.
  final String content;

  /// Variables that still require user input, each name once.
  final List<PromptVariable> userInputVariables;

  /// Whether user input is still needed.
  bool get needsUserInput => userInputVariables.isNotEmpty;
}

/// Processes prompt content by resolving system variables and identifying
/// user input variables.
class PromptProcessor {
  const PromptProcessor({required this.parser, required this.systemResolver});

  final PromptVariableParser parser;
  final SystemVariableResolver systemResolver;

  /// Process prompt content.
  ///
  /// Returns a [ProcessedPrompt] with system variables resolved and
  /// a list of variables that need user input.
  Future<ProcessedPrompt> process(String content) async {
    final variables = parser.parse(content);
    if (variables.isEmpty) {
      return ProcessedPrompt(content: content, userInputVariables: const []);
    }

    var processedContent = content;
    // Each name once. Of several the last that says what it is counts, as on Open
    // WebUI, in the place of the first.
    final userInputVars = <String, PromptVariable>{};
    for (final variable in variables) {
      if (variable.isSystemVariable) continue;
      if (variable.isPlain) {
        userInputVars.putIfAbsent(variable.name, () => variable);
      } else {
        userInputVars[variable.name] = variable;
      }
    }

    // Process variables in reverse order to preserve indices
    for (final variable in variables.reversed) {
      if (variable.isSystemVariable) {
        final resolved = await systemResolver.resolve(variable.name);
        if (resolved != null) {
          processedContent = processedContent.replaceRange(
            variable.start,
            variable.end,
            resolved,
          );
        }
      }
    }

    return ProcessedPrompt(
      content: processedContent,
      userInputVariables: userInputVars.values.toList(),
    );
  }

  /// Apply user-provided values to the processed content.
  String applyUserValues(String content, Map<String, String> values) {
    final variables = parser.parse(content);
    if (variables.isEmpty) return content;

    var result = content;

    // Apply in reverse order to preserve indices
    for (final variable in variables.reversed) {
      if (!variable.isSystemVariable && values.containsKey(variable.name)) {
        result = result.replaceRange(
          variable.start,
          variable.end,
          values[variable.name]!,
        );
      }
    }

    return result;
  }
}
