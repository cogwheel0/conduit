part of 'chat_providers.dart';

// Prefilled input text (e.g., when sharing text from other apps)
@Riverpod(keepAlive: true)
class PrefilledInputText extends _$PrefilledInputText {
  @override
  String? build() => null;

  /// Whether it goes below what the message box holds of a text put in before.
  bool get below => _below;
  bool _below = false;
  String? _last;

  void set(String? value) {
    _below = false;
    state = value;
  }

  /// Adds [value] below what the message box was given before, whether it has
  /// taken that yet or not.
  void add(String value) {
    final waiting = state;
    // Twice at once is one request.
    if (waiting != null && _last == value) return;
    _last = value;
    if (waiting == null) _below = true;
    state = waiting == null ? value : '$waiting\n\n$value';
  }

  void clear() => state = null;
}

const String chatComposerTextInsertionTargetId = 'chat-composer';

class ComposerTextInsertion {
  const ComposerTextInsertion({
    required this.id,
    required this.targetId,
    required this.text,
    this.onlyIntoEmpty = false,
  });

  final int id;
  final String targetId;
  final String text;

  /// Given back rather than added: the composer takes [text] only while it
  /// holds nothing, so a newer draft is never changed by it.
  final bool onlyIntoEmpty;
}

final composerTextInsertionProvider =
    NotifierProvider<ComposerTextInsertionNotifier, ComposerTextInsertion?>(
      ComposerTextInsertionNotifier.new,
    );

class ComposerTextInsertionNotifier extends Notifier<ComposerTextInsertion?> {
  int _nextId = 0;

  @override
  ComposerTextInsertion? build() => null;

  void insert({
    required String targetId,
    required String text,
    bool onlyIntoEmpty = false,
  }) {
    if (text.trim().isEmpty) {
      return;
    }
    state = ComposerTextInsertion(
      id: ++_nextId,
      targetId: targetId,
      text: text,
      onlyIntoEmpty: onlyIntoEmpty,
    );
  }

  void clear(int id) {
    if (state?.id == id) {
      state = null;
    }
  }

  final _holdsText = <String, bool Function()>{};

  /// The composer shown for [targetId] says whether it holds text, until
  /// [hideComposer] with the same [holdsText] or a newer composer.
  void showComposer(String targetId, bool Function() holdsText) =>
      _holdsText[targetId] = holdsText;

  void hideComposer(String targetId, bool Function() holdsText) {
    if (_holdsText[targetId] == holdsText) _holdsText.remove(targetId);
  }

  /// Whether the composer shown for [targetId] holds text: false when none is.
  bool holdsText(String targetId) => _holdsText[targetId]?.call() ?? false;
}

// Trigger to request focus on the chat input (increment to signal)
@Riverpod(keepAlive: true)
class InputFocusTrigger extends _$InputFocusTrigger {
  @override
  int build() => 0;

  void set(int value) => state = value;

  int increment() {
    final next = state + 1;
    state = next;
    return next;
  }
}

// Whether the chat composer currently has focus
@Riverpod(keepAlive: true)
class ComposerHasFocus extends _$ComposerHasFocus {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}

// Whether the chat composer is allowed to auto-focus.
// When false, the composer will remain unfocused until the user taps it.
@Riverpod(keepAlive: true)
class ComposerAutofocusEnabled extends _$ComposerAutofocusEnabled {
  @override
  bool build() => true;

  void set(bool value) => state = value;
}
