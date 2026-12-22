import 'package:conduit/core/services/haptic_service.dart';
import 'package:conduit/features/notes/utils/note_file_download.dart'
    show kNoteFileShareMaxBytes;
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/utils/external_link_launcher.dart';
import 'package:conduit/shared/utils/server_file_share.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/network/openwebui_file_link.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../widgets/enhanced_image_attachment.dart';

/// Opens a link tapped in a message Open WebUI holds. One to a file on the
/// account's own server opens as that file does when attached: an image in
/// the viewer, any other shared, read as the account in use at the tap
/// ([sendAuthorizedInOpenWebUiSession]). Any other link goes to [launchExternalLink].
Future<void> openMessageLink(
  BuildContext context,
  WidgetRef ref,
  String url, {
  required String scope,
}) async {
  final api = ref.read(apiServiceProvider);
  if (api == null || !url.contains('/api/v1/files/')) {
    await launchExternalLink(url, scope: scope);
    return;
  }

  final session = ref.read(openWebUiAuthSessionEpochProvider);
  final shareOrigin = shareOriginOf(context);
  // Another address of the same server is the same session.
  bool stillOpen() =>
      context.mounted &&
      identical(ref.read(openWebUiAuthSessionEpochProvider), session);

  final fileId =
      openWebUiLinkedFileId(url, serverUrls: [api.serverConfig.url]) ??
      openWebUiLinkedFileId(url, serverUrls: await _savedAddresses(ref, api));
  if (!context.mounted || !stillOpen()) return;
  if (fileId == null) {
    await launchExternalLink(url, scope: scope);
    return;
  }

  ConduitHaptics.mediumImpact();
  try {
    final info = await sendAuthorizedInOpenWebUiSession(
      ref,
      session,
      (api, auth) => api.getFileInfo(fileId, authSnapshot: auth),
    );
    if (!context.mounted || !stillOpen()) return;
    // As the server names it in a download: the name it shows, else the
    // stored one.
    final file = FileInfo.fromJson({
      ...info,
      'id': fileId,
      'filename': info['filename'] ?? '',
    });
    Future<String> read() => sendAuthorizedInOpenWebUiSession(
      ref,
      session,
      (api, auth) => api.getFileContent(
        fileId,
        authSnapshot: auth,
        maxBytes: kNoteFileShareMaxBytes,
      ),
    );
    if (isImageFileRecord(info)) {
      final content = await read();
      if (!context.mounted || !stillOpen()) return;
      await showImageFile(
        context,
        fileId: fileId,
        content: content,
        isSvg: file.mimeType.contains('svg') || file.extension == '.svg',
        stillOpen: stillOpen,
      );
      return;
    }
    await shareServerFile(
      read: read,
      fileId: fileId,
      name: file.displayName.isEmpty ? fileId : file.displayName,
      stillOpen: stillOpen,
      shareOrigin: shareOrigin,
    );
  } catch (error) {
    DebugLogger.log(
      'Unable to open a linked file: ${error.runtimeType}',
      scope: scope,
    );
    if (!context.mounted || !stillOpen()) return;
    AdaptiveSnackBar.show(
      context,
      message: AppLocalizations.of(context)!.errorMessage,
      type: AdaptiveSnackBarType.error,
    );
  }
}

/// Every address saved for the server of [api]'s account: a link can name
/// one the account is not using now, such as its public address at home.
Future<List<String>> _savedAddresses(WidgetRef ref, ApiService api) async {
  try {
    final accounts = await ref.read(openWebUiAccountsProvider.future);
    return [
      for (final account in accounts)
        if (account.id == api.serverConfig.id)
          for (final endpoint in account.server.endpoints) endpoint.url,
    ];
  } catch (_) {
    return const [];
  }
}
