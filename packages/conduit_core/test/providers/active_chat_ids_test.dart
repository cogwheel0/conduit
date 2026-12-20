import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  // A send's end asks the server for the chat's tasks before it clears the
  // chat, and the container can be disposed while that answer is out.
  test('a clear that arrives after its container is disposed does nothing', () {
    final container = ProviderContainer();
    final chats = container.read(activeChatIdsProvider.notifier)
      ..setActive('chat-attic');
    final token = chats.activationToken('chat-attic');
    container.dispose();

    expect(
      () => chats.setInactiveIfUnchanged('chat-attic', token),
      returnsNormally,
    );
  });
}
