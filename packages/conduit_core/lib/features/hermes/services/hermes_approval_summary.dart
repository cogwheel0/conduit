part of 'hermes_run_transport.dart';

/// [raw], a question or a prompt, as a card shows it: on one line but for its
/// first blank line, and cut to 512 characters. Null when nothing is left.
String? _sanitizeHermesDecisionText(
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
  final split = raw.indexOf('\n\n');
  if (split < 0) return sanitize(raw, kMaxHermesDecisionCharacters);
  final head =
      sanitize(raw.substring(0, split), kMaxHermesDecisionCharacters) ??
      '[REDACTED]';
  final room = kMaxHermesDecisionCharacters - head.runes.length - 2;
  final tail = room <= 0 ? null : sanitize(raw.substring(split + 2), room);
  return tail == null ? head : '$head\n\n$tail';
}

/// [raw], what an approval says or asks to run, as its card shows it: line for
/// line, as a comment ends with its line. Null where it says nothing; what only
/// holds a secret leaves a marker.
HermesApprovalText? _sanitizeHermesApprovalText(
  String raw, {
  required Iterable<String> sensitiveValues,
  int maxCharacters = kMaxHermesApprovalSummaryCharacters,
}) {
  if (raw.trim().isEmpty) return null;
  final redacted = redactSecretsAndCredentialLabels(
    raw,
    sensitiveValues: sensitiveValues,
    passes: hermesCommandCredentials,
  );
  final shown = hermesApprovalVisible(
    (redacted ?? '[REDACTED]').replaceAll('\r\n', '\n'),
    keepLines: true,
  ).trim();
  return hermesApprovalCut(shown, maxCharacters);
}

/// A command approval's text for its card, the same live and saved: the whole
/// [command], redacted, under what Hermes says of it ([said]) where that is
/// something else. Null when neither is left.
///
/// The API server sends both, and its reason alone (`recursive delete`) would
/// have somebody allow a command they never saw. What [said] has of it is cut
/// first.
HermesApprovalText? hermesCommandApprovalText(
  String? said, {
  Object? command,
  required Iterable<String> sensitiveValues,
}) {
  final asks = command is String && command.trim() != said?.trim()
      ? command
      : '';
  final reason = hermesApprovalReason(
    said,
    command: asks,
    sensitiveValues: sensitiveValues,
  );
  final asked = _sanitizeHermesApprovalText(
    asks.trim().isEmpty ? said ?? '' : asks,
    sensitiveValues: sensitiveValues,
    maxCharacters:
        kMaxHermesApprovalSummaryCharacters -
        (reason == null ? 0 : reason.text.runes.length + 2),
  );
  return reason == null || asked == null
      ? asked
      : (
          text: '${reason.text}\n\n${asked.text}',
          hidden: reason.hidden + asked.hidden,
        );
}

/// What Hermes [said] of a [command] it sent apart, for its card. Null where
/// what it said is all there is.
HermesApprovalText? hermesApprovalReason(
  String? said, {
  required Object? command,
  required Iterable<String> sensitiveValues,
}) => command is! String ||
            command.trim().isEmpty ||
            said?.trim() == command.trim()
    ? null
    : _sanitizeHermesApprovalText(
        said ?? '',
        sensitiveValues: sensitiveValues,
        maxCharacters: kMaxHermesApprovalNameCharacters,
      );

/// The longest risk a folder or site approval shows, a sentence or two of
/// Hermes's.
const int kMaxHermesApprovalRiskCharacters = 1024;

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
///   it is the host; a label ending in ` (<host>)` once redacted drops that
///   host;
/// - the command, if any, through the command approval's sanitizer (each
///   credential and connection secret redacted, line for line);
/// - Hermes's one-line risk, through the same sanitizer, cut to
///   [kMaxHermesApprovalRiskCharacters];
/// each its own paragraph. Together they are at most
/// [kMaxHermesApprovalSummaryCharacters]: the command gives way.
HermesApprovalText? hermesSandboxApprovalText(
  Map<Object?, Object?> payload, {
  required Iterable<String> sensitiveValues,
}) {
  final target = hermesApprovalTarget(payload);
  if (target == null) return null;
  final host = target.subject;
  final label = switch (payload['label']) {
    final String label
        when target.kind == 'network' &&
            label.trim().isNotEmpty &&
            label.trim() != host.trim() =>
      hermesApprovalSubject(
        label,
        sensitiveValues: sensitiveValues,
        maxCharacters: kMaxHermesApprovalLabelCharacters,
        dropSuffix: ' ($host)',
      ),
    _ => (text: '', hidden: 0),
  };
  final subject = hermesApprovalSubject(host, sensitiveValues: sensitiveValues);
  final name = [subject.text, if (label.text.isNotEmpty) '(${label.text})'].join(' ');
  HermesApprovalText? prose(Object? value, int limit) {
    if (value is! String || value.trim().isEmpty) return null;
    return _sanitizeHermesApprovalText(
      value,
      sensitiveValues: sensitiveValues,
      maxCharacters: limit,
    );
  }

  final risk = prose(payload['risk'], kMaxHermesApprovalRiskCharacters);
  final command = prose(
    payload['command'],
    kMaxHermesApprovalSummaryCharacters -
        name.runes.length -
        (risk?.text.runes.length ?? 0) -
        4,
  );
  return (
    text: [name, ?command?.text, ?risk?.text].join('\n\n'),
    hidden:
        subject.hidden +
        label.hidden +
        (command?.hidden ?? 0) +
        (risk?.hidden ?? 0),
  );
}

/// A clarify payload's questions, stored as [HermesClarifyQuestion.toJson]
/// with sensitive values redacted from what the card shows.
List<Map<String, Object?>> _safeHermesClarifyQuestions(
  Map<String, dynamic> raw, {
  required Iterable<String> sensitiveValues,
}) {
  String? safe(String? text) => text == null
      ? null
      : _sanitizeHermesDecisionText(text, sensitiveValues: sensitiveValues);
  // Redacted whole before the form is parsed: the parser shortens long
  // text, and a secret cut in two could no longer be matched.
  Object? whole(Object? text) => text is String ? safe(text) : text;
  final questions = raw['questions'];
  final answers = raw['answers'];
  final redacted = <Object?, Object?>{
    ...raw,
    'question': whole(raw['question']),
    'prompt': whole(raw['prompt']),
    if (questions is List)
      'questions': [
        for (final question in questions.take(kMaxHermesClarifyQuestions))
          question is Map
              ? {...question, 'question': whole(question['question'])}
              : question,
      ],
    if (answers is Map)
      'answers': {
        for (final MapEntry(:key, :value) in answers.entries.take(
          kMaxHermesClarifyQuestions * 4,
        ))
          key: whole(value),
      },
  };
  return [
    for (final question in hermesClarifyQuestionsFromPayload(redacted))
      if (safe(question.text) case final String text)
        HermesClarifyQuestion(
          id: question.id,
          text: text,
          // An answer is sent as the choice reads: one the card would cut,
          // fold or redact is left out rather than sent altered.
          choices: [
            for (final choice in question.choices)
              if (safe(choice) == choice) choice,
          ],
          multiSelect: question.multiSelect,
          locked: question.locked,
          lockedAnswer: safe(question.lockedAnswer),
        ).toJson(),
  ];
}
