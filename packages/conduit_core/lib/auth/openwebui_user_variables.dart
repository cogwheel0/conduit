import 'dart:convert';
import 'dart:math';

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

/// The length the server measures (`JSONCodec.dumps(variables,
/// ensure_ascii=False)`, in code points), as the longer of its two codecs,
/// since which one it runs is not known here: orjson (`ENABLE_ORJSON`, on by
/// default) writes the compact form with U+2028, U+2029 and U+0085 escaped
/// as six characters each; the standard library's adds one space after each
/// `:` and `,` and leaves them as they are.
int _serverJsonLength(Map<String, String> variables) {
  final compact = jsonEncode(variables);
  final separators = RegExp('[\u0085\u2028\u2029]').allMatches(compact).length;
  final orjson = compact.runes.length + 5 * separators;
  final spaces = variables.isEmpty ? 0 : 2 * variables.length - 1;
  final standard = compact.runes.length + spaces;
  return max(orjson, standard);
}

/// Whether [rows] save the same set as [saved] would
/// ([openWebUiUserVariablesPayload]): a save that changes nothing is not
/// sent, so it never puts back an older set over a newer one. Throws as
/// that rule does for a row at fault in [rows]; [saved] is what the server
/// sent, so it is taken as it is.
bool openWebUiUserVariablesUnchanged(
  List<OpenWebUiUserVariable> rows,
  List<OpenWebUiUserVariable> saved,
) {
  final payload = openWebUiUserVariablesPayload(rows).entries.toList();
  final before = [
    for (final row in saved)
      if (!(row.name.trim().isEmpty && row.value.isEmpty))
        MapEntry(row.name.trim(), row.value),
  ];
  if (payload.length != before.length) return false;
  // The server keeps CRLF as LF.
  String kept(String value) => value.replaceAll('\r\n', '\n');
  for (var i = 0; i < payload.length; i++) {
    if (payload[i].key != before[i].key ||
        kept(payload[i].value) != kept(before[i].value)) {
      return false;
    }
  }
  return true;
}
