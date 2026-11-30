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
    show kHermesLocalDocumentIdPrefix, kHermesMaxDecodedImageBytes;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_service.dart'
    show kHermesMaxLocalDocumentBytes;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'hermes_connection.dart';
import 'settled.dart';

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
  HermesFilesService(this._container, {required HermesConnectionKey connection})
    : _connection = connection;

  final ProviderContainer _container;
  final HermesConnectionKey _connection;

  /// Ids this service gives out: the core's prefix for a document read from
  /// this device, so a turn sends them as the phone's.
  static const String _prefix = '${kHermesLocalDocumentIdPrefix}held-';

  /// The most held at once: a draft given back after a failed send keeps
  /// its files, and nothing else frees them before the message goes.
  static const int maxHeldBytes = 256 * 1024 * 1024;

  /// The largest file held: a document's limit, above an image's.
  static const int largestFile = kHermesMaxLocalDocumentBytes;

  /// Whether [id] names a file held here (never an Open WebUI file).
  static bool holds(String id) => id.startsWith(_prefix);

  final Map<String, _Held> _held = <String, _Held>{};
  Directory? _folder;
  bool _disposed = false;

  int get _heldBytes => _held.values.fold(0, (sum, held) => sum + held.size);

  /// The Hermes connection in use, once it says it takes files; refused
  /// while it takes none (the API server, an older gateway).
  Future<String> requireGateway() async {
    final connection = _connection.current;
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
    _connection.stillCurrent(connection);
    if (!hermesConnectionTakesFiles(
      _container.read(hermesConfigProvider),
      capabilities,
    )) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'this Hermes connection takes no files',
      );
    }
    return connection;
  }

  /// Holds [bytes] for the next message to the Hermes connection in use.
  /// Refused while that connection takes no files (the API server, an older
  /// gateway), and past the limits the core sends a Hermes turn with: an
  /// image of 6 MB, a document of 8 MB.
  Future<UploadedFile> hold({
    required String name,
    required Uint8List bytes,
    String? contentType,
  }) async {
    final connection = await requireGateway();
    if (bytes.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'Hermes attachments cannot be empty',
      );
    }
    final image = _imageType(name, contentType);
    final limit = image != null
        ? kHermesMaxDecodedImageBytes
        : kHermesMaxLocalDocumentBytes;
    if (bytes.length > limit) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'limit': '$limit'},
        debugMessage: 'larger than Hermes takes (${limit ~/ (1024 * 1024)} MB)',
      );
    }
    if (image == null && _isPdf(name, contentType) && !_pdfMagic(bytes)) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'this attachment is not a valid PDF document',
      );
    }
    if (_heldBytes + bytes.length > maxHeldBytes) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'too many files are waiting to go to Hermes',
      );
    }
    if (_disposed) {
      throw const RpcError(
        code: ConduitErrorCodes.daemonUnavailable,
        debugMessage: 'stopping',
      );
    }
    final key = _randomHex();
    final id = '$_prefix$key';
    final folder = _folder ??= await Directory.systemTemp.createTemp(
      'conduit-hermes-files-',
    );
    final file = File('${folder.path}${Platform.pathSeparator}$key');
    await file.writeAsBytes(bytes, flush: true);
    _held[id] = _Held(
      file: file,
      name: name,
      size: bytes.length,
      imageType: image,
      connection: connection,
    );
    return UploadedFile(
      id: id,
      name: name,
      size: bytes.length,
      contentType: image ?? contentType,
    );
  }

  /// What a turn to a Hermes agent sends for [fileIds], as the core takes a
  /// phone's: the attachment ids, and the files they were read from. Every
  /// held id must still be held, for the connection in use.
  Future<HermesTurnFiles> forTurn(List<String> fileIds) async {
    final ids = <String>[];
    final states = <FileUploadState>[];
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
      _connection.stillCurrent(held.connection);
      final image = held.imageType;
      final String attachmentId;
      if (image != null) {
        attachmentId =
            'data:$image;base64,${base64Encode(await held.file.readAsBytes())}';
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
    return HermesTurnFiles(attachmentIds: ids, states: states);
  }

  /// Lets go of [fileIds] once their message has gone.
  void release(Iterable<String> fileIds) {
    for (final id in fileIds) {
      final held = _held.remove(id);
      if (held != null) unawaited(_delete(held.file));
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _held.clear();
    final folder = _folder;
    _folder = null;
    if (folder != null) {
      try {
        await folder.delete(recursive: true);
      } on FileSystemException {
        // Gone already, or the system's temporary folder is cleared later.
      }
    }
  }

  static Future<void> _delete(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // Gone already.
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
  const HermesTurnFiles({required this.attachmentIds, required this.states});

  final List<String> attachmentIds;
  final List<FileUploadState> states;
}

final class _Held {
  const _Held({
    required this.file,
    required this.name,
    required this.size,
    required this.imageType,
    required this.connection,
  });

  final File file;
  final String name;
  final int size;

  /// The image's type, for an image.
  final String? imageType;

  /// The Hermes connection it was held for.
  final String connection;
}
