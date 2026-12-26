import 'dart:typed_data';

import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart'
    show libreChatUploadedFilesProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider, libreChatApiServiceProvider;
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_attachment_upload.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:riverpod/riverpod.dart';

/// A file for a message to a LibreChat model, sent at once to the LibreChat
/// server of the account in use (`/librechat-files`), as the phone sends it.
/// The server's record is kept for the turn that names it: a turn reads it
/// from the same container, whichever chat's scope it runs in.
final class LibreChatFilesService {
  LibreChatFilesService(this._container, {required this.resolveModel});

  final ProviderContainer _container;

  /// The model a message goes to, by its id, as `turns.send` reads it.
  final Future<Model> Function(String id) resolveModel;

  /// The LibreChat account in use: a request is judged against the one in
  /// use as it began.
  String? accountNow() => _container.read(activeLibreChatAccountProvider)?.id;

  /// The account's API and the model's LibreChat target, for a file sent
  /// for [modelId] under [account]. Refused for a model whose files do not
  /// go to LibreChat, and once another account is in use.
  Future<({LibreChatApiService api, LibreChatTarget target})> targetFor(
    String modelId, {
    required String? account,
  }) async {
    final model = await resolveModel(modelId);
    final target = libreChatTargetOf(model);
    if (target == null) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'notLibreChat'},
        debugMessage: 'this model\'s files do not go to LibreChat',
      );
    }
    _sameAccount(account);
    final api = _container.read(libreChatApiServiceProvider);
    if (api == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'sign in to LibreChat before attaching',
      );
    }
    return (api: api, target: target);
  }

  /// The largest file [api]'s server takes.
  Future<int> limitOf(LibreChatApiService api) =>
      libreChatServerFileSizeLimit(api);

  /// Sends [bytes] to [target]'s server, judged against [limit], and keeps
  /// its record for the turn, unless another account came into use
  /// meanwhile: then nothing is sent, or the request on its way is
  /// cancelled. A copy the server took before that cannot be removed from
  /// here (the last account's client goes with it); no turn names it.
  Future<UploadedFile> upload({
    required LibreChatApiService api,
    required LibreChatTarget target,
    required String? account,
    required int limit,
    required String name,
    required Uint8List bytes,
    String? contentType,
  }) async {
    final type = contentType ?? libreChatMimeType(name);
    final cancel = CancelToken();
    final watch = _container.listen<String?>(
      activeLibreChatAccountProvider.select((active) => active?.id),
      (_, now) {
        if (now != account) cancel.cancel('the LibreChat account changed');
      },
    );
    final Map<String, dynamic> record;
    try {
      // Checked last before the bytes leave.
      _sameAccount(account);
      record = await uploadLibreChatAttachment(
        api: api,
        target: target,
        bytes: bytes,
        name: name,
        mimeType: type,
        imageSize: (type?.startsWith('image/') ?? false)
            ? libreChatImageSize(bytes)
            : null,
        cancelToken: cancel,
        limit: limit,
      );
    } on Object {
      // Failed because the account went (its client with it): said so.
      _sameAccount(account);
      rethrow;
    } finally {
      watch.close();
    }
    // The record is the uploading account's; another account in use never
    // gets it.
    _sameAccount(account);
    _container.read(libreChatUploadedFilesProvider.notifier).record(record);
    return UploadedFile(
      id: record['file_id'] as String,
      name: name,
      size: bytes.length,
      contentType: type,
    );
  }

  /// Lets go of the LibreChat copies of [ids] that a message did not send
  /// (removed, emptied unsent, or answered too late): deleted on the server
  /// of the account in use, and then forgotten. One that could not be deleted
  /// throws and keeps its record, for the caller to try again. An id with no
  /// record here is none of these: sent already, the last daemon's, or
  /// another account's, whose copy cannot be reached once that account is no
  /// longer in use.
  Future<void> release(Iterable<String> ids) async {
    final held = _container.read(libreChatUploadedFilesProvider);
    final records = <Map<String, dynamic>>[
      for (final id in ids.toSet()) ?held[id],
    ];
    if (records.isEmpty) return;
    final api = _container.read(libreChatApiServiceProvider);
    if (api == null) return;
    try {
      await api.deleteFiles(records);
    } on Object catch (error, stack) {
      DebugLogger.error(
        'release-failed',
        scope: 'librechat/files',
        error: error,
        stackTrace: stack,
      );
      rethrow;
    }
    _container.read(libreChatUploadedFilesProvider.notifier).forget(<String>[
      for (final r in records) r['file_id'] as String,
    ]);
  }

  void _sameAccount(String? account) {
    if (account == null || account != accountNow()) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the LibreChat account changed during the upload',
      );
    }
  }
}
