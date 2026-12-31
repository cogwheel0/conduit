part of 'chat_page_compare_test.dart';

/// A context tray holding one note, as `#` attaches it.
class _PondNote extends ContextAttachmentsNotifier {
  @override
  List<ChatContextAttachment> build() => const [
    ChatContextAttachment(
      id: 'note-pond',
      type: ChatContextAttachmentType.note,
      displayName: 'Pond survey',
    ),
  ];
}

/// What makes a message that waits another's.
final _changesWhileASendWaits = <String, void Function(ProviderContainer)>{
  'another account signs in': (container) =>
      container.read(_signIn.notifier).another(),
  'New Chat is pressed': (container) => startNewChat(
    container,
    modelForNewConversation: const Model(id: 'alpha', name: 'Alpha'),
  ),
  'a page is attached': _attachPage,
};

void _attachPage(ProviderContainer container) => container
    .read(contextAttachmentsProvider.notifier)
    .addWeb(displayName: 'Tides', content: 'Ebb at six.', url: '');

/// The notice [text], where a screen reader says it.
Finder _saidAloud(String text) => find.ancestor(
  of: find.text(text),
  matching: find.byWidgetPredicate(
    (widget) => widget is Semantics && widget.properties.liveRegion == true,
  ),
);

/// The top of what stands over the message box, which moves the list as it does.
double _composerTop(WidgetTester tester) =>
    tester.getTopLeft(find.byType(OpenWebUiTaskList)).dy;
