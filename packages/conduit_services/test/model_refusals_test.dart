import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady;
import 'package:conduit_services/src/model_refusals.dart';
import 'package:test/test.dart';

void main() {
  // The Mac app and the native iPhone page run the same file: a reason added
  // to the core fails here until it is in it, and there until they know it.
  test('the shared cases hold every reason, with the args it is sent with', () {
    final file = jsonDecode(
      File('../conduit_core/test/fixtures/transcript/backend_refusals.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;
    check({
      for (final entry in (file['cases'] as List).cast<Map<String, dynamic>>())
        entry['name']: entry['args'],
    }).deepEquals({
      for (final reason in ChatBackendNotReady.values)
        reason.name: backendRefusal(reason, model: 'retired').args,
    });
  });
}
