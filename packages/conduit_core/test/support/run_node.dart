import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:test/test.dart';

/// Runs [script] in node, and gives what it printed as JSON, or null
/// where there is none.
Object? runNode(String script) {
  final ProcessResult run;
  try {
    run = Process.runSync('node', ['-e', script]);
  } on ProcessException {
    // CI has node: missing there, the test must not go quiet.
    if (Platform.environment['CI'] == 'true') rethrow;
    markTestSkipped('node, which runs the page, is not on the PATH');
    return null;
  }
  check(because: '${run.stderr}', run.exitCode).equals(0);
  return jsonDecode('${run.stdout}');
}
