import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/utils/message_action_layout.dart';
import 'package:test/test.dart';

/// Runs the shared cases in `test/fixtures/transcript/message_action_layout.json`,
/// which the native iPhone chat page is held to as well. The desktop mirrors
/// them in its own message action layout tests: keep the two in step.
void main() {
  group('messageActionLayout', () {
    final file = jsonDecode(
      File('test/fixtures/transcript/message_action_layout.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;
    List<String>? strings(Object? raw) =>
        (raw as List<dynamic>?)?.cast<String>();
    for (final testCase
        in (file['cases'] as List<dynamic>).cast<Map<String, dynamic>>()) {
      test(testCase['name'] as String, () {
        final layout = messageActionLayout(
          strings(testCase['available'])!,
          strings(testCase['preferred']),
        );
        check(layout.inline).deepEquals(strings(testCase['inline'])!);
        check(layout.more).deepEquals(strings(testCase['more'])!);
      });
    }
    // The native UIs run the shared cases, and still owe this action
    // (docs/parity), so its case is here alone.
    test('Copy with Thinking is in More, whatever is chosen', () {
      const available = ['copy', 'copy-with-thinking', 'tts', 'fork', 'share'];
      final automatic = messageActionLayout(available, null);
      check(automatic.inline).deepEquals(['copy', 'tts', 'fork']);
      check(automatic.more).deepEquals(['copy-with-thinking', 'share']);
      check(messageActionLayout(available, ['tts']).more)
          .deepEquals(['copy', 'copy-with-thinking', 'fork', 'share']);
    });
  });
}
