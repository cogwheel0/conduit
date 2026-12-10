import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart'
    show FileUploadState, FileUploadStatus;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show attachmentRouteForChat;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show loadConversationProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'settled.dart';

/// Implements `POST /direct-files`: a Direct (or Apple) model's files from
/// this computer, held here until their message goes, then carried by the
/// model's own request. Nothing here talks to a server.
///
/// The core decides whether the chat's files go to this device
/// ([attachmentRouteForChat]) and whether one file may go with the message
/// ([directFileVerdict]); this keeps the bytes in a folder of this process's
/// own and, at send ([forTurn]), names them as the phone's tray does: a
/// document's file for its text (`direct-local:`), a PDF for a model that
/// reads PDFs (`direct-openrouter-pdf:`), an image inline.
final class DirectFilesService {
  DirectFilesService(this._container, {required this.resolveModel});

  final ProviderContainer _container;

  /// The model a message goes to, by its id, as `turns.send` finds it.
  final Future<Model> Function(String id) resolveModel;

  /// The chat [chatId] names, as the core reads it; null for a new chat or
  /// one that cannot be read (its files then follow a new chat's rule).
  Future<Conversation?> chatOf(String? chatId) async {
    if (chatId == null) return null;
    try {
      return await readSettled(
        _container,
        loadConversationProvider(chatId).future,
      );
    } on Object {
      return null;
    }
  }

  static const String _token = 'held-';

  /// Ids this service gives out: the core's prefix for a document read from
  /// this device, so a turn sends them as the phone's.
  static const String _prefix = '$kDirectLocalDocumentAttachmentPrefix$_token';

  /// Whether [id] names a file held here (never an Open WebUI file).
  static bool holds(String id) => id.startsWith(_prefix);

  /// The largest file held: a message's whole image budget.
  static const int largestFile = kDirectMaxDecodedImageBytes;

  /// The most held at once: one message at every limit.
  static const int maxHeldBytes =
      kDirectMaxDecodedImageBytes +
      kDirectMaxLocalDocuments * kDirectMaxLocalDocumentBytes;

  final Map<String, _Held> _held = <String, _Held>{};

  /// Files let go whose deletion has not finished, with their sizes.
  final Map<String, int> _undeleted = <String, int>{};
  int _reserved = 0;
  int _reading = 0;
  Future<Directory>? _folder;
  final Set<Future<void>> _writing = <Future<void>>{};
  bool _disposed = false;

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
    debugMessage: 'a newer copy of this file is held',
  );

  /// The limits for a message to [model] ([directLimitsFor]).
  DirectAttachmentLimits? limitsFor(Model model) =>
      directLimitsFor(_container, model);

  /// Holds [bytes] for the next message to [model] in [chat] (null: a new
  /// chat), beside [others] already attached to it. Refused unless the core
  /// sends the chat's files to this device, and past the core's limits.
  ///
  /// [key] names the composer's file and [sequence] this try of it: one copy
  /// is held per key, the newest; an older try finishing late is not kept.
  Future<UploadedFile> hold({
    required String name,
    required Uint8List bytes,
    required Model model,
    required Conversation? chat,
    List<DirectTrayFile> others = const <DirectTrayFile>[],
    String? contentType,
    String? key,
    int sequence = 0,
  }) async {
    if (_disposed) throw _stopping;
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
    if (key != null &&
        _held.values.any(
          (held) => held.key == key && held.sequence > sequence,
        )) {
      throw _newer;
    }
    // The copies this one replaces go first: their room is free only once
    // their files are.
    await Future.wait([
      for (final entry in _held.entries.toList())
        if (key != null && entry.value.key == key) _letGo(entry.key),
    ]);
    if (_disposed) throw _stopping;
    if (_heldBytes + bytes.length > maxHeldBytes) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'reason': 'tooManyHeld'},
        debugMessage: 'too many files are waiting on this computer',
      );
    }
    _reserved += bytes.length;
    final written = Completer<void>();
    _writing.add(written.future);
    File? file;
    try {
      final stem = _randomHex();
      final folder = await (_folder ??= _makeFolder());
      if (_disposed) throw _stopping;
      file = File('${folder.path}${Platform.pathSeparator}$stem');
      await file.writeAsBytes(bytes, flush: true);
      if (_disposed) throw _stopping;
      if (key != null &&
          _held.values.any(
            (held) => held.key == key && held.sequence > sequence,
          )) {
        throw _newer;
      }
      final id = '$_prefix$stem';
      _held[id] = _Held(
        file: file,
        name: name,
        size: bytes.length,
        imageType: image,
        pdf: verdict.kind == DirectFileKind.openRouterPdf,
        key: key,
        sequence: sequence,
      );
      file = null;
      return UploadedFile(
        id: id,
        name: name,
        size: bytes.length,
        contentType: image ?? contentType,
      );
    } finally {
      if (file != null) _undeleted[file.path] = bytes.length;
      _reserved -= bytes.length;
      if (file != null) await _delete(file);
      _writing.remove(written.future);
      written.complete();
    }
  }

  static RpcError _refused(DirectAttachmentRefusal refusal, int? limit) =>
      RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{
          'reason': refusal.name,
          if (limit != null) 'limit': '$limit',
        },
        debugMessage: refusal.message(limit: limit),
      );

  Future<Directory> _makeFolder() async {
    try {
      return await Directory.systemTemp.createTemp('conduit-direct-files-');
    } on Object {
      _folder = null;
      rethrow;
    }
  }

  /// What a turn to a Direct model sends for [fileIds], as the core takes the
  /// phone's tray: the attachment ids and the files they are read from. Every
  /// held id must still be held.
  Future<DirectTurnFiles> forTurn(List<String> fileIds) async {
    final ids = <String>[];
    final states = <FileUploadState>[];
    for (final id in fileIds) {
      final held = _held[id];
      if (held == null) {
        if (holds(id)) {
          throw const RpcError(
            code: ConduitErrorCodes.notFound,
            debugMessage: 'a file held on this computer is no longer here',
          );
        }
        ids.add(id);
        continue;
      }
      final image = held.imageType;
      final String attachmentId;
      if (image != null) {
        final bytes = await held.file.readAsBytes();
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
    return DirectTurnFiles(attachmentIds: ids, states: states);
  }

  /// Lets go of [fileIds]: sent, removed, or no longer wanted. They stop
  /// being held at once; the future ends when their files are gone.
  Future<void> release(Iterable<String> fileIds) =>
      Future.wait(<Future<void>>[for (final id in fileIds) _letGo(id)]);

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
    await Future.wait(_writing.toList());
    _held.clear();
    _undeleted.clear();
    final folder = _folder;
    _folder = null;
    if (folder != null) {
      try {
        await (await folder).delete(recursive: true);
      } on Object {
        // Never made, gone already, or the system's temporary folder is
        // cleared later.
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
  const _Held({
    required this.file,
    required this.name,
    required this.size,
    required this.imageType,
    required this.pdf,
    this.key,
    this.sequence = 0,
  });

  final File file;
  final String name;
  final int size;
  final String? imageType;

  /// A PDF the model reads itself (`direct-openrouter-pdf:`).
  final bool pdf;
  final String? key;
  final int sequence;
}
