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
