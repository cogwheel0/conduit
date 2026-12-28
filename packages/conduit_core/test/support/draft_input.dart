import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';

/// A message box's input, which holds a draft as it is stored.
final class DraftInput implements ComposerDraftInput {
  String text = '';
  final _listeners = <void Function()>[];

  @override
  String snapshotDraft() => text;

  @override
  bool restoreDraft(String snapshot) {
    replacePlainText(snapshot);
    return true;
  }

  @override
  void replacePlainText(String words) {
    text = words;
    for (final listener in [..._listeners]) {
      listener();
    }
  }

  @override
  void addListener(void Function() listener) => _listeners.add(listener);

  @override
  void removeListener(void Function() listener) => _listeners.remove(listener);
}
