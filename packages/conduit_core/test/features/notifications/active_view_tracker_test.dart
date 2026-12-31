import 'package:checks/checks.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:test/test.dart';

AppNotification _waiting(String scope, String sourceId) => AppNotification(
  kind: NotificationKind.chatWaiting,
  scope: scope,
  title: 'Refactor plan',
  body: '',
  sourceId: sourceId,
  dedupKey: '$scope|$sourceId:waiting:r',
);

void main() {
  // A chat waiting for an answer is on screen as its replies are, so its
  // alert is held while the person is already looking at its card.
  group('a waiting chat is on screen', () {
    test('in its Open WebUI chat, in the same account only', () {
      const view = ActiveView(chatId: 'chat-1', openWebUiAccountId: 'acct-1');
      check(view.isViewing(_waiting('owui:acct-1', 'chat-1'))).isTrue();
      check(view.isViewing(_waiting('owui:acct-2', 'chat-1'))).isFalse();
      check(view.isViewing(_waiting('owui:acct-1', 'chat-2'))).isFalse();
    });

    test('in its Hermes session, on the same connection only', () {
      const view = ActiveView(
        hermesConnectionId: 'conn-1',
        hermesSessionId: 's-1',
      );
      check(view.isViewing(_waiting('hermes:conn-1', 's-1'))).isTrue();
      check(view.isViewing(_waiting('hermes:conn-2', 's-1'))).isFalse();
    });

    test('in its LibreChat chat, in the same account only', () {
      const view = ActiveView(chatId: 'chat-1', libreChatAccountId: 'loom');
      check(view.isViewing(_waiting('librechat:loom', 'chat-1'))).isTrue();
      check(view.isViewing(_waiting('librechat:kiln', 'chat-1'))).isFalse();
      check(view.isViewing(_waiting('librechat:loom', 'chat-2'))).isFalse();
    });

    test('in its Direct chat', () {
      const view = ActiveView(chatId: 'direct-local:1');
      check(view.isViewing(_waiting('direct', 'direct-local:1'))).isTrue();
    });
  });
}
