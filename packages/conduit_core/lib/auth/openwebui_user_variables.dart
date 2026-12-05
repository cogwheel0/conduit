import 'dart:convert';

/// One of the account's user variables, as Settings › Account lists it: a
/// name and its value. Open WebUI fills `{{user.variables.<name>}}` in a
/// model's system prompt with the value, so a value can be private: it is
/// never logged or put in an error ([toString] leaves it out).
final class OpenWebUiUserVariable {
  const OpenWebUiUserVariable(this.name, this.value);

  final String name;
  final String value;

  @override
  bool operator ==(Object other) =>
      other is OpenWebUiUserVariable &&
      other.name == name &&
      other.value == value;

  @override
  int get hashCode => Object.hash(name, value);

  @override
  String toString() => 'OpenWebUiUserVariable($name, <redacted>)';
}

/// Why a set of user variables cannot be saved.
enum OpenWebUiUserVariablesProblemKind {
  /// The name is not lowercase snake case (`^[a-z][a-z0-9_]*$`), or a row
  /// with a value has no name.
  name,

  /// Another row before it has the same name.
  duplicate,

  /// The value is longer than [openWebUiUserVariableMaxValueLength].
  tooLong,

  /// All of them together are larger than
  /// [openWebUiUserVariablesMaxJsonLength]: no one row is at fault.
  tooLarge,
}

/// The first row of a set that cannot be saved, and why. Says nothing of the
/// values.
final class OpenWebUiUserVariablesProblem implements Exception {
  const OpenWebUiUserVariablesProblem(this.kind, {this.row});

  final OpenWebUiUserVariablesProblemKind kind;

  /// The row at fault, from 0 in the order given; null for
  /// [OpenWebUiUserVariablesProblemKind.tooLarge].
  final int? row;

  @override
  String toString() => 'OpenWebUiUserVariablesProblem(${kind.name}, $row)';
}

/// The longest value Open WebUI keeps, in characters
/// (`MAX_VARIABLE_VALUE_LENGTH`).
const int openWebUiUserVariableMaxValueLength = 20000;

/// The largest set Open WebUI keeps, measured as its JSON in characters
/// (`MAX_VARIABLES_JSON_LENGTH`).
const int openWebUiUserVariablesMaxJsonLength = 100000;

final RegExp _name = RegExp(r'^[a-z][a-z0-9_]*$');

/// The variables [rows] save, as Open WebUI's Settings › Account sends them
/// (`getVariablesPayload`) and its server keeps them
/// (`validate_user_variables`): each name trimmed, a row with neither a
/// name nor a value left out, names lowercase snake case and unique, each
/// value at most [openWebUiUserVariableMaxValueLength] characters (with
/// CRLF counted as one) and the whole set at most
/// [openWebUiUserVariablesMaxJsonLength].
///
/// Throws [OpenWebUiUserVariablesProblem] for the first row at fault, so
/// nothing is sent that the server would refuse.
Map<String, String> openWebUiUserVariablesPayload(
  List<OpenWebUiUserVariable> rows,
) {
  final variables = <String, String>{};
  for (final (index, row) in rows.indexed) {
    final name = row.name.trim();
    if (name.isEmpty && row.value.isEmpty) continue;
    if (!_name.hasMatch(name)) {
      throw OpenWebUiUserVariablesProblem(
        OpenWebUiUserVariablesProblemKind.name,
        row: index,
      );
    }
    if (variables.containsKey(name)) {
      throw OpenWebUiUserVariablesProblem(
        OpenWebUiUserVariablesProblemKind.duplicate,
        row: index,
      );
    }
    if (row.value.replaceAll('\r\n', '\n').runes.length >
        openWebUiUserVariableMaxValueLength) {
      throw OpenWebUiUserVariablesProblem(
        OpenWebUiUserVariablesProblemKind.tooLong,
        row: index,
      );
    }
    variables[name] = row.value;
  }
  if (_serverJsonLength(variables) > openWebUiUserVariablesMaxJsonLength) {
    throw const OpenWebUiUserVariablesProblem(
      OpenWebUiUserVariablesProblemKind.tooLarge,
    );
  }
  return variables;
}

/// The length the server measures: Python's `json.dumps(variables,
/// ensure_ascii=False)` in code points, whose `", "` and `": "` separators
/// add one space each to the compact form. A server running orjson
/// measures the compact form, which is never longer.
int _serverJsonLength(Map<String, String> variables) {
  if (variables.isEmpty) return 2;
  return jsonEncode(variables).runes.length + 2 * variables.length - 1;
}
