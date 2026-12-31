import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef LeavingItems = ({
  Set<String> files,
  Set<FileUploadState> remote,
  Set<ChatContextAttachment> context,
});

/// What the message being sent took out of the message box: files by path, which
/// each has of its own while it uploads; and the very server files and context
/// attachments, since another chat can have the same one.
/// It stays in the trays until the message is stored, and shows in the box again
/// if it is not.
final leavingBoxProvider = NotifierProvider<LeavingBox, LeavingItems>(
  LeavingBox.new,
);

final class LeavingBox extends Notifier<LeavingItems> {
  static const _none = (
    files: <String>{},
    remote: <FileUploadState>{},
    context: <ChatContextAttachment>{},
  );

  @override
  LeavingItems build() => _none;

  void leaves(Iterable<FileUploadState> files) => state = (
    files: {
      for (final file in files)
        if (!file.isRemote) file.file.path,
    },
    remote: Set.identity()..addAll(files.where((file) => file.isRemote)),
    context: Set.identity()..addAll(ref.read(contextAttachmentsProvider)),
  );

  void over() => state = _none;
}

/// The files the message box shows.
final boxFilesProvider = Provider<List<FileUploadState>>((ref) {
  final files = ref.watch(attachedFilesProvider);
  final leaving = ref.watch(leavingBoxProvider);
  return leaving.files.isEmpty && leaving.remote.isEmpty
      ? files
      : [
          for (final file in files)
            if (!leaving.files.contains(file.file.path) &&
                !leaving.remote.contains(file))
              file,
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
