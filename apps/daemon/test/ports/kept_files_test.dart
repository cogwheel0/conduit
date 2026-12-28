@TestOn('mac-os')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show keptFilesDirectoryName;
import 'package:conduitd/src/daemon_kept_files.dart';
import 'package:conduitd/src/daemon_paths.dart';
import 'package:test/test.dart';

void main() {
  test('the files of unsent messages are left out of backups', () async {
    // The system's temporary folder is in no backup anyway.
    final data = Directory('.dart_tool').createTempSync('conduitd_kept');
    addTearDown(() => data.deleteSync(recursive: true));
    final root = await DaemonKeptFiles(DaemonDirectories.create(data.path))
        .keptRoot();
    final asked = await Process.run('/usr/bin/tmutil', [
      'isexcluded',
      root!.path,
      '${root.path}/$keptFilesDirectoryName',
    ]);
    final [folder, kept] = '${asked.stdout}'.trim().split('\n');
    check(folder).startsWith('[Included]');
    check(kept).startsWith('[Excluded]');
  });
}
