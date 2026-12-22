import 'dart:convert' show base64Decode;
import 'dart:io' show File;

import 'package:conduit/features/notes/utils/note_file_download.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// Where on the screen the share sheet for [context] points: the part of it
/// that shows, as an iPad refuses a place outside the screen. Null when
/// none does.
Rect? shareOriginOf(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.hasSize) return null;
  final shown = (box.localToGlobal(Offset.zero) & box.size).intersect(
    Offset.zero & MediaQuery.sizeOf(context),
  );
  return shown.isEmpty ? null : shown;
}

/// Downloads the file [fileId] with [auth], the credentials of the account
/// that showed it, and shares it as [name], so an app that can open it does.
/// Throws when it cannot be read; stops once [stillOpen] says the page or
/// its account has gone, so another account gets no share sheet for it.
Future<void> shareServerFile({
  required ApiService api,
  required ApiAuthSnapshot auth,
  required String fileId,
  required String name,
  required bool Function() stillOpen,
  Rect? shareOrigin,
}) async {
  final content = await api.getFileContent(
    fileId,
    authSnapshot: auth,
    maxBytes: kNoteFileShareMaxBytes,
  );
  if (!stillOpen()) return;
  final encoded = content.startsWith('data:')
      ? content.substring(content.indexOf(',') + 1)
      : content;
  // A folder of this download's own, gone once the share sheet closes, so a
  // second tap cannot write over a file being shared and the file does not
  // stay behind.
  final folder = await createNoteFileDownloadFolder(
    (await getTemporaryDirectory()).path,
    fileId,
  );
  try {
    final path = '${folder.path}/${noteFileDownloadName(name)}';
    // Up to the share limit of bytes: decoded off the UI isolate, so the
    // page does not stall.
    final bytes = await compute(base64Decode, encoded);
    if (!stillOpen()) return;
    await File(path).writeAsBytes(bytes, flush: true);
    if (!stillOpen()) return;
    await SharePlus.instance.share(
      ShareParams(
        files: <XFile>[XFile(path, name: name)],
        sharePositionOrigin: shareOrigin,
      ),
    );
  } finally {
    await folder.delete(recursive: true);
  }
}
