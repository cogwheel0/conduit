/// The composer's attachment tray: what the user picked, and how far each
/// upload has got.
///
/// Picking files is a platform capability and stays in the app
/// (`file_attachment_service.dart`); the state it feeds, which the send
/// pipeline reads, lives here.
library;

import 'dart:io';

import 'package:conduit_core/services/file_refusal.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart'
    show AttachedFor, AttachmentDestination;
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show messageBoxesProvider;
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show UsesModel, chatModelNow;
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show isHermesModel;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';

/// Standard web image formats that LLMs can process directly.
const Set<String> _standardImageFormats = {
  '.jpg',
  '.jpeg',
  '.png',
  '.gif',
  '.webp',
};

/// Formats that should always be converted to JPEG for compatibility.
const Set<String> alwaysConvertImageFormats = {
  '.heic',
  '.heif',
  '.dng',
  '.raw',
  '.cr2',
  '.nef',
  '.arw',
  '.orf',
  '.rw2',
  '.bmp',
};

/// All supported image formats (both standard and those requiring conversion).
const Set<String> allSupportedImageFormats = {
  ..._standardImageFormats,
  ...alwaysConvertImageFormats,
};

/// The largest image the composer attaches, on any backend.
const int kAttachedImageMaxBytes = 20 * 1024 * 1024;

/// Whether an image named [fileName] of [sizeBytes] is re-encoded as JPEG
/// before it is sent: always in a format models cannot read, and when it is
/// a JPEG over 500 KiB. PNG, GIF and WebP go as picked: as JPEG a screenshot's
/// text blurs, often in a larger file, and transparency and animation are
/// lost. A PNG over [kAttachedImageMaxBytes] could not be attached at all, so
/// it is converted too.
bool convertsImageForUpload(String fileName, int sizeBytes) {
  final extension = path.extension(fileName).toLowerCase();
  if (alwaysConvertImageFormats.contains(extension)) return true;
  if (extension == '.png') return sizeBytes > kAttachedImageMaxBytes;
  return (extension == '.jpg' || extension == '.jpeg') &&
      sizeBytes > 500 * 1024;
}

/// Whether an image named [fileName], too large for where it is going, may
/// go as a JPEG of it instead: a PNG or a JPEG, or a format converted anyway.
/// A GIF or a WebP is refused, as a JPEG would lose its animation or its
/// transparency.
bool convertsImageToFit(String fileName) {
  final extension = path.extension(fileName).toLowerCase();
  return extension == '.png' ||
      extension == '.jpg' ||
      extension == '.jpeg' ||
      alwaysConvertImageFormats.contains(extension);
}

/// Whether the JPEG made for [fileName] is sent in place of the original:
/// always for a format models cannot read, otherwise only when it is smaller.
bool keepsConvertedImage(
  String fileName, {
  required int originalBytes,
  required int convertedBytes,
}) =>
    alwaysConvertImageFormats.contains(
      path.extension(fileName).toLowerCase(),
    ) ||
    convertedBytes < originalBytes;

/// Represents a locally selected attachment with a user-facing display name.
class LocalAttachment {
  LocalAttachment({required this.file, required this.displayName});

  final File file;
  final String displayName;

  int get sizeInBytes => file.lengthSync();

  String get extension {
    final fromName = path.extension(displayName);
    if (fromName.isNotEmpty) {
      return fromName.toLowerCase();
    }
    return path.extension(file.path).toLowerCase();
  }

  bool get isImage => allSupportedImageFormats.contains(extension);
}

// File upload state
class FileUploadState {
  final File file;
  final String fileName;
  final int fileSize;
  final double progress;
  final FileUploadStatus status;
  final String? fileId;
  final String? error;

  /// Why it was refused, where the app has words for that; [error] then
  /// holds none for the user.
  final FileRefusal? refusal;
  final bool? isImage;

  /// For images: stores the base64 data URL (e.g., "data:image/png;base64,...")
  /// This matches web client behavior where images are not uploaded to server.
  final String? base64DataUrl;

  /// Where it was going when it was attached; null until its upload has asked,
  /// which then sets it, once.
  AttachedFor? attachedFor;

  FileUploadState({
    required this.file,
    required this.fileName,
    required this.fileSize,
    required this.progress,
    required this.status,
    this.fileId,
    this.error,
    this.refusal,
    this.isImage,
    this.base64DataUrl,
    this.attachedFor,
  });

  /// Whether this one, waiting for another file's upload at its path, takes
  /// [next], that upload's news, for its own: only where both are known to go
  /// to the same place. What becomes of a file elsewhere is not its news.
  bool follows(FileUploadState next) =>
      attachedFor != null && attachedFor == next.attachedFor;

  /// Whether this attachment references a previously uploaded server file.
  bool get isRemote => file.path.startsWith('remote://');
}

enum FileUploadStatus { pending, uploading, completed, failed }

/// What is asked and told of the box without building it.
final draftBoxesProvider = Provider(DraftBoxes.new);

class DraftBoxes {
  DraftBoxes(this._ref);

  final Ref _ref;

  /// Null until something needs it: with nothing in it, it is not built for
  /// what is told here.
  AttachedFilesNotifier? _box;
  final _whenEmpty = <void Function()>{};

  /// The chat about to be opened.
  String? _opening;

  /// Whether a new chat's box holds files, for the temporary switch
  /// (`TemporaryChatEnabled`): the box reads that, and so cannot be watched by
  /// it.
  bool get heldInNewChat {
    final box = _box;
    return box != null && box._shown?.chat == null && box._files.isNotEmpty;
  }

  /// [chat] is about to be opened. Without this word a chat that follows a new
  /// one is the one its send made, and keeps its files.
  void opening(Conversation chat) {
    if (_box != null) _opening = conversationScopedId(chat);
  }

  bool _apart = false;

  /// Runs [send], whose message was not written in the box: the chat that it
  /// makes over New Chat leaves the box's files there, as it leaves the words.
  Future<void> apart(Future<void> Function() send) async {
    _apart = true;
    try {
      await send();
    } finally {
      // A box nobody shows has not taken note of that chat yet.
      if (_box != null && _ref.mounted) _ref.read(attachedFilesProvider);
      _apart = false;
    }
  }

  /// The chat [from] goes on as [to] (scoped ids), whether or not it is the one
  /// shown.
  void moved(String from, String to) => _box?._moved(from, to);

  /// The chat [scopedId] is deleted, and so is what waited in its box.
  void forget(String scopedId) => _box?._forget(scopedId);

  /// [forget] for a chat asked for by [id], scoped or not: one without a
  /// storage names an Open WebUI chat, or one that is stored nowhere.
  void forgetSelection(String id) {
    forget(id);
    if (ChatStorageIdentity.parse(id).storage == null) {
      forget(
        ChatStorageIdentity(rawId: id, storage: ChatStorageKind.openWebUi)
            .scopedId,
      );
    }
  }

  /// Runs [empty] when the box is emptied; the answer ends that.
  void Function() whenEmpty(void Function() empty) {
    _whenEmpty.add(empty);
    return () => _whenEmpty.remove(empty);
  }
}

/// Whose files the box holds: an open chat's, by its scoped id, or a new
/// chat's, by what tells the drafts of new chats apart (`composerDraftKey`).
typedef _Draft = ({String? chat, String newChat, bool temporary});

/// The files of the message box, for the chat it shows. Another chat's stay
/// aside with it, as its words do, and keep uploading; they are back when it
/// is.
class AttachedFilesNotifier extends Notifier<List<FileUploadState>> {
  AttachedFilesNotifier({this.followsChats = true});

  /// The app's box does. A chat session's belongs to its one chat.
  final bool followsChats;

  final _aside = <_Draft, List<FileUploadState>>{};

  /// The chat a file was added in (null: a new one) and the model it had then,
  /// where that was known.
  final _addedIn = Expando<({Conversation? chat, Model? model, int order})>();
  int _added = 0;
  _Draft? _shown;

  /// The state, for who asks while it is worked out.
  List<FileUploadState> _files = const [];
  String? _chatId;

  /// Files that came back with a new chat's draft. They are that draft's; those
  /// added since are the chat's that is begun.
  Set<FileUploadState> _cameBack = Set.identity();

  /// Told of files whose chat is gone: their uploads end, their copies go.
  void Function(List<FileUploadState> files)? onForgotten;

  /// The state [updateFileState] put in each one's place: the same file, its
  /// upload further on.
  final _successors = Expando<FileUploadState>();

  @override
  List<FileUploadState> build() {
    _told._box = this;
    return _files = followsChats ? _filesHere() : const [];
  }

  DraftBoxes get _told => ref.read(draftBoxesProvider);

  List<FileUploadState> _filesHere() {
    final scopedId = ref.watch(
      activeConversationProvider.select(
        (chat) => chat == null ? null : conversationScopedId(chat),
      ),
    );
    final newChat = scopedId == null ? _newChatDraft() : '';
    final left = _shown;
    final leftId = _chatId;
    _chatId = ref.read(activeConversationProvider)?.id;
    final next = (
      chat: scopedId,
      newChat: newChat,
      temporary: scopedId == null && ref.watch(temporaryChatEnabledProvider),
    );
    if (left == next) return _files;
    final opened = scopedId != null && _told._opening == scopedId;
    _told._opening = null;
    _shown = next;
    final files = _files;
    if (left == null) return files;

    final bool Function(FileUploadState) goesAlong;
    if (left.chat == null && scopedId == null && left.newChat == newChat) {
      // Its temporary switch was turned: what is shown stays, as the words do.
      goesAlong = (_) => true;
    } else if (scopedId == null) {
      // A new chat whose model the app settled late takes what was put in it
      // since it began, unless words typed there stay behind.
      final settled =
          left.chat == null &&
          _folderOf(left.newChat) == _folderOf(newChat) &&
          !ref.read(isManualModelSelectionProvider) &&
          !ref.read(messageBoxesProvider).typedInNewChat;
      goesAlong = (file) => settled && !_cameBack.contains(file);
    } else {
      // The new chat a send just made, or the same chat under another id.
      final same =
          !opened &&
          (left.chat == null && !_told._apart ||
              leftId == _chatId ||
              (ref
                      .read(activeConversationInPlaceRemapProvider)
                      ?.matches(leftId, _chatId) ??
                  false));
      goesAlong = (_) => same;
    }
    final goes = files.where(goesAlong).toList();
    final stays = [
      for (final file in files)
        if (!goes.contains(file)) file,
    ];
    if (stays.isNotEmpty) {
      _aside[left] = [...?_aside[left], ...stays];
    }
    final back = _aside.remove(next) ?? const <FileUploadState>[];
    _cameBack = Set.identity()..addAll(scopedId == null ? back : const []);
    return [...back, ...goes];
  }

  /// As the scope of `resolveComposerDraftContext`: a new chat with a Hermes
  /// model has a draft of its own, and so has one in a folder.
  String _newChatDraft() {
    final model = ref.watch(selectedModelProvider);
    final hermes = model != null && isHermesModel(model)
        ? 'hermes:${ref.watch(hermesActiveConnectionIdProvider)}'
        : '';
    return '$hermes\n${ref.watch(pendingFolderIdProvider) ?? ''}';
  }

  static String _folderOf(String newChat) => newChat.split('\n').last;

  @override
  set state(List<FileUploadState> files) {
    final had = state.isNotEmpty;
    super.state = _files = files;
    if (!had || files.isNotEmpty) return;
    for (final empty in [..._told._whenEmpty]) {
      empty();
    }
  }

  void _moved(String from, String to) {
    if (_shown?.chat == from) _shown = _draftOf(to);
    final files = _aside.remove(_draftOf(from));
    if (files != null) _aside[_draftOf(to)] = files;
  }

  void _forget(String scopedId) {
    final files = [...?_aside.remove(_draftOf(scopedId))];
    if (_shown?.chat == scopedId) {
      files.addAll(state);
      state = const [];
    }
    if (files.isNotEmpty) onForgotten?.call(files);
  }

  static _Draft _draftOf(String scopedId) =>
      (chat: scopedId, newChat: '', temporary: false);

  /// The files of every chat, the shown one's first.
  Iterable<FileUploadState> get everywhere =>
      _aside.values.fold(state, (all, files) => all.followedBy(files));

  /// The files beside [file] in its own chat's box, itself included: the
  /// shown one's when it is in none.
  List<FileUploadState> boxOf(FileUploadState? file) =>
      _aside.values
          .where((files) => files.any((entry) => identical(entry, file)))
          .firstOrNull ??
      state;

  bool isAside(FileUploadState? file) =>
      file != null && !identical(boxOf(file), state);

  /// What an upload of [file] that begins once its chat is left goes by; null
  /// while the file is in the shown box.
  ({Conversation? chat, Model? model})? leftIn(FileUploadState? file) {
    if (!isAside(file)) return null;
    final added = _addedIn[file!];
    return (chat: added?.chat, model: added?.model);
  }

  /// Of [files], the one added last, whichever chat's box it is in.
  FileUploadState? newestOf(Iterable<FileUploadState> files) {
    int order(FileUploadState file) => _addedIn[file]?.order ?? 0;
    return files.fold<FileUploadState?>(
      null,
      (newest, file) =>
          newest == null || order(file) >= order(newest) ? file : newest,
    );
  }

  /// Whether both are in boxes, and not in the same one.
  bool inTwoChats(FileUploadState? a, FileUploadState? b) =>
      everywhere.any((file) => identical(file, a)) &&
      everywhere.any((file) => identical(file, b)) &&
      !identical(boxOf(a), boxOf(b));

  /// Changes every box by [change], and tells of the shown one alone.
  void _changeAll(
    List<FileUploadState> Function(List<FileUploadState> files) change,
  ) {
    _aside
      ..updateAll((_, files) => change(files))
      ..removeWhere((_, files) => files.isEmpty);
    final files = change(state);
    if (files.length != state.length ||
        files.indexed.any((entry) => !identical(entry.$2, state[entry.$1]))) {
      state = files;
    }
  }

  /// What [captured] is now: itself, or the state that took its place as its
  /// upload went on. A file attached anew at its path is another file.
  FileUploadState latest(FileUploadState captured) {
    var current = captured;
    while (true) {
      final next = _successors[current];
      if (next == null) return current;
      current = next;
    }
  }

  void addFiles(List<LocalAttachment> attachments) {
    final newStates = attachments
        .map(
          (attachment) => FileUploadState(
            file: attachment.file,
            fileName: attachment.displayName,
            fileSize: attachment.sizeInBytes,
            progress: 0.0,
            status: FileUploadStatus.pending,
            isImage: attachment.isImage,
          ),
        )
        .toList();

    if (followsChats && newStates.isNotEmpty) {
      final chat = ref.read(activeConversationProvider);
      final model = switch (chatModelNow(ref.read, chat)) {
        UsesModel(:final model) => model,
        _ => null,
      };
      for (final file in newStates) {
        _addedIn[file] = (chat: chat, model: model, order: ++_added);
      }
    }
    state = [...state, ...newStates];
  }

  void addRemoteFile(FileInfo file) {
    if (state.any((entry) => entry.fileId == file.id)) {
      return;
    }

    state = [
      ...state,
      FileUploadState(
        file: File('remote://${file.id}'),
        fileName: file.displayName,
        fileSize: file.size,
        progress: 1.0,
        status: FileUploadStatus.completed,
        fileId: file.id,
        isImage: false,
      ),
    ];
  }

  /// Removes the exact [states], leaving a newer state at the same path alone.
  void releaseIdentical(Iterable<FileUploadState> states) {
    final released = states.toList(growable: false);
    if (released.isEmpty) return;
    _changeAll(
      (files) => [
        for (final entry in files)
          if (!released.any((candidate) => identical(candidate, entry))) entry,
      ],
    );
  }

  /// Puts [newState] in the place of the file at [filePath]: of exactly [of],
  /// where it is given, and of those that wait for its upload
  /// ([FileUploadState.follows]).
  void updateFileState(
    String filePath,
    FileUploadState newState, {
    FileUploadState? of,
  }) {
    _changeAll(
      (files) => [
        for (final fileState in files)
          if (fileState.file.path == filePath &&
              (of == null ||
                  identical(fileState, of) ||
                  _isUnfinished(fileState) && fileState.follows(newState)))
            _succeed(fileState, newState)
          else
            fileState,
      ],
    );
  }

  FileUploadState _succeed(FileUploadState previous, FileUploadState next) {
    if (!identical(previous, next)) {
      _successors[previous] = next;
      _addedIn[next] ??= _addedIn[previous];
      if (_cameBack.remove(previous)) _cameBack.add(next);
    }
    return next;
  }

  void removeFile(String filePath) {
    state = state
        .where((fileState) => fileState.file.path != filePath)
        .toList();
  }

  /// Removes only the exact attachment owner captured by an async boundary.
  /// A newer session may reuse the same pathname with a different state object;
  /// path-only removal would incorrectly retire that replacement.
  bool removeFileIfIdentical(FileUploadState attachment) {
    final hasOwner = everywhere.any((entry) => identical(entry, attachment));
    if (hasOwner) releaseIdentical([attachment]);
    return hasOwner;
  }

  void clearAll() {
    state = [];
  }
}

final attachedFilesProvider =
    NotifierProvider<AttachedFilesNotifier, List<FileUploadState>>(
      AttachedFilesNotifier.new,
    );

/// Whether a send takes [file] from the tray: its upload finished.
bool isSendableTrayFile(FileUploadState file) =>
    file.status == FileUploadStatus.completed && file.fileId != null;

/// Whether a draft of [text] and [files] has something to send: words, or a
/// file that finished uploading. A turn of files alone is answered on every
/// backend.
bool draftHasSendableContent(String text, Iterable<FileUploadState> files) =>
    text.trim().isNotEmpty || files.any(isSendableTrayFile);

/// The key a file in the composer's tray goes by outside the app (a native
/// page's mirror of the tray, `turns.send`'s `shownTray`): its path, which the
/// tray and its uploads already know it by and which stays the same as its
/// upload goes on. Never its bytes or a data URL.
String composerTrayFileKey(FileUploadState file) => 'file:${file.file.path}';

/// The key a context attachment in the composer's tray goes by outside the
/// app: the id the tray removes it by.
String composerTrayContextKey(ChatContextAttachment attachment) =>
    'context:${attachment.id}';

/// One message's hold on the composer tray's files, as the composer's own
/// send takes them: [files] are the ones that finished uploading. [retire]
/// takes exactly those from the tray once the message is admitted; [release]
/// ends the hold without taking them, once the send is done either way.
typedef ComposerTraySend = ({
  List<FileUploadState> files,
  Future<void> Function() retire,
  Future<void> Function() release,
});

/// Takes the tray's files for one message ([ComposerTraySend]). The app
/// replaces it with its upload controller's, the code its own send runs,
/// which also keeps a file's staged copy while a send holds it.
final composerTraySendProvider = Provider<ComposerTraySend Function()>(
  (ref) => () {
    final files = [
      for (final file in ref.read(attachedFilesProvider))
        if (isSendableTrayFile(file)) file,
    ];
    return (
      files: files,
      retire: () async {
        final notifier = ref.read(attachedFilesProvider.notifier);
        notifier.releaseIdentical(files.map(notifier.latest));
      },
      release: () async {},
    );
  },
);

/// A file held by a draft queued behind a running response.
///
/// [id] names the capture and stays the same as the upload reports progress,
/// which only replaces [upload]. [queueId] is the queue (one conversation of one
/// account on one server) that captured it. A file is resolved, sent and
/// released by that queue alone, even when another queue holds a file at the
/// same pathname.
@immutable
final class QueuedDraftAttachment {
  const QueuedDraftAttachment({
    required this.id,
    required this.queueId,
    required this.upload,
  });

  final String id;
  final String queueId;
  final FileUploadState upload;

  /// Whether a failed upload of it can be tried again: only where it was
  /// uploaded. A file kept on this device went nowhere.
  bool get retriesUpload => switch (upload.attachedFor?.destination) {
    AttachmentDestination.openWebUi || AttachmentDestination.libreChat => true,
    _ => false,
  };

  QueuedDraftAttachment _withUpload(FileUploadState next) =>
      QueuedDraftAttachment(id: id, queueId: queueId, upload: next);
}

bool _isUnfinished(FileUploadState upload) =>
    upload.status == FileUploadStatus.pending ||
    upload.status == FileUploadStatus.uploading;

/// Files of queued drafts. Their uploads keep running after they leave the
/// composer tray, so the upload states are the same objects the upload
/// controller reports into.
class QueuedDraftAttachmentsNotifier
    extends Notifier<List<QueuedDraftAttachment>> {
  @override
  List<QueuedDraftAttachment> build() => const <QueuedDraftAttachment>[];

  /// Takes over the composer's files as they are. Their identity is preserved
  /// so an upload that is still running keeps the state it reports into.
  void adopt(List<QueuedDraftAttachment> held) {
    if (held.isEmpty) return;
    state = [...state, ...held];
  }

  /// Applies progress from the upload that captured [current]: that exact state
  /// is replaced. Files of the same queue at the same pathname that are still
  /// waiting joined this upload, and those that go to the same place follow it
  /// ([FileUploadState.follows]). A file held by any other queue never does,
  /// whatever its pathname.
  bool replaceUpload(FileUploadState current, FileUploadState next) {
    final owner = state
        .where((entry) => identical(entry.upload, current))
        .firstOrNull;
    if (owner == null) return false;
    state = [
      for (final entry in state)
        if (identical(entry.upload, current) ||
            (entry.queueId == owner.queueId &&
                entry.upload.file.path == current.file.path &&
                _isUnfinished(entry.upload) &&
                entry.upload.follows(next)))
          entry._withUpload(next)
        else
          entry,
    ];
    return true;
  }

  /// Drops the files that hold exactly [upload].
  void removeUpload(FileUploadState upload) {
    final kept = [
      for (final entry in state)
        if (!identical(entry.upload, upload)) entry,
    ];
    if (kept.length != state.length) state = kept;
  }

  /// Releases the files [ids] of [queueId]. Another queue's files, and a later
  /// draft's file at the same pathname, are left alone.
  void release(String queueId, Iterable<String> ids) {
    final gone = ids.toSet();
    if (gone.isEmpty) return;
    final kept = [
      for (final entry in state)
        if (entry.queueId != queueId || !gone.contains(entry.id)) entry,
    ];
    if (kept.length != state.length) state = kept;
  }
}

final queuedDraftAttachmentsProvider =
    NotifierProvider<
      QueuedDraftAttachmentsNotifier,
      List<QueuedDraftAttachment>
    >(QueuedDraftAttachmentsNotifier.new);
