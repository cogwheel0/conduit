const Set<String> directReservedHeaderNames = {
  'authorization',
  'host',
  'content-length',
};

/// Mirrors the field-name validation performed by `dart:io`.
bool isValidDirectHeaderName(String value) =>
    RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$").hasMatch(value);

/// Mirrors the field-value validation performed by `dart:io`: printable
/// ASCII, including spaces, plus horizontal tabs.
bool isValidDirectHeaderValue(String value) {
  for (final codeUnit in value.codeUnits) {
    if (codeUnit != 0x09 && (codeUnit < 0x20 || codeUnit >= 0x7f)) {
      return false;
    }
  }
  return true;
}

bool directHeaderConflictsWithAuth(String name, {required bool apiKeyHeader}) =>
    apiKeyHeader && name.toLowerCase() == 'api-key';

enum DirectHeaderValidationIssue {
  nameRequired,
  invalidName,
  reservedName,
  duplicateName,
  invalidValue,
}

final class DirectHeaderValidationError {
  const DirectHeaderValidationError(this.issue, {this.headerName});

  final DirectHeaderValidationIssue issue;
  final String? headerName;
}

/// What is wrong with a header [name] carrying [value] beside the headers
/// named [existing], or null when it can be added. Provider and MCP server
/// headers are checked alike, each against its own [reserved] names.
DirectHeaderValidationError? validateDirectCustomHeader(
  Iterable<String> existing, {
  required String name,
  required String value,
  Set<String> reserved = directReservedHeaderNames,
  bool apiKeyHeader = false,
}) {
  if (name.isEmpty) {
    return const DirectHeaderValidationError(
      DirectHeaderValidationIssue.nameRequired,
    );
  }
  if (!isValidDirectHeaderName(name)) {
    return const DirectHeaderValidationError(
      DirectHeaderValidationIssue.invalidName,
    );
  }
  if (reserved.contains(name.toLowerCase()) ||
      directHeaderConflictsWithAuth(name, apiKeyHeader: apiKeyHeader)) {
    return DirectHeaderValidationError(
      DirectHeaderValidationIssue.reservedName,
      headerName: name,
    );
  }
  if (existing.any((other) => other.toLowerCase() == name.toLowerCase())) {
    return DirectHeaderValidationError(
      DirectHeaderValidationIssue.duplicateName,
      headerName: name,
    );
  }
  if (!isValidDirectHeaderValue(value)) {
    return const DirectHeaderValidationError(
      DirectHeaderValidationIssue.invalidValue,
    );
  }
  return null;
}
