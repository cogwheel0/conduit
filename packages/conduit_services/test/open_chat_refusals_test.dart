import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ComparisonAdmissionException, ComparisonAdmissionFailure;
import 'package:conduit_core/features/chat/services/chat_comparison_service.dart'
    show ComparisonConflictSource, ComparisonSettingsConflict;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady;
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/model_refusals.dart';
import 'package:test/test.dart';

/// What a window is told of a send the core refused in the app's open chat.
void main() {
  group('a comparison refused for its settings names where they conflict', () {
    ComparisonAdmissionException refusal(ComparisonConflictSource? source) =>
        ComparisonAdmissionException(
          ComparisonAdmissionFailure.settingsConflict,
          modelIds: const <String>['harbor-model', 'kiln-model'],
          conflict: source == null
              ? null
              : ComparisonSettingsConflict(
                  parameter: 'reasoning_effort',
                  source: source,
                  modelIds: const <String>['harbor-model', 'kiln-model'],
                ),
        );

    for (final source in ComparisonConflictSource.values) {
      test(source.name, () {
        final error = OpenChatSend.comparisonRefused(refusal(source));
        check(error.code).equals(ConduitErrorCodes.invalidParams);
        check(error.args).deepEquals(<String, String>{
          'reason': 'settingsConflict',
          'models': '["harbor-model","kiln-model"]',
          'source': source.name,
        });
      });
    }

    test('a connection Tailscale cannot reach is told as a request to it '
        'would be, and read back', () {
      for (final (reason, wire) in [
        (ChatBackendNotReady.tailscaleNotConnected, 'off'),
        (ChatBackendNotReady.tailscaleNotInBuild, 'notInBuild'),
        (ChatBackendNotReady.tailscaleNoRoute, 'noRoute'),
        (ChatBackendNotReady.tailscaleNotAllowed, 'notAllowed'),
        (ChatBackendNotReady.savedServersUnread, 'savedServersUnread'),
      ]) {
        final error = backendRefusal(reason, model: 'direct:rig:tide');
        check(error.code).equals(ConduitErrorCodes.tailscaleNotConnected);
        check(error.args).deepEquals({
          'reason': wire,
          // Of any server, not only one set to Always.
          if (wire != 'notAllowed') 'routing': 'always',
        });
        check(backendRefusalReason(error)).equals(reason);
      }
    });

    test('no source when the core named no conflict', () {
      final error = OpenChatSend.comparisonRefused(refusal(null));
      check(error.args.containsKey('source')).isFalse();
    });

    test('a file not taken is told by its reason, name and limit', () {
      final error = OpenChatSend.fileRefused(
        const FileRefusal(
          FileRefusalReason.fileTooLarge,
          name: 'tides.txt',
          limit: 8,
        ),
      );
      expect(error.code, ConduitErrorCodes.invalidParams);
      expect(error.args, {
        'reason': 'fileRefused',
        'refusal': 'fileTooLarge',
        'name': 'tides.txt',
        'limit': '8',
      });
      // What is logged leaves the file's name out.
      expect(error.debugMessage, isNot(contains('tides')));
    });
  });
}
