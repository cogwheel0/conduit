import 'package:conduit_core/auth/sign_in_failure.dart' show isOpenWebUiError;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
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
/// own to that server. Throws, for a link to such a file alone,
/// [OpenWebUiAccountChangedException] once another account is in charge than
/// the message's, or this one is signed out or being signed in or out;
/// [OpenWebUiNotConnectedException] when it has no client; and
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
  final inCharge = server?.id == accountId;

  var id = inCharge
      ? openWebUiLinkedFileId(url, serverUrls: [server!.url])
      : null;
  if (id == null) {
    final saved = await savedOpenWebUiAddresses(ref, accountId);
    // A path names a file of an account that is gone, too, whatever address
    // it is read against. A link in full is any site's there, also one to the
    // server in use.
    final path = switch (Uri.tryParse(url.trim())) {
      final uri? => !uri.hasScheme && !uri.hasAuthority,
      null => false,
    };
    id = openWebUiLinkedFileId(
      url,
      serverUrls: saved.isEmpty && path && server != null
          ? [server.url]
          : saved,
    );
  }
  void requireSession() {
    if (!identical(session, ref.read(openWebUiAuthSessionEpochProvider))) {
      throw const OpenWebUiAccountChangedException();
    }
  }

  if (id == null) return null;
  requireSession();
  if (!inCharge) throw const OpenWebUiAccountChangedException();
  // The client outlives a sign-out: asked for nobody, the server refuses every
  // file. A session refused but kept for Retry is still an account's.
  if (!(ref.read(isAuthenticatedProvider2) as bool) &&
      (ref.read(isAuthLoadingProvider2) as bool ||
          ref.read(authTokenProvider3) == null)) {
    throw const OpenWebUiAccountChangedException();
  }
  final fileId = id;
  final Map<String, dynamic> record;
  try {
    record = await sendAuthorizedInOpenWebUiSession(ref, session, (api, auth) {
      // In a switch the next account's client can come before its session.
      if (api.serverConfig.id != accountId) {
        throw const OpenWebUiAccountChangedException();
      }
      return api.getFileInfo(fileId, authSnapshot: auth);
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
