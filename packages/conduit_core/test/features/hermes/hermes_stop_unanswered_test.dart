import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'support/edit_gateway.dart';

/// A Stop on a connection that stays open and answers nothing of it.
void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  for (final (what, tells, known) in <(String, Map<String, Object?>?, int?)>[
    ('nothing else is heard', null, 7),
    (
      'the answer is heard to its end',
      {'text': 'The whole list.', 'status': 'complete', 'outcome': 'settled'},
      2,
    ),
    (
      'the turn is heard to be cut short',
      {'text': 'The wh', 'status': 'interrupted', 'outcome': 'cancelled'},
      null,
    ),
  ]) {
    test('where $what, ${known == null ? 'the Stop counts as heard' : 'it is not '
              'known after $known seconds whether the turn stops'}', () {
      fakeAsync((async) {
        final gateway = EditGateway(authority: true);
        final service = desktopGatewayService(gateway, StoredTranscript([]));
        final cancel = CancelToken();
        HermesResponseStream? response;
        unawaited(
          service
              .streamDesktopResponse(
                HermesChatInput.text('Write the list'),
                sessionId: 'stored-1',
                options: const HermesDesktopSessionOptions(),
                cancelToken: cancel,
              )
              .then((it) => response = it),
        );
        async.elapse(const Duration(seconds: 1));
        response!.events.listen((_) {});
        var unsure = false;
        unawaited(response!.stopFailed!.then((_) => unsure = true));
        final held = gateway.holds['prompt.cancel'] = Completer<void>();

        cancel.cancel(kHermesTurnStopped);
        async.elapse(const Duration(seconds: 2));
        check(gateway.calls('prompt.cancel')).length.equals(1);
        check(unsure).isFalse();
        if (tells != null) {
          gateway.incoming.add(
            jsonEncode({
              'jsonrpc': '2.0',
              'method': 'event',
              'params': {
                'type': 'message.complete',
                'session_id': 'rt-1',
                'admission_id': 'adm-1',
                'payload': tells,
              },
            }),
          );
          async.flushMicrotasks();
        }
        async.elapse(Duration(seconds: (known ?? 2) - 2));
        async.flushMicrotasks();
        check(unsure).equals(known != null);

        async.elapse(const Duration(minutes: 2));
        check(unsure).equals(known != null);
        held.complete();
        async.flushMicrotasks();
      });
    });
  }
}
