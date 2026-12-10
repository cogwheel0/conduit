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
