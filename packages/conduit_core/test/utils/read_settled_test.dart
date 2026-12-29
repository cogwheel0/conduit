import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/utils/read_settled.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  group('the answer to what was asked again', () {
    final failed = FutureProvider<int>((ref) async => throw StateError('away'));

    Future<ProviderContainer> containerWithFailure() async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.listen(failed, (_, _) {});
      await pumpEventQueue();
      check(container.read(failed).hasError).isTrue();
      return container;
    }

    test('is why it could not be asked', () async {
      final container = await containerWithFailure();
      await check(
        readFirstAnswer(
          container,
          failed,
          ask: () async => throw const FormatException('no'),
        ),
      ).throws<FormatException>();
    });

    test('is not looked for once the container is gone', () async {
      final container = await containerWithFailure();
      final asked = Completer<void>();
      readFirstAnswer(container, failed, ask: () => asked.future).ignore();
      container.dispose();
      asked.complete();
      // An error nobody handles would fail this test.
      await pumpEventQueue();
    });
  });
}
