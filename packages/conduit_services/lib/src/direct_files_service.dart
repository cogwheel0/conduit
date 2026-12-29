import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart'
    show FileUploadState, FileUploadStatus;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show askOpenRouterImageList, attachmentRouteForChat;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show authStatusProvider, currentUserProvider2;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/sync/chat_purges.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'held_files_folder.dart';

/// Implements `POST /direct-files`: a Direct (or Apple) model's files from
/// this computer, held here until their message goes, then carried by the
/// model's own request. Nothing here talks to a server.
///
/// The core decides whether the chat's files go to this device
/// ([attachmentRouteForChat]) and whether one file may go with the message
/// ([directFileVerdict]); this keeps the bytes in a folder of this process's
/// own, each bound to the model, chat and account it was accepted for, and
/// at send ([forTurn]) names them as the phone's tray does: a document's file
/// for its text (`direct-local:`), a PDF for a model that reads PDFs
/// (`direct-openrouter-pdf:`), an image inline.
///
/// Lifetime: a file is written by [hold] and deleted when its message has it,
/// when the composer lets it go (`files.releaseHeld`), when a newer try of
/// it is held, as soon as another account is in charge or this one signs
/// out, when its chat is deleted ([releaseChat]), and with the folder at
/// [dispose]. A
/// folder left by a run that ended without [dispose] is deleted by the next
/// run ([sweepLeftovers]), once no live process holds its lock.
final class DirectFilesService {
  DirectFilesService(
    this._container, {
    required this.resolveModel,
    required this.readChat,
    Directory? root,
    Future<void> Function()? beforeOwned,
  }) : _folders = HeldFilesFolders(
         folderPrefix,
         root: root,
         beforeOwned: beforeOwned,
       ) {
    _followAccount();
    // A chat deleted elsewhere (its server, another device): what is held
    // for it goes too.
    _purges = _container
        .read(chatPurgesProvider)
        .stream
        .listen((chatId) => unawaited(releaseChat(chatId)));
  }

  late final StreamSubscription<String> _purges;

  /// Whether file `id` waits in a chat's queue: it stays as long as that does,
  /// also under another account, as the queue of a chat of this computer does.
  bool Function(String id)? inQueue;

  /// Told of each chat that is gone, wherever it was deleted.
  void Function(String chatId)? onReleased;

  /// Told when the account in charge, or its session, may have changed.
  void Function()? onAccountChanged;

  final ProviderContainer _container;

  final HeldFilesFolders _folders;

  /// The model a message goes to, by its id, as `turns.send` finds it.
  final Future<Model> Function(String id) resolveModel;

  /// The chat a message goes to, by its id, as `turns.send` reads it.
  final Future<Conversation> Function(String id) readChat;

  static const String _token = 'held-';

  /// Ids this service gives out: the core's prefix for a document read from
  /// this device, so a turn sends them as the phone's.
  static const String _prefix = '$kDirectLocalDocumentAttachmentPrefix$_token';

  /// The folders this service makes, in the system's temporary folder.
  static const String folderPrefix = 'conduit-direct-files-';

  /// Whether [id] names a file held here (never an Open WebUI file).
  static bool holds(String id) => id.startsWith(_prefix);

  /// The largest file held: a message's whole image budget.
  static const int largestFile = kDirectMaxDecodedImageBytes;

  /// The most held at once: one message at every limit.
  static const int maxHeldBytes =
      kDirectMaxDecodedImageBytes +
      kDirectMaxLocalDocuments * kDirectMaxLocalDocumentBytes;

  /// The newest try seen of each composer file, kept after its copy is sent
  /// or let go, so a late older try is never kept. At most [_maxFences] keys,
  /// the oldest forgotten first; all go with the process. A key is one file
  /// of one composer for this app run, so an old one is not asked again.
  static const int _maxFences = 1024;

  final Map<String, _Held> _held = <String, _Held>{};
  final Map<String, int> _fences = <String, int>{};

  /// Chats deleted while this runs, newest last: a hold for one still on its
  /// way when it went is refused. At most [_maxFences], the oldest forgotten
  /// first; by then no upload begun before it is still being read.
  final Set<String> _deletedChats = <String>{};

  /// The chat that took another's place, by the old id: what is held for
  /// either, or on its way to it, is one chat's. At most [_maxFences], the
  /// oldest forgotten first, but none a file or an upload still names.
  final Map<String, String> _successors = <String, String>{};

  /// Tries of each key still on their way: their key's fence is kept until
  /// they end, however many other keys come meanwhile.
  final Map<String, int> _tries = <String, int>{};

  /// Files let go whose deletion has not finished, or failed, with their
  /// sizes: counted until gone, and deleted again at each hold and release.
  final Map<String, int> _undeleted = <String, int>{};
  int _reserved = 0;
  int _reading = 0;
  Future<HeldFilesFolder>? _folder;

  /// [_folder], once made.
  HeldFilesFolder? _made;
  final Set<Future<void>> _writing = <Future<void>>{};
  bool _disposed = false;
  /// Completes when the service stops: waits begun for it end.
  final Completer<void> _stopped = Completer<void>();

  /// Held files whose account is being checked after a change.
  final Set<String> _accountChecks = <String>{};

  /// Uploads on their way for each chat: a chat deleted meanwhile keeps its
  /// mark until they end ([releaseChat]).
  final Map<String, int> _chatUploads = <String, int>{};

  final List<ProviderSubscription<Object?>> _accountWatches =
      <ProviderSubscription<Object?>>[];

  /// Lets go of each file whose account is no longer the one in charge, as
  /// soon as that changes: a user's files never stay after they sign out. A
  /// sign-in of the same account still being renewed is waited out.
  void _followAccount() {
    void changed(Object? _, Object? _) {
      onAccountChanged?.call();
      for (final entry in _held.entries.toList()) {
        // One wait per held file, however many changes come meanwhile.
        if (!_accountChecks.add(entry.key)) continue;
        unawaited(() async {
          try {
            final same = await entry.value.account.sameAccountOnceKnown(
              stop: _stopped.future,
            );
            if (!same && !_disposed && !_isQueued(entry.key)) {
              await _letGo(entry.key);
            }
          } finally {
            _accountChecks.remove(entry.key);
          }
        }());
      }
    }

    for (final signal in <ProviderListenable<Object?>>[
      accountSwitchCountProvider,
      currentUserProvider2,
      authStatusProvider,
    ]) {
      try {
        _accountWatches.add(_container.listen<Object?>(signal, changed));
      } on Object {
        // A sign the container cannot give (a test's container without it)
        // never changes: nothing to follow.
      }
    }
  }

  bool _isQueued(String id) => inQueue?.call(id) ?? false;

  int get _heldBytes =>
      _held.values.fold<int>(0, (sum, held) => sum + held.size) +
      _undeleted.values.fold<int>(0, (sum, size) => sum + size) +
      _reserved;

  /// Room for a body of [bytes] still to be read; [endRead] gives it back.
  bool startRead(int bytes) {
    if (_disposed || _reading + bytes > maxHeldBytes) return false;
    _reading += bytes;
    return true;
  }

  void endRead(int bytes) => _reading -= bytes;

  static const RpcError _stopping = RpcError(
    code: ConduitErrorCodes.daemonUnavailable,
    debugMessage: 'stopping',
  );

  static const RpcError _newer = RpcError(
    code: ConduitErrorCodes.conflict,
    args: <String, String>{'reason': 'superseded'},
    debugMessage: 'a newer copy of this file is held',
  );

  static const RpcError _unread = RpcError(
    code: ConduitErrorCodes.conflict,
    args: <String, String>{'reason': 'notKnown'},
    debugMessage: 'the chat could not be read',
  );

  /// The account in charge now, for a hold whose request arrives now.
  AccountScope accountNow() => AccountScope.capture(_container);

  /// The limits for a message to [model] ([directLimitsFor]).
  DirectAttachmentLimits? limitsFor(Model model) =>
      directLimitsFor(_container, model);

  /// The chat [chatId] names, as the core reads it. [unread]: a chat was
  /// named but could not be read, so where its files go is not known.
  Future<({Conversation? chat, bool unread})> chatOf(String? chatId) async {
    if (chatId == null) return (chat: null, unread: false);
    try {
      return (chat: await readChat(chatId), unread: false);
    } on Object {
      return (chat: null, unread: true);
    }
  }

  /// Holds [bytes] for the next message to [model] in [chatId] (null: a new
  /// chat; [chat] as the core read it), beside [others] already attached to
  /// it. Refused unless the core sends the chat's files to this device, and
  /// past the core's limits. The file is bound to that model, chat and the
  /// account in charge as the request arrived ([account], else now): it is
  /// refused, and nothing kept, when that account is no longer in charge
  /// once the file is written. [forTurn] hands it to no other.
  ///
  /// [key] names the composer's file and [sequence] this try of it: one copy
  /// is held per key, the newest; an older try is refused, whether it
  /// arrives after the newer one was held, sent or let go, or while it is
  /// still being written.
  Future<UploadedFile> hold({
    required String name,
    required Uint8List bytes,
    required Model model,
    required String? chatId,
    required Conversation? chat,
    List<DirectTrayFile> others = const <DirectTrayFile>[],
    String? contentType,
    String? key,
    int sequence = 0,
    AccountScope? account,
  }) async {
    if (_disposed) throw _stopping;
    final asked = account ?? AccountScope.capture(_container);
    void sameAccount() {
      if (asked.isSameAccount) return;
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the account changed before the file was held',
      );
    }

    sameAccount();
    await _retryUndeleted();
    if (chatId != null && chat == null) throw _unread;
    if (key != null) {
      if ((_fences[key] ?? -1) > sequence) throw _newer;
      // Counted as on its way before any fence is let go: never its own.
      _tries[key] = (_tries[key] ?? 0) + 1;
      _fence(key, sequence);
    }
    if (chatId != null) _chatUploads[chatId] = (_chatUploads[chatId] ?? 0) + 1;
    try {
      return await _judgeAndWrite(
        name: name,
        bytes: bytes,
        model: model,
        chatId: chatId,
        chat: chat,
        others: others,
        contentType: contentType,
        key: key,
        sequence: sequence,
        account: asked,
        sameAccount: sameAccount,
      );
    } finally {
      if (chatId != null) {
        final left = (_chatUploads[chatId] ?? 1) - 1;
        if (left > 0) {
          _chatUploads[chatId] = left;
        } else {
          _chatUploads.remove(chatId);
        }
      }
      if (key != null) {
        final left = (_tries[key] ?? 1) - 1;
        if (left > 0) {
          _tries[key] = left;
        } else {
          _tries.remove(key);
          _trimFences();
        }
      }
    }
  }

  Future<UploadedFile> _judgeAndWrite({
    required String name,
    required Uint8List bytes,
    required Model model,
    required String? chatId,
    required Conversation? chat,
    required List<DirectTrayFile> others,
    required String? contentType,
    required String? key,
    required int sequence,
    required AccountScope account,
    required void Function() sameAccount,
  }) async {
    final route = attachmentRouteForChat(_container, chat: chat, model: model);
    final limits = limitsFor(model);
    if (route.destination != AttachmentDestination.device || limits == null) {
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{
          'reason': 'notDevice',
          'destination': route.destination.name,
          'refusal': ?route.refusal?.name,
          'sendRefusal': ?route.sendRefusal?.name,
        },
        debugMessage: 'this chat\'s files do not stay on this device',
      );
    }
    final image = _imageType(name, contentType);
    final verdict = directFileVerdict(
      name: name,
      bytes: bytes.length,
      isImage: image != null,
      limits: limits,
      others: others,
    );
    final refusal = verdict.refusal;
    if (refusal != null) throw _refused(refusal, verdict.limit);
    // Whether a picture will be made from it is not known before Send.
    if (image != null) askOpenRouterImageList(_container.read, model);
    // Sent as it is: a picture past what the others leave is refused, not
    // scaled down here.
    final budget = verdict.imageBudgetBytes;
    if (budget != null && bytes.length > budget) {
      throw _refused(
        DirectAttachmentRefusal.imagesTooLarge,
        limits.maxImageBytesTotal,
      );
    }
    if (verdict.kind == DirectFileKind.openRouterPdf && !_pdfMagic(bytes)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'reason': 'notPdf'},
        debugMessage: 'this attachment is not a valid PDF document',
      );
    }
    if (bytes.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'an attachment cannot be empty',
      );
    }
    bool superseded() => key != null && (_fences[key] ?? -1) > sequence;
    // This file's older copies go first: their room is free only once their
    // files are.
    await Future.wait([
      for (final entry in _held.entries.toList())
        if (key != null && entry.value.key == key) _letGo(entry.key),
    ]);
    if (_disposed) throw _stopping;
    if (superseded()) throw _newer;
    // Room counted for files in a folder gone from under this service is
    // not taken: the folder is forgotten first.
    final made = _made;
    if (_heldBytes + bytes.length > maxHeldBytes &&
        made != null &&
        !await made.directory.exists()) {
      _lost(made);
    }
    if (_disposed) throw _stopping;
    if (superseded()) throw _newer;
    if (_heldBytes + bytes.length > maxHeldBytes) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'reason': 'tooManyHeld'},
        debugMessage: 'too many files are waiting on this computer',
      );
    }
    _reserved += bytes.length;
    var reserved = true;
    final written = Completer<void>();
    _writing.add(written.future);
    File? file;
    try {
      final stem = _randomHex();
      var folder = await (_folder ??= _makeFolder());
      if (_disposed) throw _stopping;
      file = File('${folder.directory.path}${Platform.pathSeparator}$stem');
      try {
        await file.writeAsBytes(bytes, flush: true);
      } on FileSystemException {
        if (await folder.directory.exists()) rethrow;
        // The folder went while this was written: once more, in a new one.
        _lost(folder);
        folder = await (_folder ??= _makeFolder());
        if (_disposed) throw _stopping;
        file = File('${folder.directory.path}${Platform.pathSeparator}$stem');
        await file.writeAsBytes(bytes, flush: true);
      }
      if (_disposed) throw _stopping;
      // A folder taken while the file was written leaves nothing to send.
      if (!await file.exists()) {
        throw const RpcError(
          code: ConduitErrorCodes.serverError,
          args: <String, String>{'reason': 'notKept'},
          debugMessage: 'the file could not be kept on this computer',
        );
      }
      if (_disposed) throw _stopping;
      // Published at once with no wait from these checks: only the newest
      // try of a file is ever held, however the tries overlapped, and only
      // for the account that sent it.
      if (superseded()) throw _newer;
      sameAccount();
      if (_deletedChats.contains(_currentId(chatId))) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'chatDeleted'},
          debugMessage: 'the chat was deleted',
        );
      }
      final id = '$_prefix$stem';
      final older = [
        for (final entry in _held.entries)
          if (key != null && entry.value.key == key) entry.key,
      ];
      // Counted as held from here, and no longer as reserved, with no wait
      // between.
      _reserved -= bytes.length;
      reserved = false;
      _held[id] = _Held(
        file: file,
        name: name,
        size: bytes.length,
        imageType: image,
        pdf: verdict.kind == DirectFileKind.openRouterPdf,
        modelId: model.id,
        chatId: chatId,
        account: account,
        key: key,
        sequence: sequence,
      );
      file = null;
      await Future.wait([for (final old in older) _letGo(old)]);
      return UploadedFile(
        id: id,
        name: name,
        size: bytes.length,
        contentType: image ?? contentType,
      );
    } finally {
      // Not held: a partly written or superseded file goes, counted until it
      // has.
      if (file != null) _undeleted[file.path] = bytes.length;
      if (reserved) _reserved -= bytes.length;
      if (file != null) await _delete(file);
      _writing.remove(written.future);
      written.complete();
    }
  }

  void _fence(String key, int sequence) {
    _fences.remove(key);
    _fences[key] = sequence;
    _trimFences();
  }

  /// Back to [_maxFences], the oldest keys first, once tries end: a key
  /// with a try still being written keeps the fence that refuses it, so a
  /// burst may leave more, until its tries end.
  void _trimFences() {
    if (_fences.length <= _maxFences) return;
    final idle = <String>[
      for (final old in _fences.keys)
        if (!_tries.containsKey(old)) old,
    ];
    for (final old in idle.take(_fences.length - _maxFences)) {
      _fences.remove(old);
    }
  }

  static RpcError _refused(
    DirectAttachmentRefusal refusal,
    int? limit, {
    String? fileId,
  }) => RpcError(
    code: ConduitErrorCodes.invalidParams,
    args: <String, String>{
      'reason': refusal.name,
      if (limit != null) 'limit': '$limit',
      'fileId': ?fileId,
    },
    debugMessage: 'refused for a Direct model: ${refusal.name}',
  );

  /// Forgets [folder], gone from under this service (a cleaner, or a sweep
  /// that took it for a dead run's): the files held in it went with it, and
  /// the next hold makes a new one.
  void _lost(HeldFilesFolder folder) {
    if (identical(_made, folder)) {
      _made = null;
      _folder = null;
      unawaited(folder.letGo().then((_) {}, onError: (Object _) {}));
    }
    final inside = '${folder.directory.path}${Platform.pathSeparator}';
    _held.removeWhere((_, held) => held.file.path.startsWith(inside));
    _undeleted.removeWhere((path, _) => path.startsWith(inside));
  }

  Future<HeldFilesFolder> _makeFolder() async {
    try {
      return _made = await _folders.make();
    } on Object {
      _folder = null;
      rethrow;
    }
  }

  /// Deletes what runs that ended without [dispose] left: begun by the host
  /// as it starts, and finished before this service makes its own folder.
  Future<void> sweepLeftovers() => _folders.sweepLeftovers();

  /// Names the file, for the composer to offer Try Again on its chip.
  static RpcError _gone(String id) => RpcError(
    code: ConduitErrorCodes.notFound,
    args: <String, String>{'reason': 'heldFileGone', 'fileId': id},
    debugMessage: 'a file held on this computer is no longer here',
  );

  /// The picture that [id] is itself, as [limits] count it: one over them all
  /// by its size counts as that. Null for any other file.
  static DirectTrayFile? inlinePicture(
    String id,
    DirectAttachmentLimits limits,
  ) {
    if (!id.startsWith('data:image/')) return null;
    var bytes = 0;
    try {
      bytes = decodedImageByteLength(
        id,
        maxDecodedBytes: limits.maxImageBytesTotal,
      );
    } on DirectFileRefusedException catch (error) {
      if (error.isTooLarge) bytes = limits.maxImageBytesTotal + 1;
    }
    return DirectTrayFile(name: 'image', isImage: true, bytes: bytes);
  }

  /// The files of [unique] held here, by id, each still held for [model],
  /// [chatId] and the account in charge, and all of them judged against the
  /// model's limits, after [beside]. Reads none.
  Map<String, _Held> _judged(
    List<String> unique, {
    required Model model,
    required String? chatId,
    List<DirectTrayFile> beside = const <DirectTrayFile>[],
  }) {
    final taken = <String, _Held>{};
    for (final id in unique) {
      final held = _held[id];
      if (held == null) {
        if (holds(id)) throw _gone(id);
        continue;
      }
      if (held.modelId != model.id ||
          !_isFor(held, chatId) ||
          !held.account.isSameAccount && !_isQueued(id)) {
        throw RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'heldForAnother', 'fileId': id},
          debugMessage: 'a file held for another message',
        );
      }
      taken[id] = held;
    }
    if (taken.isNotEmpty || beside.isNotEmpty) {
      final limits = limitsFor(model);
      if (limits == null) {
        // Pictures sent inline alone are the core's to refuse.
        if (taken.isEmpty) return taken;
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'notDevice'},
          debugMessage: 'this model\'s files do not stay on this device',
        );
      }
      // A picture sent inline counts among the message's pictures, by its
      // decoded size as the core counts it; one the core cannot read is the
      // core's to refuse.
      final tray = <DirectTrayFile>[...beside];
      for (final id in unique) {
        final picture = inlinePicture(id, limits);
        if (picture == null) continue;
        final verdict = directFileVerdict(
          name: picture.name,
          bytes: picture.bytes,
          isImage: true,
          limits: limits,
          others: tray,
        );
        if (verdict.refusal case final refusal?) {
          throw _refused(refusal, verdict.limit);
        }
        if (picture.bytes > (verdict.imageBudgetBytes ?? picture.bytes)) {
          throw _refused(
            DirectAttachmentRefusal.imagesTooLarge,
            limits.maxImageBytesTotal,
          );
        }
        tray.add(picture);
      }
      // A refusal names the held file it refused, the first over the
      // limits in the order the message lists them, for the composer to
      // mark.
      for (final MapEntry(key: id, value: held) in taken.entries) {
        final isImage = held.imageType != null;
        final verdict = directFileVerdict(
          name: held.name,
          bytes: held.size,
          isImage: isImage,
          limits: limits,
          others: tray,
        );
        final refusal = verdict.refusal;
        if (refusal != null) {
          throw _refused(refusal, verdict.limit, fileId: id);
        }
        final budget = verdict.imageBudgetBytes;
        if (budget != null && held.size > budget) {
          throw _refused(
            DirectAttachmentRefusal.imagesTooLarge,
            limits.maxImageBytesTotal,
            fileId: id,
          );
        }
        tray.add(
          DirectTrayFile(name: held.name, isImage: isImage, bytes: held.size),
        );
      }
    }
    return taken;
  }

  /// What a message queued for [model] in [chatId] keeps of [fileIds] held
  /// here, by id: judged as [forTurn] judges them, after [beside], the files
  /// already waiting for the same batch. They stay held, and are read only
  /// when the batch goes ([forTurn]).
  Map<String, FileUploadState> forQueue(
    List<String> fileIds, {
    required Model model,
    required String? chatId,
    List<DirectTrayFile> beside = const <DirectTrayFile>[],
  }) => <String, FileUploadState>{
    for (final MapEntry(key: id, value: held) in _judged(
      fileIds.toSet().toList(),
      model: model,
      chatId: chatId,
      beside: beside,
    ).entries)
      id: FileUploadState(
        file: held.file,
        fileName: held.name,
        fileSize: held.size,
        progress: 1,
        status: FileUploadStatus.completed,
        fileId: id,
        isImage: held.imageType != null,
      ),
  };

  /// What a turn to [model] in [chatId] (null: a new chat) sends for
  /// [fileIds], as the core takes the phone's tray: the attachment ids and
  /// the files they are read from. Every held id must still be held, for
  /// that model, chat and the account in charge; a file held for another
  /// stays held, for the message it was attached to, and nothing is sent.
  /// Each file counts once, and all of them together are judged against the
  /// model's limits before any is read.
  Future<DirectTurnFiles> forTurn(
    List<String> fileIds, {
    required Model model,
    required String? chatId,
  }) async {
    final unique = fileIds.toSet().toList();
    final taken = _judged(unique, model: model, chatId: chatId);
    final ids = <String>[];
    final states = <FileUploadState>[];
    for (final id in unique) {
      final held = taken[id];
      if (held == null) {
        ids.add(id);
        continue;
      }
      final image = held.imageType;
      final String attachmentId;
      if (image != null) {
        final Uint8List bytes;
        try {
          bytes = await held.file.readAsBytes();
        } on FileSystemException {
          throw _gone(id);
        }
        attachmentId = 'data:$image;base64,${base64Encode(bytes)}';
      } else if (held.pdf) {
        attachmentId =
            '$kDirectOpenRouterPdfAttachmentPrefix$_token'
            '${id.substring(_prefix.length)}';
      } else {
        attachmentId = id;
      }
      ids.add(attachmentId);
      states.add(
        FileUploadState(
          file: held.file,
          fileName: held.name,
          fileSize: held.size,
          progress: 1,
          status: FileUploadStatus.completed,
          fileId: attachmentId,
          isImage: image != null,
          base64DataUrl: image != null ? attachmentId : null,
        ),
      );
    }
    // Let go while being read (sent elsewhere, removed): not sent.
    for (final entry in taken.entries) {
      if (!identical(_held[entry.key], entry.value)) throw _gone(entry.key);
    }
    return DirectTurnFiles(attachmentIds: ids, states: states);
  }

  /// Lets go of [fileIds]: sent, removed, or no longer wanted. They stop
  /// being held at once, whether or not their files could be deleted yet;
  /// the future ends when that was tried.
  Future<void> release(Iterable<String> fileIds) async {
    await Future.wait(<Future<void>>[for (final id in fileIds) _letGo(id)]);
    await _retryUndeleted();
  }

  Future<void> _retryUndeleted() => Future.wait([
    for (final path in _undeleted.keys.toList()) _delete(File(path)),
  ]);

  /// An upload for [chatId] is on its way, from before its chat is read
  /// until [uploadEnded]: a deletion meanwhile keeps its mark for it.
  void uploadStarted(String? chatId) {
    if (chatId != null) _chatUploads[chatId] = (_chatUploads[chatId] ?? 0) + 1;
  }

  void uploadEnded(String? chatId) {
    if (chatId == null) return;
    final left = (_chatUploads[chatId] ?? 1) - 1;
    if (left > 0) {
      _chatUploads[chatId] = left;
    } else {
      _chatUploads.remove(chatId);
    }
  }

  /// The chat [chatId] goes on as [next]: what is held for it is that one's,
  /// and what is still on its way to it.
  void goesOnAs(String chatId, String next) {
    // Each old id names the chat itself, never one in between.
    _successors
      ..updateAll((_, now) => now == chatId ? next : now)
      ..[chatId] = next;
    if (_successors.length <= _maxFences) return;
    for (final old in _successors.keys) {
      if (_chatUploads.containsKey(old) ||
          _held.values.any((held) => held.chatId == old)) {
        continue;
      }
      _successors.remove(old);
      break;
    }
  }

  String? _currentId(String? chatId) => _successors[chatId] ?? chatId;

  /// A new chat's first message made [chatId]: what is held for a new chat by
  /// now may go along there, with a message that waited for it to be made.
  void chatMade(String chatId) {
    for (final held in _held.values) {
      if (held.chatId == null) held.madeSince.add(chatId);
    }
  }

  /// Chat [chatId]'s queue has [ids]: they go with it, and nowhere else.
  void queuedIn(String chatId, Iterable<String> ids) {
    for (final id in ids) {
      _held[id]
        ?..chatId = chatId
        ..madeSince.clear();
    }
  }

  bool _isFor(_Held held, String? chatId) {
    final asked = _currentId(chatId);
    return _currentId(held.chatId) == asked ||
        held.madeSince.any((made) => _currentId(made) == asked);
  }

  /// Lets go of every file held for [chatId], by the id it goes by now
  /// ([TemporaryChats.now]), and refuses any still on its way to it: the chat is
  /// gone. An id it had before names it no more: it may be another account's.
  Future<void> releaseChat(String chatId) {
    onReleased?.call(chatId);
    _deletedChats
      ..remove(chatId)
      ..add(chatId);
    if (_deletedChats.length > _maxFences) {
      // The oldest with no upload on its way: one still being read keeps
      // the mark that refuses it.
      for (final old in _deletedChats) {
        if (_chatUploads.keys.any((id) => _currentId(id) == old)) continue;
        _deletedChats.remove(old);
        break;
      }
    }
    return release([
      for (final entry in _held.entries)
        if (_currentId(entry.value.chatId) == chatId) entry.key,
    ]);
  }

  Future<void> _letGo(String id) async {
    final held = _held.remove(id);
    if (held == null) return;
    _undeleted[held.file.path] = held.size;
    await _delete(held.file);
  }

  /// Stops holding: waits for holds still being written (they are refused),
  /// then removes the folder with everything in it.
  Future<void> dispose() async {
    _disposed = true;
    if (!_stopped.isCompleted) _stopped.complete();
    await _purges.cancel();
    for (final watch in _accountWatches) {
      watch.close();
    }
    _accountWatches.clear();
    await Future.wait(_writing.toList());
    _held.clear();
    _undeleted.clear();
    _fences.clear();
    final folder = _folder;
    _folder = null;
    _made = null;
    if (folder != null) {
      try {
        await (await folder).delete();
      } on Object {
        // Never made, gone already, or left for the next run's sweep.
      }
    }
  }

  Future<void> _delete(File file) async {
    try {
      await file.delete();
      _undeleted.remove(file.path);
    } on PathNotFoundException {
      _undeleted.remove(file.path);
    } on FileSystemException {
      // Still on disk: counted until the folder goes.
    }
  }

  /// The type an image goes inline as, or null for a document.
  static String? _imageType(String name, String? contentType) {
    final type = contentType?.split(';').first.trim().toLowerCase();
    if (type != null && _imageTypes.contains(type)) return type;
    final dot = name.lastIndexOf('.');
    if (dot < 0) return null;
    return switch (name.substring(dot + 1).toLowerCase()) {
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      _ => null,
    };
  }

  static const Set<String> _imageTypes = <String>{
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
  };

  static bool _pdfMagic(Uint8List bytes) =>
      bytes.length >= 5 &&
      bytes[0] == 0x25 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x44 &&
      bytes[3] == 0x46 &&
      bytes[4] == 0x2d;

  static String _randomHex() {
    final random = Random.secure();
    return List<String>.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}

/// The limits for a message to [model] (`directAttachmentLimits`), as the
/// phone reads them; null for a model that is not a Direct one on this
/// device.
DirectAttachmentLimits? directLimitsFor(
  ProviderContainer container,
  Model model,
) {
  final binding = container.read(directModelRegistryProvider).resolve(model);
  if (binding == null || binding.source != DirectModelSource.device) {
    return null;
  }
  return directAttachmentLimits(
    images: model.isMultimodal == true,
    pdfInput: model.capabilities?['pdf_input'] == true,
    maxImages: effectiveDirectMaxImagesPerRequest(
      adapterKey: binding.adapterKey,
      configured: container.read(directMaxImagesPerRequestProvider),
    ),
  );
}

/// A Direct turn's held files, as the core's send takes them.
final class DirectTurnFiles {
  const DirectTurnFiles({required this.attachmentIds, required this.states});

  final List<String> attachmentIds;
  final List<FileUploadState> states;
}

final class _Held {
  _Held({
    required this.file,
    required this.name,
    required this.size,
    required this.imageType,
    required this.pdf,
    required this.modelId,
    required this.chatId,
    required this.account,
    this.key,
    this.sequence = 0,
  });

  final File file;
  final String name;
  final int size;
  final String? imageType;

  /// A PDF the model reads itself (`direct-openrouter-pdf:`).
  final bool pdf;

  /// What it was accepted for: the model (a Direct model's id names its
  /// connection), the chat (null: a new one) and the account in charge.
  final String modelId;
  String? chatId;
  final AccountScope account;
  final String? key;
  final int sequence;

  /// For one of a new chat: the chats made since ([DirectFilesService.chatMade]).
  final madeSince = <String>{};
}
