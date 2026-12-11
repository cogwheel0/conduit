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
