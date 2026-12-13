import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';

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
  Set<String> reserved = DirectConnectionProfile.reservedHeaderNames,
}) {
  if (name.isEmpty) {
    return const DirectHeaderValidationError(
      DirectHeaderValidationIssue.nameRequired,
    );
  }
  if (!DirectConnectionProfile.isValidCustomHeaderName(name)) {
    return const DirectHeaderValidationError(
      DirectHeaderValidationIssue.invalidName,
    );
  }
  if (reserved.contains(name.toLowerCase())) {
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
  if (!DirectConnectionProfile.isValidCustomHeaderValue(value)) {
    return const DirectHeaderValidationError(
      DirectHeaderValidationIssue.invalidValue,
    );
  }
  return null;
}
