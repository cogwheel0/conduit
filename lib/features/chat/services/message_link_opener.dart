import 'package:conduit/core/services/haptic_service.dart';
import 'package:conduit/features/notes/utils/note_file_download.dart'
    show kNoteFileShareMaxBytes;
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/utils/external_link_launcher.dart';
import 'package:conduit/shared/utils/server_file_share.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/channels/utils/channel_link_target.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatLinkInMessage;
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/network/openwebui_file_link.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../widgets/enhanced_image_attachment.dart';
import 'shared_link_opener.dart';

/// Opens a link tapped in a message Open WebUI holds. One to a file on the
/// account's own server opens as that file does when attached: an image in
/// the viewer, any other shared, read as the account in use at the tap
/// ([sendAuthorizedInOpenWebUiSession]). One to a channel there, or a thread in
/// it, opens in the app, as does a link to a chat on a server of the user's.
/// Any other link goes to [launchExternalLink].
Future<void> openMessageLink(
  BuildContext context,
  WidgetRef ref,
  String url, {
  required String scope,
}) async {
  final tap = ++_linkTaps;
  // Asked without a wait: a channel's link is opened for the account in charge
  // at the tap.
  if (chatLinkInMessage(ref, url) case final link?) {
    if (!await openLinkedChat(context, link, scope: scope)) {
      await launchExternalLink(url, scope: scope);
    }
    return;
  }
  if (url.contains('/channels/')) {
    // The last link tapped is the one that opens.
    ref.read(conversationSelectionProvider.notifier).cancelShared();
    if (await _openChannelLink(context, url, tap)) return;
    if (!context.mounted) return;
  }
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
      openWebUiLinkedFileId(
        url,
        serverUrls: await savedOpenWebUiAddresses(ref, api.serverConfig.id),
      );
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
      message: AppLocalizations.of(context)!.nativeChatPageFileNotOpened,
      type: AdaptiveSnackBarType.error,
    );
  }
}

/// Links tapped so far: a channel opens, or says something, only while its
/// link is the last one.
int _linkTaps = 0;

/// Whether [url] is a link to a channel, or to a thread in one, on the
/// account's own server ([readChannelLink]): opened here, or said not to be
/// there for this account, which leaves the person where they are.
Future<bool> _openChannelLink(BuildContext context, String url, int tap) async {
  // The container outlives a row that leaves the screen during the read.
  final container = ProviderScope.containerOf(context, listen: false);
  (Object, PrimaryAccountKind) inCharge() => (
    container.read(openWebUiAuthSessionEpochProvider),
    container.read(primaryAccountKindProvider),
  );
  final askedAs = inCharge();
  // Asked in the turn that opens or says something: the core's answer can come
  // a turn after its last look at the account.
  bool stillWanted() => inCharge() == askedAs && tap == _linkTaps;
  try {
    final link = await readChannelLink(container, url);
    if (!stillWanted()) return true;
    if (link == null) return false;
    if (context.mounted) {
      NavigationService.navigateToChannel(
        link.channelId,
        threadId: link.threadId,
      );
    }
  } on ChannelLinkUnavailableException {
    if (context.mounted && stillWanted()) {
      AdaptiveSnackBar.show(
        context,
        message: AppLocalizations.of(context)!.channelLinkUnavailable,
        type: AdaptiveSnackBarType.error,
      );
    }
  } on OpenWebUiAccountChangedException {
    // The next account's screen: nothing opens over it.
  }
  return true;
}
