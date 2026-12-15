part of 'hermes_run_transport.dart';

String? _sanitizeHermesApprovalSummary(
  String raw, {
  required Iterable<String> sensitiveValues,
}) {
  // Folds and bounds what is already redacted: no secret is matched again
  // (one could match inside a marker), and the cut is the marked one.
  String? sanitize(String text, int maxCharacters) {
    // Its label pass may match again beside a marker, which makes the text
    // longer (under three times): the only cut is the marked one below.
    final safe = sanitizeHermesProviderErrorMessage(
      text,
      maxCharacters: 3 * text.runes.length + 1,
    );
    return safe == 'Hermes run failed.' || safe == '[REDACTED]'
        ? null
        : hermesApprovalBound(safe, maxCharacters);
  }

  // Configured secrets and credential labels, both found on the raw text
  // and replaced as one: neither the split below, a label's value (which
  // ends at a comma) nor a secret starting inside a quoted value parts the
  // other. A label and its value can sit on either side of that split,
  // which stays.
  final redacted = redactSecretsAndCredentialLabels(
    raw,
    sensitiveValues: sensitiveValues,
    keepParagraphs: true,
  );
  if (redacted == null) return null;
  raw = redacted;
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

/// The longest site label an approval shows after its host.
const int kMaxHermesApprovalLabelCharacters = 120;

/// A folder or site approval's text for its card (null for a command
/// approval), the same live and saved, final: nothing may fold it later.
///
/// The contract's `kind` selects the card (`server_requests.py`: "absent
/// means command"), as Hermes Desktop's card does, so a request with a
/// folder or site is a folder or site approval even when it also carries a
/// command. That command is shown too, never dropped and never as sent:
/// - the name, by [hermesApprovalSubjectText]: a folder's path, or a site's
///   host (what gets the access) with the sandbox's label after it in
///   parentheses, cut first to [kMaxHermesApprovalLabelCharacters], unless
///   it is the host; a label ending in ` (<host>)` drops that host;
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
  final host = target.subject;
  final label = switch (payload['label']) {
    final String label when target.kind == 'network' =>
      label.endsWith(' ($host)')
          ? label.substring(0, label.length - host.length - 3)
          : label,
    _ => null,
  };
  String shown(String text, int limit) => hermesApprovalSubjectText(
    text,
    sensitiveValues: sensitiveValues,
    maxCharacters: limit,
  );
  final name = [
    shown(host, kMaxHermesApprovalNameCharacters),
    if (label != null && label.trim().isNotEmpty && label.trim() != host.trim())
      '(${shown(label, kMaxHermesApprovalLabelCharacters)})',
  ].join(' ');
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
      name,
      ?prose(payload['command'], 120),
      ?prose(payload['risk'], 140),
    ].join('\n\n'),
    kMaxHermesSandboxApprovalCharacters,
  );
}
