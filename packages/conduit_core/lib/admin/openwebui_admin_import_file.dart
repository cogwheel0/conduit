import 'dart:io';
import 'dart:typed_data';

import 'openwebui_admin_import.dart';

/// An import file's bytes, read from one open of [file]: at most
/// [openWebUiImportMaxBytes]; null when it holds more, from however much
/// it grew since its size was read, and no more than one byte past the
/// limit is ever read.
Future<List<int>?> readOpenWebUiImportFile(File file) async {
  const max = openWebUiImportMaxBytes;
  final handle = await file.open();
  try {
    final bytes = BytesBuilder(copy: false);
    while (bytes.length <= max) {
      final chunk = await handle.read(max + 1 - bytes.length);
      if (chunk.isEmpty) break;
      bytes.add(chunk);
    }
    return bytes.length > max ? null : bytes.takeBytes();
  } finally {
    await handle.close();
  }
}
