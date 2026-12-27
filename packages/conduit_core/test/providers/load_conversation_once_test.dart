import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show LibreChatAccountChangedException;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  for (final (name, retry) in <(String, Duration? Function(int, Object)?)>[
    ('tried again', null),
    ('not tried again', (_, _) => null),
  ]) {
    test('a load that fails twice with the very same error answers both times, '
        '$name', () async {
      final container = ProviderContainer(
        retry: retry,
        overrides: [
          loadConversationProvider('chat-1').overrideWith((ref) async {
            await Future<void>.value();
            throw const LibreChatAccountChangedException();
          }),
        ],
      );
      addTearDown(container.dispose);
      // Somebody else shows the chat, so the first failure is kept.
      container.listen(loadConversationProvider('chat-1'), (_, _) {});
      for (var load = 0; load < 2; load++) {
        container.invalidate(loadConversationProvider('chat-1'));
        Object? why;
        loadConversationOnce(
          container,
          'chat-1',
        ).then<void>((_) {}, onError: (Object error) => why = error);
        await pumpEventQueue();
        check(
          because: 'load $load',
          why,
        ).isA<LibreChatAccountChangedException>();
      }
    });
  }
}
