@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/auth/auth_state_manager.dart' show AuthStatus;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show
        authStatusProvider,
        authTokenProvider3,
        currentUserProvider2,
        isAuthenticatedProvider2;
import 'package:conduit_core/features/settings_pages/settings_pages.dart'
    as core;
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show apiServiceProvider, openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/account_scope.dart';
import 'package:conduit_services/src/event_bus.dart';
import 'package:conduit_services/src/settings_pages_service.dart';
import 'package:conduit_services/src/webhooks_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The account a request began under, and the one check its commit points
/// go through.
void main() {
  late PrimaryAccountRef primary;
  late Object session;
  late ProviderContainer container;

  const ada = PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'server-ada');
  const bo = PrimaryAccountRef(PrimaryAccountKind.libreChat, 'librechat:bo');

  setUp(() async {
    primary = ada;
    session = Object();
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-ada');
    container = ProviderContainer(
      overrides: [
        appSettingsProvider.overrideWith(_BlockingSettings.new),
        apiServiceProvider.overrideWithValue(null),
        currentUserProvider2.overrideWith((ref) => null),
        appLanguageTagProvider.overrideWithValue('en'),
        systemLanguageTagsProvider.overrideWithValue(const ['en']),
        primaryAccountProvider.overrideWith((ref) => primary),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
      ],
    );
    addTearDown(container.dispose);
  });

  /// Another account takes charge (or the same one again).
  void putInCharge(PrimaryAccountRef next) {
    primary = next;
    container.invalidate(primaryAccountProvider);
    container.read(primaryAccountProvider);
  }

  final refused = throwsA(
    isA<RpcError>()
        .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
        .having((e) => e.args['reason'], 'reason', 'account'),
  );

  final requests = jsonDecode(
    File('test/fixtures/account_requests.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final trace
      in (requests['cases'] as List).cast<Map<String, dynamic>>()) {
    test('outstanding requests across ${trace['case']}', () async {
      final events = EventBus();
      final pageEvents = <bool?>[];
      events.attach('window', (event) {
        expect(event.event, ConduitEvents.settingsPagesChanged);
        final page = SettingsPage.fromJson(event.payload);
        expect(page.id, 'privacy');
        pageEvents.add(page.sections.single.rows.single.value?.flag);
      });
      final pages = SettingsPagesService(container, events: events);
      addTearDown(pages.close);
      pages.open(
        'window',
        const SettingsPageOpen(
          pageId: 'privacy',
          platform: SettingsPlatform.ios,
          kinds: [SettingsRowKind.toggle],
        ),
      );
      // Hold the page queue in the preceding action until every input is applied.
      final blocker =
          container.read(appSettingsProvider.notifier) as _BlockingSettings;
      final first = container
          .read(core.settingsPagesProvider)
          .act('chats', 'send-on-enter', const core.SettingsValue.flag(true));
      await blocker.started.future;
      final write = pages.act(
        'window',
        const SettingsPageAct(
          pageId: 'privacy',
          rowId: 'temporary-chat-default',
          value: SettingsValue(flag: true),
        ),
      );
      // With no API, the webhook read is suspended at the availability check.
      final read = WebhooksService(container).list();
      final result = trace['error'] == null
          ? completes
          : throwsA(
              isA<RpcError>()
                  .having((e) => e.code, 'code', trace['error'])
                  .having((e) => e.args['reason'], 'reason', 'account'),
            );
      final replies = [expectLater(read, result), expectLater(write, result)];
      for (final change
          in (trace['changes'] as List).cast<Map<String, dynamic>>()) {
        switch (change) {
          case {'primary': final String? id}:
            putInCharge(
              PrimaryAccountRef(
                id != null && id.startsWith('librechat:')
                    ? PrimaryAccountKind.libreChat
                    : PrimaryAccountKind.openWebUi,
                id == 'A' ? ada.id : id,
              ),
            );
          case {'session': final String _}:
            session = Object();
            container.invalidate(openWebUiAuthSessionEpochProvider);
          case {'preference': final String id}:
            await PreferencesStore.put(PreferenceKeys.activeServerId, id);
          default:
            fail('Unknown change $change');
        }
      }
      if (trace['replacementDefault'] case final bool next) {
        blocker.displayDefault(next);
        await container.pump();
        expect(pageEvents, isEmpty);
      }
      blocker.release.complete();
      await first;
      await Future.wait(replies);
      await container.pump();
      expect(pageEvents, trace['pageEvents'] ?? const <bool>[]);
      expect(
        container.read(appSettingsProvider).temporaryChatByDefault,
        trace['replacementDefault'] ?? trace['written'],
      );
      expect(
        await SettingsService.getTemporaryChatByDefault(),
        trace['written'],
      );
      expect(blocker.writes, trace['written'] == true ? 1 : 0);
      pages.open(
        'window',
        const SettingsPageOpen(
          pageId: 'accessibility',
          platform: SettingsPlatform.ios,
          kinds: [SettingsRowKind.toggle],
        ),
      );
      await pages.act(
        'window',
        const SettingsPageAct(
          pageId: 'accessibility',
          rowId: 'high-contrast',
          value: SettingsValue(flag: true),
        ),
      );
      expect(container.read(appSettingsProvider).highContrast, isTrue);
    });
  }

  // Review (4875610183): a wait for a sign-in to settle ends when its
  // caller stops, its watches closed.
  test('a wait for a renewing sign-in ends when its caller stops', () async {
    User? user = const User(
      id: 'u-ada',
      username: 'ada',
      email: 'ada@example.test',
      role: 'user',
    );
    final signingIn = ProviderContainer(
      overrides: [
        primaryAccountProvider.overrideWith((ref) => primary),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
        currentUserProvider2.overrideWith((ref) => user),
        authStatusProvider.overrideWith((ref) => AuthStatus.loading),
      ],
    );
    addTearDown(signingIn.dispose);
    final scope = AccountScope.capture(signingIn);
    // The user goes unknown while the same account signs in again.
    user = null;
    signingIn.invalidate(currentUserProvider2);
    signingIn.read(currentUserProvider2);
    final stop = Completer<void>();
    var answered = false;
    final waiting = scope.sameAccountOnceKnown(stop: stop.future).then((same) {
      answered = true;
      return same;
    });
    await pumpEventQueue();
    expect(answered, isFalse, reason: 'it waits while the sign-in runs');
    stop.complete();
    expect(await waiting, isFalse);
  });

  test('a request stays its account\'s while nobody else takes charge', () {
    final scope = AccountScope.capture(container);
    expect(scope.isCurrent, isTrue);
    scope.require('the note was saved');
    expect(scope.primary, ada);
    expect(scope.preferenceAccount, 'server-ada');

    putInCharge(bo);
    expect(scope.isCurrent, isFalse);
    expect(() => scope.require('the note was saved'), refused);
  });

  test('a change and back is still a change', () {
    final scope = AccountScope.capture(container);
    putInCharge(bo);
    putInCharge(ada);
    expect(container.read(primaryAccountProvider), ada);
    expect(scope.isCurrent, isFalse, reason: 'A, then B, then A again');
  });

  test('another session of the account, or another account\'s settings, is '
      'another account', () async {
    final scope = AccountScope.capture(container);
    session = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    expect(scope.isCurrent, isFalse, reason: 'signed in again');

    final settled = AccountScope.capture(container);
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-cy');
    expect(settled.isCurrent, isFalse, reason: 'another account\'s settings');
  });

  test('a token renewed for the session is the same account; another '
      'session is not', () async {
    String token(String session, int exp) {
      String segment(Object json) =>
          base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
      return '${segment({'alg': 'HS256'})}.'
          '${segment({'id': 'user-1', 'sid': session, 'typ': 'session', 'exp': exp})}'
          '.signature';
    }

    final tokens = NotifierProvider<_Token, String>(
      () => _Token(token('session-a', 1)),
    );
    final renewing = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        currentUserProvider2.overrideWith((ref) => null),
        primaryAccountProvider.overrideWith((ref) => ada),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWith((ref) => ref.watch(tokens)),
      ],
    );
    addTearDown(renewing.dispose);
    renewing.read(accountSwitchCountProvider);
    final scope = AccountScope.capture(renewing);

    renewing.read(tokens.notifier).set(token('session-a', 2));
    expect(scope.isCurrent, isTrue);

    renewing.read(tokens.notifier).set(token('session-b', 2));
    expect(scope.isCurrent, isFalse);
  });
}

final class _Token extends Notifier<String> {
  _Token(this.initial);

  final String initial;

  @override
  String build() => initial;

  void set(String token) => state = token;
}

final class _BlockingSettings extends AppSettingsNotifier {
  final started = Completer<void>();
  final release = Completer<void>();
  int writes = 0;

  void displayDefault(bool value) {
    state = state.copyWith(temporaryChatByDefault: value);
  }

  @override
  AppSettings build() => const AppSettings();

  @override
  Future<void> setSendOnEnter(bool value) {
    started.complete();
    return release.future;
  }

  @override
  Future<void> setTemporaryChatByDefault(bool value) {
    writes++;
    return super.setTemporaryChatByDefault(value);
  }
}
