import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/models/notification_tap.dart';
import 'package:conduit_core/features/notifications/services/notification_tap_router.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

/// Notes the title each chat is opened with.
final class _Navigator extends Fake implements NotificationTapNavigator {
  final titles = <String>[];

  @override
  Object? chatChoice() => null;

  @override
  Future<void>? untilWayClear() => null;

  @override
  Future<void> openServerChat(
    ChatOpening chat, {
    required Future<String?> Function(ChatOpenAttempt page) ready,
    required bool Function() wanted,
    PrimaryAccountRef? account,
  }) async => titles.add(chat.title);

  @override
  Future<void> openHermesSession(
    String sessionId, {
    required String connectionId,
    required String title,
  }) async => titles.add(title);

  @override
  Future<void> openDirectConversation(
    String conversationId, {
    required String title,
  }) async => titles.add(title);
}

void main() {
  late _Navigator navigator;
  late NotificationTapRouter router;

  setUp(() {
    navigator = _Navigator();
    final container = ProviderContainer(
      overrides: [
        hermesConnectionsProvider.overrideWithValue(const [
          HermesConnectionProfile(
            id: 'home',
            name: 'Home',
            documentTrustPrincipalId: 'p-home',
          ),
        ]),
        hermesActiveConnectionIdProvider.overrideWithValue('home'),
        hermesEnabledProvider.overrideWithValue(true),
        openTemporaryChatHermesSessionProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    router = container.read(
      Provider((ref) => NotificationTapRouter(ref, navigator)),
    );
  });

  AppNotification notification(
    NotificationKind kind,
    String scope,
    String title,
  ) => AppNotification(
    kind: kind,
    scope: scope,
    title: title,
    body: 'The ferry leaves at nine.',
    sourceId: 'chat-1',
    dedupKey: '$scope|chat-1',
  );

  /// The title the chat of [shown] opens with, tapped in the system's list,
  /// where its payload is all that is left of it, and in the app's banner.
  Future<List<String>> openedAs(AppNotification shown) async {
    navigator.titles.clear();
    await router.openTap(
      NotificationTap.tryDecode(NotificationTap.encode(shown))!,
    );
    await router.openNotification(shown);
    return navigator.titles;
  }

  const scopes = ['owui:acct-1', 'librechat:acct-1', 'hermes:home', 'direct'];

  group('a chat opens with the title its notification has', () {
    for (final scope in scopes) {
      for (final kind in NotificationKind.values) {
        final names = switch (kind) {
          NotificationKind.chatCompletion ||
          NotificationKind.replyFailed ||
          NotificationKind.chatWaiting => true,
          _ => false,
        };
        test('$scope, ${kind.wireName}: ${names ? 'yes' : 'no'}', () async {
          final shown = notification(kind, scope, 'Ferry times');
          check(await openedAs(shown))
              .deepEquals(names ? ['Ferry times', 'Ferry times'] : []);
          check(NotificationTap.encode(shown).contains('Ferry times'))
              .equals(names);
        });
      }
    }
  });

  group('of an untrusted title', () {
    final long = 'tide ' * 60;
    for (final (what, title, expected) in [
      ('line breaks go', ' Ferry\n\ntimes\t', 'Ferry times'),
      ('a long one is clipped', long, '${long.substring(0, 99).trimRight()}…'),
      ('the text for a chat without a name is none', 'New Chat', ''),
      ("Hermes' text for one without a name is none", 'Untitled session', ''),
      ('nothing stays nothing', '', ''),
    ]) {
      test(what, () async {
        check(
          await openedAs(
            notification(NotificationKind.chatCompletion, scopes.first, title),
          ),
        ).deepEquals([expected, expected]);
      });
    }

    test('one that is no text is left out', () async {
      final tap = NotificationTap.tryDecode(
        '{"v":2,"kind":"chat_completion","sourceId":"c1",'
        '"scope":"owui:acct-1","title":7}',
      );
      await router.openTap(tap!);
      check(navigator.titles).deepEquals(['']);
    });
  });

  test('a waiting chat whose title is not known opens with none, whatever '
      'the device writes over its alert', () async {
    check(
      await openedAs(
        appNotificationForWaitingPrompt(
          const WaitingPromptOpened(
            'prompt',
            scope: NotificationScope.hermes('home'),
            chatId: 'chat-1',
            group: 'hermes:chat-1',
          ),
          '1',
        ),
      ),
    ).deepEquals(['', '']);
  });

  group('a push', () {
    for (final (source, scope, ids) in [
      ('owui', 'owui:acct-1', {'chat': 'chat-1', 'msg': 'm-1'}),
      ('hermes', 'hermes:home', {'session': 'chat-1'}),
    ]) {
      for (final kind in ['reply', 'reply_failed', 'waiting']) {
        test('of $source, $kind, opens its chat with its title', () async {
          for (final title in ['Ferry\ntimes', null]) {
            navigator.titles.clear();
            final opened = await router.openCp1({
              'v': 1,
              'k': kind,
              'src': source,
              'ids': ids,
              't': ?title,
              'ts': 1760000000,
              'dk': 'chat-1',
            }, scope: scope);
            check(opened).isTrue();
            check(navigator.titles)
                .deepEquals([title == null ? '' : 'Ferry times']);
          }
        });
      }
    }
  });

  test("the list's title goes before the notification's", () {
    String page(String listed, String told) =>
        openingTitle(listed: listed, told: told);
    check(page('Harbour', 'Ferry times')).equals('Harbour');
    check(page('', 'Ferry times')).equals('Ferry times');
    check(page('New Chat', 'Ferry times')).equals('Ferry times');
    check(page('New Chat', '')).equals('New Chat');
    check(page('', '')).equals('');
  });
}
