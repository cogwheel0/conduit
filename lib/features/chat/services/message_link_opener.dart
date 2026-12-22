import 'package:conduit/core/services/haptic_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/utils/external_link_launcher.dart';
import 'package:conduit/shared/utils/server_file_share.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/network/openwebui_file_link.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../widgets/enhanced_image_attachment.dart';

/// Opens a link tapped in a message Open WebUI holds. One to a file on the
/// account's own server opens as that file does when attached: an image in
/// the viewer, any other shared, read with the account's credentials. Any
/// other link goes to [launchExternalLink].
Future<void> openMessageLink(
  BuildContext context,
  WidgetRef ref,
  String url, {
  required String scope,
}) async {
  final api = ref.read(apiServiceProvider);
  final fileId = openWebUiLinkedFileId(url, serverUrl: api?.serverConfig.url);
  if (api == null || fileId == null) {
    await launchExternalLink(url, scope: scope);
    return;
  }

  final auth = api.captureAuthSnapshot();
  final shareOrigin = shareOriginOf(context);
  bool stillOpen() =>
      context.mounted &&
      identical(ref.read(apiServiceProvider), api) &&
      api.authSnapshotIsCurrent(auth);
  ConduitHaptics.mediumImpact();
  try {
    final info = await api.getFileInfo(fileId, authSnapshot: auth);
    if (!context.mounted || !stillOpen()) return;
    final meta = info['meta'];
    final type = meta is Map ? meta['content_type'] : null;
    if (type is String && type.toLowerCase().startsWith('image/')) {
      await showImageFile(context, fileId);
      return;
    }
    final name = info['filename'];
    await shareServerFile(
      api: api,
      auth: auth,
      fileId: fileId,
      name: name is String && name.trim().isNotEmpty ? name : fileId,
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
