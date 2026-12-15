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
