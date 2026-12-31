import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef LeavingItems = ({
  Set<String> files,
  Set<FileUploadState> remote,
  Set<ChatContextAttachment> context,
});

/// What each message being sent took out of the message box: files by path, which
/// each has of its own while it uploads; and the very server files and context
/// attachments, since another chat can have the same one.
/// It stays in the trays until the message is stored, and shows in the box again
/// if it is not.
final leavingBoxProvider = NotifierProvider<LeavingBox, List<LeavingItems>>(
  LeavingBox.new,
);

final class LeavingBox extends Notifier<List<LeavingItems>> {
  @override
  List<LeavingItems> build() => const [];

  /// A send takes [files] and the context there is; the answer ends that.
  void Function() leaves(Iterable<FileUploadState> files) {
    final items = (
      files: {
        for (final file in files)
          if (!file.isRemote) file.file.path,
      },
      remote: Set<FileUploadState>.identity()
        ..addAll(files.where((file) => file.isRemote)),
      context: Set<ChatContextAttachment>.identity()
        ..addAll(ref.read(contextAttachmentsProvider)),
    );
    state = [...state, items];
    return () => state = [
      for (final other in state)
        if (!identical(other.files, items.files)) other,
    ];
  }
}

/// The files the message box shows.
final boxFilesProvider = Provider<List<FileUploadState>>((ref) {
  final files = ref.watch(attachedFilesProvider);
  final leaving = ref.watch(leavingBoxProvider);
  return leaving.isEmpty
      ? files
      : [
          for (final file in files)
            if (!leaving.any(
              (sent) =>
                  sent.files.contains(file.file.path) ||
                  sent.remote.contains(file),
            ))
              file,
        ];
});

/// The pages, notes and knowledge it shows.
final boxContextProvider = Provider<List<ChatContextAttachment>>((ref) {
  final attachments = ref.watch(contextAttachmentsProvider);
  final leaving = ref.watch(leavingBoxProvider);
  return leaving.isEmpty
      ? attachments
      : [
          for (final attachment in attachments)
            if (!leaving.any((sent) => sent.context.contains(attachment)))
              attachment,
        ];
});
