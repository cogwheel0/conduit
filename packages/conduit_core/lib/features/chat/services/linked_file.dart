import 'package:conduit_core/auth/sign_in_failure.dart' show isOpenWebUiError;
import 'package:conduit_core/features/channels/utils/channel_link_target.dart'
    show savedOpenWebUiAddresses;
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/openwebui_file_link.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

/// The file a link names is not there for this account: deleted, or not open
/// to it.
final class LinkedFileUnavailableException implements Exception {
  const LinkedFileUnavailableException();

  @override
  String toString() => 'The linked file is not available';
}

/// A file a link names, by the server's own record of it: [name] as it shows
/// it, and [type] when it gives one.
typedef LinkedFile = ({String id, String name, bool image, String? type});

/// The file on the server of account [accountId] that a link clicked in a
/// message there names; null for a link that opens as any other
/// ([openWebUiLinkedFileId]).
///
/// Only the file's id is taken from the link, into a request of this app's
/// own to that server. Throws [OpenWebUiAccountChangedException] once another
/// account is in charge than the message's, and
/// [LinkedFileUnavailableException] when the server says that the account has
/// no such file.
Future<LinkedFile?> readLinkedFile(
  dynamic ref,
  String url, {
  required String accountId,
}) async {
  if (ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat ||
      !url.contains('/api/v1/files/')) {
    return null;
  }
  final Object session = ref.read(openWebUiAuthSessionEpochProvider);
  final api = ref.read(apiServiceProvider) as ApiService?;
  final AsyncValue<ServerConfig?> active = ref.read(activeServerProvider);
  final server = api?.serverConfig ?? active.value;
  if (server?.id != accountId) throw const OpenWebUiAccountChangedException();

  final id =
      openWebUiLinkedFileId(url, serverUrls: [server!.url]) ??
      openWebUiLinkedFileId(
        url,
        serverUrls: await savedOpenWebUiAddresses(ref, accountId),
      );
  void requireSession() {
    if (!identical(session, ref.read(openWebUiAuthSessionEpochProvider))) {
      throw const OpenWebUiAccountChangedException();
    }
  }

  requireSession();
  if (id == null) return null;
  final Map<String, dynamic> record;
  try {
    record = await sendAuthorizedInOpenWebUiSession(ref, session, (api, auth) {
      // In a switch the next account's client can come before its session.
      if (api.serverConfig.id != accountId) {
        throw const OpenWebUiAccountChangedException();
      }
      return api.getFileInfo(id, authSnapshot: auth);
    });
  } on DioException catch (error) {
    requireSession();
    // A 404 of a proxy's own says nothing of the file.
    if (const {403, 404}.contains(error.response?.statusCode) &&
        isOpenWebUiError(error.response)) {
      throw const LinkedFileUnavailableException();
    }
    rethrow;
  }
  requireSession();
  final file = FileInfo.fromJson({
    ...record,
    'id': id,
    'filename': record['filename'] ?? '',
  });
  return (
    id: id,
    name: file.displayName.isEmpty ? id : file.displayName,
    image: isImageFileRecord(record),
    type: file.mimeType.isEmpty ? null : file.mimeType,
  );
}
