/// Which operation a pick or a web page read was asked for: a generation
/// that moves on every change of the chat shown or of its model, and on
/// New Chat. A result is taken only in the generation that asked, so one
/// that comes back after the person went to another chat and back, or
/// switched model and back, is not: the tray it was meant for is gone.
final class AttachGenerations {
  int _generation = 0;
  String? _chat;
  String? _model;

  /// The generation a picker or a page read is asked in.
  int get current => _generation;

  /// The chat and model shown now; a change moves the generation on.
  void observe({required String? chat, required String? model}) {
    if (chat == _chat && model == _model) return;
    _chat = chat;
    _model = model;
    _generation++;
  }

  /// A new chat starts, which may keep the same (empty) chat and model.
  void newChat() => _generation++;

  /// What a result was asked for has changed in a way no chat or model
  /// shows (the account, its session).
  void moveOn() => _generation++;

  /// Whether a result asked for in [generation] may be taken now.
  bool holds(int generation) => generation == _generation;
}

/// What each picker a native page opened was asked for, by the token it
/// was opened with, until its result arrives. A picker's pick may finish
/// loading after another picker has opened, so each keeps its own owner;
/// whether that owner still shows is the caller's check
/// ([AttachGenerations]).
final class PickerOwners<T> {
  /// How many pickers closed without a result (cancelled) are remembered.
  static const kept = 8;

  int _tokens = 0;
  final Map<int, T> _open = <int, T>{};

  /// Opens a picker for [owner]; its result comes back with the token.
  int open(T owner) {
    final token = ++_tokens;
    _open[token] = owner;
    _open.removeWhere((open, _) => open <= token - kept);
    return token;
  }

  /// What the picker [token] was opened for; null when it is not known.
  T? owner(int token) => _open[token];

  /// The picker [token]'s result has arrived: it is not known any more.
  void settle(int token) => _open.remove(token);
}

/// What a native page's paste is taken for. The page is told a generation
/// with each draw ([issue]) and sends it back with what was pasted; [owner]
/// is the owner that generation was issued with, as a picker's token keeps
/// the owner it opened with ([PickerOwners]). An issued owner that no
/// longer [issue]'s `holds` (another account or session, with the same chat
/// and model) moves the generation on, so a paste made before is taken for
/// none.
final class PasteOwners<T extends Object> {
  ({int generation, T owner})? _issued;

  /// The generation to tell the page now, with [generations] already told
  /// the chat and model shown: the last one issued while it and its owner
  /// still hold, else a new one for the owner [capture] names.
  int issue(
    AttachGenerations generations, {
    required T Function() capture,
    required bool Function(T owner) holds,
  }) {
    final issued = _issued;
    if (issued != null && generations.holds(issued.generation)) {
      if (holds(issued.owner)) return issued.generation;
      generations.moveOn();
    }
    final owner = capture();
    final generation = generations.current;
    _issued = (generation: generation, owner: owner);
    return generation;
  }

  /// The owner [generation] was issued with; null once another has been.
  T? owner(int generation) {
    final issued = _issued;
    return issued != null && issued.generation == generation
        ? issued.owner
        : null;
  }
}
