enum UiTextInputType { text, password, select }

final class UiSelectOption {
  const UiSelectOption({required this.value, required this.label});

  final String value;
  final String label;
}

/// How prominent a transient notice is.
enum UiNoticeLevel { info, success, warning, error }

/// Asks the user something, from inside the core.
///
/// Open WebUI can interrupt a stream to ask for a confirmation or a value,
/// and a tool call can need approval before it runs. The logic deciding
/// *when* to ask belongs to the streaming pipeline; rendering a dialog does
/// not — on desktop the question travels to whichever window is in front as
/// a `ui.request` notification and comes back as `ui.respond`.
///
/// Every method has a defined answer when there is nobody to ask, because
/// the stream must not hang: a confirmation with no UI is a decline, and a
/// prompt with no UI is a cancellation.
abstract interface class UiRequestPort {
  /// Returns false when the user declines *or* when no surface is available. A
  /// question of one chat names it ([chatId]), for a host that shows several.
  Future<bool> confirm({
    required String title,
    String message,
    String? confirmLabel,
    String? cancelLabel,
    String? chatId,
  });

  /// Returns the entered value unchanged, or null when cancelled, left empty, or
  /// unanswerable. A question of one chat names it ([chatId]), for a host that
  /// shows several. Once [until] completes nobody waits for the answer: the
  /// question goes.
  Future<String?> promptForText({
    required String title,
    String message,
    String? placeholder,
    String? initialValue,
    UiTextInputType inputType = UiTextInputType.text,
    List<UiSelectOption> options = const [],
    String? confirmLabel,
    String? cancelLabel,
    String? chatId,
    Future<void>? until,
  });

  /// Fire-and-forget notice. Never blocks the stream.
  ///
  /// [whileMeant] marks one the user must not miss: a host that knows that it
  /// can't be seen now holds it back, and drops it if that is false by then.
  /// [foreignWords] says that the words are not the app's, and can be any
  /// length.
  void notify(
    UiNoticeLevel level,
    String message, {
    bool Function()? whileMeant,
    bool foreignWords = false,
  });
}

/// Declines everything and drops notices.
///
/// The correct behaviour with no attached UI — a headless daemon, a test.
/// Declining rather than approving matters: this is the path a tool-approval
/// request takes when nobody is watching.
class NullUiRequestPort implements UiRequestPort {
  const NullUiRequestPort();

  @override
  Future<bool> confirm({
    required String title,
    String message = '',
    String? confirmLabel,
    String? cancelLabel,
    String? chatId,
  }) async => false;

  @override
  Future<String?> promptForText({
    required String title,
    String message = '',
    String? placeholder,
    String? initialValue,
    UiTextInputType inputType = UiTextInputType.text,
    List<UiSelectOption> options = const [],
    String? confirmLabel,
    String? cancelLabel,
    String? chatId,
    Future<void>? until,
  }) async => null;

  @override
  void notify(
    UiNoticeLevel level,
    String message, {
    bool Function()? whileMeant,
    bool foreignWords = false,
  }) {}
}
