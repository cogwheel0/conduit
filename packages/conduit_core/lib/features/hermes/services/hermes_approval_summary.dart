part of 'hermes_run_transport.dart';

/// [raw] as a card shows it, cut to [maxCharacters]. Null when nothing is left.
String? _sanitizeHermesDecisionText(
  String raw, {
  required Iterable<String> sensitiveValues,
  int maxCharacters = kMaxHermesDecisionCharacters,
}) => _sanitizeHermesApprovalText(
  raw,
  sensitiveValues: sensitiveValues,
  maxCharacters: maxCharacters,
)?.text;

HermesApprovalText? _sanitizeHermesApprovalText(
  String raw, {
  required Iterable<String> sensitiveValues,
  int maxCharacters = kMaxHermesApprovalSummaryCharacters,
}) {
  // Folds and bounds what is already redacted: no secret is matched again
  // (one could match inside a marker), and the cut is the marked one.
  HermesApprovalText? sanitize(String text, int maxCharacters) {
    // Its label pass may match again beside a marker, which makes the text
    // longer (under three times): the only cut is the marked one below.
    final safe = sanitizeHermesProviderErrorMessage(
      text,
      maxCharacters: 3 * text.runes.length + 1,
    );
    return safe == 'Hermes run failed.' || safe == '[REDACTED]'
        ? null
        : hermesApprovalCut(safe, maxCharacters);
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
  if (split < 0) return sanitize(raw, maxCharacters);
  final head =
      sanitize(raw.substring(0, split), maxCharacters) ??
      (text: '[REDACTED]', hidden: 0);
  final room = maxCharacters - head.text.runes.length - 2;
  final rest = raw.substring(split + 2);
  final tail = sanitize(rest, room > 0 ? room : 3 * rest.runes.length + 1);
  if (tail == null) return head;
  return room > 0
      ? (
          text: '${head.text}\n\n${tail.text}',
          hidden: head.hidden + tail.hidden,
        )
      : (text: head.text, hidden: head.hidden + tail.text.runes.length);
}

/// A command approval's text for its card, the same live and saved: the whole
/// [command], redacted, under what Hermes says of it ([said]) where that is
/// something else. Null when neither is left.
///
/// The API server sends both, and its reason alone (`recursive delete`) would
/// have somebody allow a command they never saw. What [said] has of it is cut
/// first. A price the command states is taken out of it: the card has it apart.
HermesApprovalText? hermesCommandApprovalText(
  String? said, {
  Object? command,
  required Iterable<String> sensitiveValues,
}) {
  HermesApprovalText? read(Object? text, int maxCharacters) =>
      text is String && text.trim().isNotEmpty
      ? _sanitizeHermesApprovalText(
          text,
          sensitiveValues: sensitiveValues,
          maxCharacters: maxCharacters,
        )
      : null;
  if (command is! String ||
      command.trim().isEmpty ||
      command.trim() == said?.trim()) {
    return read(said, kMaxHermesApprovalSummaryCharacters);
  }
  final reason = read(said, kMaxHermesApprovalNameCharacters);
  if (reason == null) return read(command, kMaxHermesApprovalSummaryCharacters);
  final asked = read(
    command,
    kMaxHermesApprovalSummaryCharacters - reason.text.runes.length - 2,
  );
  if (asked == null) return reason;
  final shown = parseHermesApprovalCost([asked.text])?.remainder ?? asked.text;
  return (
    text: shown.isEmpty ? reason.text : '${reason.text}\n\n$shown',
    hidden: reason.hidden + asked.hidden,
  );
}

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
///   credential label and connection secret redacted, whitespace folded);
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
      hermesApprovalSubjectText(
        label,
        sensitiveValues: sensitiveValues,
        maxCharacters: kMaxHermesApprovalLabelCharacters,
        dropSuffix: ' ($host)',
      ),
    _ => '',
  };
  final subject = hermesApprovalSubject(host, sensitiveValues: sensitiveValues);
  final name = [subject.text, if (label.isNotEmpty) '($label)'].join(' ');
  HermesApprovalText? prose(Object? value, int limit) {
    if (value is! String || value.trim().isEmpty) return null;
    return _sanitizeHermesApprovalText(
          value,
          sensitiveValues: sensitiveValues,
          maxCharacters: limit,
        ) ??
        (text: '[REDACTED]', hidden: 0);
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
    hidden: subject.hidden + (command?.hidden ?? 0) + (risk?.hidden ?? 0),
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
