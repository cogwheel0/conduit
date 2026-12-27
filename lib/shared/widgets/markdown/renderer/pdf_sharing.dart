import 'dart:async';
import 'dart:io';

import 'package:conduit_core/utils/pdf_link_utils.dart' show pdfShareFileName;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

Future<void> sharePdf(String filePath, String title) async {
  final name = pdfShareFileName(title);
  try {
    final base = await getTemporaryDirectory();
    final root = Directory(path.join(base.path, 'pdf-share'));
    await _sweepOldShareTemps(root);
    final shareDir = Directory(
      path.join(root.path, DateTime.now().microsecondsSinceEpoch.toString()),
    );
    await shareDir.create(recursive: true);
    final dest = File(path.join(shareDir.path, name));
    await File(filePath).copy(dest.path);
    await SharePlus.instance.share(
      ShareParams(
        files: <XFile>[
          XFile(dest.path, mimeType: 'application/pdf', name: name),
        ],
      ),
    );
  } catch (_) {
    await SharePlus.instance.share(
      ShareParams(
        files: <XFile>[
          XFile(filePath, mimeType: 'application/pdf', name: name),
        ],
        fileNameOverrides: <String>[name],
      ),
    );
  }
}

Future<void> _sweepOldShareTemps(Directory root) async {
  try {
    if (!await root.exists()) return;
    final cutoff = DateTime.now().subtract(const Duration(hours: 1));
    await for (final entry in root.list()) {
      try {
        if ((await entry.stat()).modified.isBefore(cutoff)) {
          await entry.delete(recursive: true);
        }
      } catch (_) {
        // Best effort cleanup only.
      }
    }
  } catch (_) {
    // Best effort cleanup only.
  }
}
