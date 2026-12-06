/// A Hermes side task's kind.
enum HermesSideTaskKind {
  /// `/btw`: a side question answered from a snapshot of the chat.
  btw,

  /// `/bg`: a run in a separate background session.
  background,
}

/// A side question or background run asked from a Desktop Gateway chat.
/// Hermes answers it with one event (`btw.complete`, `background.complete`)
/// and keeps it nowhere, so the client holds it until it is dismissed.
final class HermesSideTask {
  const HermesSideTask({
    required this.id,
    required this.kind,
    required this.prompt,
    this.text,
    this.failed = false,
  });

  /// Hermes' task id (`btw_…`, `bg_…`).
  final String id;
  final HermesSideTaskKind kind;
  final String prompt;

  /// The answer; null until it comes.
  final String? text;

  /// Hermes answered with an error (`error: …`), which [text] holds.
  final bool failed;

  bool get running => text == null;

  HermesSideTask answered(String text) => HermesSideTask(
    id: id,
    kind: kind,
    prompt: prompt,
    text: text,
    failed: text.startsWith('error: '),
  );

  @override
  bool operator ==(Object other) =>
      other is HermesSideTask &&
      other.id == id &&
      other.kind == kind &&
      other.prompt == prompt &&
      other.text == text &&
      other.failed == failed;

  @override
  int get hashCode => Object.hash(id, kind, prompt, text, failed);

  @override
  String toString() =>
      'HermesSideTask($id, ${kind.name}, ${running ? 'running' : 'done'})';
}

/// When a Desktop Gateway's agent asks before running something.
enum HermesApprovalMode {
  /// Asks before every action that needs an approval.
  manual,

  /// Judges each action and asks only when needed.
  smart,

  /// Never asks.
  off,
}

/// One completion a Desktop Gateway offers (`complete.slash`,
/// `complete.path`).
final class HermesCompletion {
  const HermesCompletion({
    required this.text,
    required this.display,
    this.meta = '',
  });

  final String text;
  final String display;
  final String meta;

  @override
  bool operator ==(Object other) =>
      other is HermesCompletion &&
      other.text == text &&
      other.display == display &&
      other.meta == meta;

  @override
  int get hashCode => Object.hash(text, display, meta);

  @override
  String toString() => 'HermesCompletion($text)';
}

/// A Desktop Gateway's completions, and for `complete.slash` where in the
/// typed text they go.
typedef HermesCompletions = ({List<HermesCompletion> items, int? replaceFrom});
