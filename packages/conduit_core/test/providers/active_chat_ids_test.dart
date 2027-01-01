import 'package:checks/checks.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The set of running chats alone: which of two that race over it wins.
void main() {
  test('a late comparison receipt cannot reactivate a finished chat', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(activeChatIdsProvider.notifier);
    final sent = notifier.mark();

    notifier.setActive('c1');
    notifier.setInactive('c1');
    for (final id in ['c1', 'c2']) {
      notifier.setActive(id, since: sent);
    }

    check(container.read(activeChatIdsProvider)).deepEquals({'c2'});
    notifier.setActive('c1', since: notifier.mark());
    check(container.read(activeChatIdsProvider)).contains('c1');
  });

  test('a list without a chat says that it ended, from when it was asked for', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final chats = container.read(activeChatIdsProvider.notifier)
      ..setActive('c1');
    final before = chats.mark();
    final list = chats.mark();
    final after = chats.mark();
    chats.setAll(const {}, since: list);
    check(container.read(activeChatIdsProvider)).isEmpty();
    check(chats.endedSince('c1', before)).isTrue();
    check(chats.endedSince('c1', after)).isFalse();

    // It answers again: an older list doesn't end that.
    chats.setActive('c1');
    chats.setAll(const {}, since: after);
    check(container.read(activeChatIdsProvider)).deepEquals({'c1'});
  });

  test('setInactiveIfUnchanged clears when not re-activated', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(activeChatIdsProvider.notifier);

    notifier.setActive('c1');
    final token = notifier.activationToken('c1');
    notifier.setInactiveIfUnchanged('c1', token);

    check(container.read(activeChatIdsProvider)).not((s) => s.contains('c1'));
  });

  test('setInactiveIfUnchanged is a no-op after a racing re-activation', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(activeChatIdsProvider.notifier);

    // Stream A activates the chat and finishes; its async clear captured
    // the token now.
    notifier.setActive('c1');
    final tokenFromA = notifier.activationToken('c1');

    // Stream B starts for the same chat before A's lookup resolves.
    notifier.setActive('c1');

    // A's stale clear resolves with an empty task list — must NOT clear,
    // since B re-activated the chat (token changed).
    notifier.setInactiveIfUnchanged('c1', tokenFromA);

    check(container.read(activeChatIdsProvider)).contains('c1');
  });

  // A send's end asks the server for the chat's tasks before it clears the
  // chat, and the container can be disposed while that answer is out.
  test('a clear that arrives after its container is disposed does nothing', () {
    final container = ProviderContainer();
    final chats = container.read(activeChatIdsProvider.notifier)
      ..setActive('chat-attic');
    final token = chats.activationToken('chat-attic');
    container.dispose();

    check(
      () => chats.setInactiveIfUnchanged('chat-attic', token),
    ).returnsNormally();
  });
}
