import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What the message being sent took out of the message box: files by path, and the
/// very context attachments, since another chat can have the same note.
/// It stays in the trays until the message is stored, and shows in the box again
/// if it is not.
final leavingBoxProvider =
    NotifierProvider<
      LeavingBox,
      ({Set<String> files, Set<ChatContextAttachment> context})
    >(
      LeavingBox.new,
    );

final class LeavingBox
    extends
        Notifier<({Set<String> files, Set<ChatContextAttachment> context})> {
  static const _none = (files: <String>{}, context: <ChatContextAttachment>{});

  @override
  ({Set<String> files, Set<ChatContextAttachment> context}) build() => _none;

  void leaves(Iterable<FileUploadState> files) => state = (
    files: {for (final file in files) file.file.path},
    context: Set.identity()..addAll(ref.read(contextAttachmentsProvider)),
  );

  void over() => state = _none;
}

/// The files the message box shows.
final boxFilesProvider = Provider<List<FileUploadState>>((ref) {
  final files = ref.watch(attachedFilesProvider);
  final leaving = ref.watch(leavingBoxProvider).files;
  return leaving.isEmpty
      ? files
      : [
          for (final file in files)
            if (!leaving.contains(file.file.path)) file,
        ];
});

/// The pages, notes and knowledge it shows.
final boxContextProvider = Provider<List<ChatContextAttachment>>((ref) {
  final attachments = ref.watch(contextAttachmentsProvider);
  final leaving = ref.watch(leavingBoxProvider).context;
  return leaving.isEmpty
      ? attachments
      : [
          for (final attachment in attachments)
            if (!leaving.contains(attachment)) attachment,
        ];
});
