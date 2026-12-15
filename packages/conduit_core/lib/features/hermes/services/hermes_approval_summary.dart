part of 'hermes_run_transport.dart';

String? _sanitizeHermesApprovalSummary(
  String raw, {
  required Iterable<String> sensitiveValues,
}) {
  String? sanitize(String text, int maxCharacters) {
    final safe = sanitizeHermesProviderErrorMessage(
      text,
      sensitiveValues: sensitiveValues,
      maxCharacters: maxCharacters,
    );
    return safe == 'Hermes run failed.' || safe == '[REDACTED]' ? null : safe;
  }

  // Credentials go first, across the whole text: a label and its value
  // can sit on either side of the blank line split below, which stays.
  raw = redactCredentialLabels(raw, keepParagraphs: true);
  // Sanitizing folds whitespace: the opening paragraph (where Hermes states
  // a price) stays apart from the tool's input after it, which must never
  // read as a price.
  final split = raw.indexOf('\n\n');
  if (split < 0) return sanitize(raw, kMaxHermesApprovalSummaryCharacters);
  final head =
      sanitize(raw.substring(0, split), kMaxHermesApprovalSummaryCharacters) ??
      '[REDACTED]';
  final room = kMaxHermesApprovalSummaryCharacters - head.runes.length - 2;
  final tail = room <= 0 ? null : sanitize(raw.substring(split + 2), room);
  return tail == null ? head : '$head\n\n$tail';
}

/// The longest folder or site approval text, live and saved (the pending
/// store keeps a prompt of up to 512 characters).
const int kMaxHermesSandboxApprovalCharacters = 512;

/// A folder or site approval's text for its card (null for a command
/// approval), the same live and saved, final: nothing may fold it later.
///
/// The contract's `kind` selects the card (`server_requests.py`: "absent
/// means command"), as Hermes Desktop's card does, so a request with a
/// folder or site is a folder or site approval even when it also carries a
/// command. That command is shown too, never dropped and never as sent:
/// - the name, by [hermesApprovalSubjectText];
/// - the command, if any, through the command approval's sanitizer (each
///   credential label and connection secret redacted, whitespace folded),
///   cut to 120 characters;
/// - Hermes's one-line risk, through the same sanitizer, cut to 140;
/// each its own paragraph, the whole cut last to
/// [kMaxHermesSandboxApprovalCharacters].
String? hermesSandboxApprovalSummary(
  Map<Object?, Object?> payload, {
  required Iterable<String> sensitiveValues,
}) {
  final target = hermesApprovalTarget(payload);
  if (target == null) return null;
  final label = payload['label'];
  final name =
      target.kind == 'network' && label is String && label.trim().isNotEmpty
      ? label
      : target.subject;
  String? prose(Object? value, int limit) {
    if (value is! String || value.trim().isEmpty) return null;
    final safe = _sanitizeHermesApprovalSummary(
      value,
      sensitiveValues: sensitiveValues,
    );
    return hermesApprovalBound(safe ?? '[REDACTED]', limit);
  }

  return hermesApprovalBound(
    [
      hermesApprovalSubjectText(name, sensitiveValues: sensitiveValues),
      ?prose(payload['command'], 120),
      ?prose(payload['risk'], 140),
    ].join('\n\n'),
    kMaxHermesSandboxApprovalCharacters,
  );
}
