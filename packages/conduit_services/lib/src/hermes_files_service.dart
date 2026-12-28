import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/composer/composer_availability.dart'
    show hermesConnectionTakesFiles;
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart'
    show FileUploadState, FileUploadStatus;
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart'
    show
        kHermesLocalDocumentIdPrefix,
        kHermesMaxAttachmentBytes,
        kHermesMaxDecodedImageBytes;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_service.dart'
    show kHermesMaxAggregateLocalDocumentBytes;
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'held_files_folder.dart';
import 'settled.dart';
import 'turns_service.dart' show OpenChatSend;

/// The Hermes connection a file is held for, by its identity
/// ([hermesConnectionIdentity]): a client built again for the same
/// connection keeps it.
typedef HermesFilesGateway = ({String connection});

/// Implements `POST /hermes-files`: a Hermes chat's files and images from
/// this computer, held here until their message goes to the gateway.
///
/// Open WebUI never sees them. Nothing here talks to a server: the bytes
/// wait in a folder of this process's own, and only a turn to a Hermes
/// agent over the connection they were held for reads them
/// ([forTurn]), as the phone's own files: a local file for each
/// document (`file.attach`), a data URL for each image
/// (`image.attach_bytes`). The core sends them with the message.
final class HermesFilesService {
  HermesFilesService(this._container, {Directory? root})
    : _folders = HeldFilesFolders('conduit-hermes-files-', root: root);

  final ProviderContainer _container;

  final HeldFilesFolders _folders;

  /// The identity of the Hermes connection in use, or null with none.
  String? get _current {
    final service = _container.read(hermesApiServiceProvider);
    return service == null ? null : hermesConnectionIdentity(service.config);
  }

  /// Refuses work for [connection] once another is in use.
  void _stillCurrent(String connection) {
    if (_current != connection) throw _changed;
  }

  /// Ids this service gives out: the core's prefix for a document read from
  /// this device, so a turn sends them as the phone's.
  static const String _prefix = '${kHermesLocalDocumentIdPrefix}held-';

  /// The most held at once: one message at every limit. A draft given back
  /// after a failed send keeps its files, and nothing else frees them
  /// before the message goes.
  static const int maxHeldBytes =
      kHermesMaxDecodedImageBytes + kHermesMaxAggregateLocalDocumentBytes;

  /// The largest file held: Hermes' cap on one file or image.
  static const int largestFile = kHermesMaxAttachmentBytes;

  /// The refusal of the file [name], over [largestFile].
  static RpcError tooLarge(String name) => OpenChatSend.fileRefused(
    FileRefusal.over(FileRefusalReason.fileTooLarge, largestFile, name: name),
  );

  /// Whether [id] names a file held here (never an Open WebUI file).
  static bool holds(String id) => id.startsWith(_prefix);

  final Map<String, _Held> _held = <String, _Held>{};

  /// Files let go but not yet deleted, or whose deletion failed, with their
  /// sizes: still on disk, so still counted, until they are gone (or go
  /// with the folder).
  final Map<String, int> _undeleted = <String, int>{};

  /// Bytes of holds still being written.
  int _reserved = 0;

  /// One folder for every hold, made by the first.
  Future<HeldFilesFolder>? _folder;

  /// Holds still being written: [dispose] waits for them.
  final Set<Future<void>> _writing = <Future<void>>{};
  bool _disposed = false;

  int get _heldBytes =>
      _held.values.fold<int>(0, (sum, held) => sum + held.size) +
      _undeleted.values.fold<int>(0, (sum, size) => sum + size) +
      _reserved;

  /// No connection's address, profile or identity goes into an error.
  static const RpcError _changed = RpcError(
    code: ConduitErrorCodes.sessionExpired,
    debugMessage: 'the Hermes connection changed',
  );

  static const RpcError _newer = RpcError(
    code: ConduitErrorCodes.conflict,
    debugMessage: 'a newer copy of this file is held',
  );

  /// The newest try held for each key, kept after its copy is sent so a
  /// late older try is not kept under an id no composer names. Forgotten
  /// with the connection, and past [_maxFences] keys, the oldest first.
  final Map<String, ({String connection, int sequence})> _fences =
      <String, ({String connection, int sequence})>{};

  static const int _maxFences = 1024;

  /// Whether a copy of [key] from this try or a later one was held.
  bool _superseded(String? key, int sequence) =>
      key != null && (_fences[key]?.sequence ?? -1) >= sequence;

  /// Bytes of bodies `/hermes-files` is still reading ([startRead]).
  int _reading = 0;

  /// Room for a body of [bytes] still to be read, alongside the others
  /// being read: false once they would pass [maxHeldBytes]. [endRead]
  /// gives it back.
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

  /// The Hermes connection in use, once it says it takes files; refused
  /// while it takes none (the API server, an older gateway).
  Future<HermesFilesGateway> requireGateway() async {
    final connection = _current;
    HermesCapabilities? capabilities;
    if (_container.read(hermesConfigProvider).mode ==
        HermesBackendMode.desktopGateway) {
      // Asked of the gateway once it is connected: whether it stages files.
      try {
        capabilities = await readSettled(
          _container,
          hermesCapabilitiesProvider.future,
        );
      } on Object {
        // Refused below.
      }
    }
    if (connection != null) _stillCurrent(connection);
    if (connection == null ||
        hermesConnectionTakesFiles(
              _container.read(hermesConfigProvider),
              capabilities,
            ) !=
            true) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'this Hermes connection takes no files',
      );
    }
    return (connection: connection);
  }

  /// Holds [bytes] for the next message to [gateway] (asked here when not
  /// given). Refused while the connection takes no files, once it is
  /// another, and past the limits the core sends a Hermes turn with.
  ///
  /// [key] names the composer's file, [sequence] this try of it: one copy
  /// is held per key, the newest. A newer try lets the older copies go
  /// before it is counted (a copy that cannot be deleted keeps counting),
  /// and an older one finishing late, even after the newer copy was sent,
  /// is not kept, so no copy is left that the composer cannot name.
  Future<UploadedFile> hold({
    required String name,
    required Uint8List bytes,
    String? contentType,
    HermesFilesGateway? gateway,
    String? key,
    int sequence = 0,
  }) async {
    if (_disposed) throw _stopping;
    final held = gateway ?? await requireGateway();
    // Asked again after every wait, before anything is changed: a hold for
    // a connection no longer in use, or a try a newer one replaced, ends
    // touching nothing.
    void stillWanted() {
      if (_disposed) throw _stopping;
      _stillCurrent(held.connection);
      if (_superseded(key, sequence)) throw _newer;
    }

    stillWanted();
    // Files held for another connection are never sent: they go, and stop
    // counting, before this one is counted.
    await Future.wait([
      for (final entry in _held.entries.toList())
        if (entry.value.gateway.connection != held.connection)
          _letGo(entry.key),
    ]);
    stillWanted();
    _fences.removeWhere((_, fence) => fence.connection != held.connection);
    if (bytes.isEmpty) {
      throw OpenChatSend.fileRefused(
        FileRefusal(FileRefusalReason.fileEmpty, name: name),
      );
    }
    final image = _imageType(name, contentType);
    if (bytes.length > largestFile) throw tooLarge(name);
    if (image == null && _isPdf(name, contentType) && !_pdfMagic(bytes)) {
      throw OpenChatSend.fileRefused(
        FileRefusal(FileRefusalReason.fileUnreadable, name: name),
      );
    }
    // The copies this one replaces go first: their room is free only once
    // their files are.
    await Future.wait([
      for (final entry in _held.entries.toList())
        if (key != null && entry.value.key == key) _letGo(entry.key),
    ]);
    stillWanted();
    // Counted before the next wait, so holds written together keep to it.
    if (_heldBytes + bytes.length > maxHeldBytes) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'too many files are waiting to go to Hermes',
      );
    }
    _reserved += bytes.length;
    final written = Completer<void>();
    _writing.add(written.future);
    File? file;
    try {
      final stem = _randomHex();
      final folder = await (_folder ??= _makeFolder());
      stillWanted();
      file = File('${folder.directory.path}${Platform.pathSeparator}$stem');
      await file.writeAsBytes(bytes, flush: true);
      stillWanted();
      final id = '$_prefix$stem';
      final older = [
        for (final entry in _held.entries)
          if (key != null && entry.value.key == key) entry.key,
      ];
      _held[id] = _Held(
        file: file,
        name: name,
        size: bytes.length,
        imageType: image,
        gateway: held,
        key: key,
        sequence: sequence,
      );
      file = null;
      if (key != null) {
        _fences.remove(key);
        _fences[key] = (connection: held.connection, sequence: sequence);
        if (_fences.length > _maxFences) _fences.remove(_fences.keys.first);
      }
      // Answered once the copies held meanwhile by older tries are gone.
      await Future.wait([for (final old in older) _letGo(old)]);
      return UploadedFile(
        id: id,
        name: name,
        size: bytes.length,
        contentType: image ?? contentType,
      );
    } finally {
      // Not held: a partly written or stale file goes, counted until it has.
      if (file != null) _undeleted[file.path] = bytes.length;
      _reserved -= bytes.length;
      if (file != null) await _delete(file);
      _writing.remove(written.future);
      written.complete();
    }
  }

  Future<HeldFilesFolder> _makeFolder() async {
    try {
      return await _folders.make();
    } on Object {
      _folder = null;
      rethrow;
    }
  }

  /// Deletes what runs that ended without [dispose] left: begun by the host
  /// as it starts, and finished before this service makes its own folder.
  Future<void> sweepLeftovers() => _folders.sweepLeftovers();

  /// What a turn to a Hermes agent sends for [fileIds], as the core takes a
  /// phone's: the attachment ids, the files they were read from, and the
  /// Hermes service they go through. Every held id must still be held, for
  /// the connection in use, after every read.
  Future<HermesTurnFiles> forTurn(List<String> fileIds) async {
    final ids = <String>[];
    final states = <FileUploadState>[];
    HermesFilesGateway? gateway;
    for (final id in fileIds) {
      final held = _held[id];
      if (held == null) {
        if (holds(id)) {
          throw const RpcError(
            code: ConduitErrorCodes.notFound,
            debugMessage: 'a file held for Hermes is no longer here',
          );
        }
        ids.add(id);
        continue;
      }
      _stillCurrent(held.gateway.connection);
      gateway ??= held.gateway;
      final image = held.imageType;
      final String attachmentId;
      if (image != null) {
        final bytes = await held.file.readAsBytes();
        _stillCurrent(held.gateway.connection);
        attachmentId = 'data:$image;base64,${base64Encode(bytes)}';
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
    return HermesTurnFiles(
      attachmentIds: ids,
      states: states,
      hermesConnection: gateway?.connection,
    );
  }

  /// Lets go of [fileIds] once their message has gone. They stop being held
  /// at once; the future ends when their files are gone.
  Future<void> release(Iterable<String> fileIds) =>
      Future.wait(<Future<void>>[for (final id in fileIds) _letGo(id)]);

  /// Stops holding [id]: its bytes count until its file is gone.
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
    _fences.clear();
    final folder = _folder;
    _folder = null;
    if (folder != null) {
      try {
        await (await folder).delete();
      } on Object {
        // Never made, gone already, or left for the next run's sweep.
      }
    }
  }

  /// Deletes [file], counted in [_undeleted] meanwhile: it stops counting
  /// once it is gone, and stays counted (removed with the folder) when it
  /// cannot be deleted.
  Future<void> _delete(File file) async {
    try {
      await file.delete();
      _undeleted.remove(file.path);
    } on PathNotFoundException {
      _undeleted.remove(file.path);
    } on FileSystemException {
      // Still on disk.
    }
  }

  /// The image type the gateway's `image.attach_bytes` takes for a file,
  /// or null for a document.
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

  /// As the core names a PDF it sends (`application/pdf` by its name).
  static bool _isPdf(String name, String? contentType) =>
      name.toLowerCase().endsWith('.pdf') ||
      contentType?.split(';').first.trim().toLowerCase() == 'application/pdf';

  static bool _pdfMagic(Uint8List bytes) =>
      bytes.length >= 5 &&
      bytes[0] == 0x25 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x44 &&
      bytes[3] == 0x46 &&
      bytes[4] == 0x2d;

  static const Set<String> _imageTypes = <String>{
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
  };

  static String _randomHex() {
    final random = Random.secure();
    return List<String>.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}

/// A Hermes turn's attachments, as the core's send takes them.
final class HermesTurnFiles {
  const HermesTurnFiles({
    required this.attachmentIds,
    required this.states,
    this.hermesConnection,
  });

  final List<String> attachmentIds;
  final List<FileUploadState> states;

  /// The identity of the Hermes connection the held files go through, when
  /// any are held ([hermesConnectionIdentity]).
  final String? hermesConnection;
}

final class _Held {
  const _Held({
    required this.file,
    required this.name,
    required this.size,
    required this.imageType,
    required this.gateway,
    this.key,
    this.sequence = 0,
  });

  final File file;
  final String name;
  final int size;

  /// The image's type, for an image.
  final String? imageType;

  /// The Hermes connection it was held for.
  final HermesFilesGateway gateway;

  /// The composer's file it is a copy of, and which try ([hold]).
  final String? key;
  final int sequence;
}
