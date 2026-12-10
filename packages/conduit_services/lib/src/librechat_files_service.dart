import 'dart:typed_data';

import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart'
    show libreChatUploadedFilesProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider, libreChatApiServiceProvider;
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_attachment_upload.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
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

  /// Sends [bytes] to [target]'s server and keeps its record for the turn,
  /// unless another account came into use meanwhile.
  Future<UploadedFile> upload({
    required LibreChatApiService api,
    required LibreChatTarget target,
    required String? account,
    required String name,
    required Uint8List bytes,
    String? contentType,
  }) async {
    final type = contentType ?? libreChatMimeType(name);
    final Map<String, dynamic> record;
    try {
      record = await uploadLibreChatAttachment(
        api: api,
        target: target,
        bytes: bytes,
        name: name,
        mimeType: type,
        imageSize: (type?.startsWith('image/') ?? false)
            ? libreChatImageSize(bytes)
            : null,
      );
    } on Object {
      // Failed because the account went (its client with it): said so.
      _sameAccount(account);
      rethrow;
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

  void _sameAccount(String? account) {
    if (account == null || account != accountNow()) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the LibreChat account changed during the upload',
      );
    }
  }
}
