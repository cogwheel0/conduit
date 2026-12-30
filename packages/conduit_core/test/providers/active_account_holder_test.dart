import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Auth extends AuthStateManager {
  _Auth(this._first);

  final AuthState _first;

  @override
  Future<AuthState> build() async => _first;

  void publish(AuthState next) => state = AsyncData(next);
}

AuthState _in(String person, {String account = 'entry', String token = 't'}) =>
    AuthState(
      status: AuthStatus.authenticated,
      token: '$token-$person',
      account: account,
      user: User(
        id: person,
        username: person,
        email: '$person@example.com',
        role: 'user',
      ),
    );

const _ended = AuthState(status: AuthStatus.tokenExpired);

void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
  });

  final choice = accountScopedPreferenceKey(
    PreferenceKeys.defaultModel,
    'entry',
  );

  for (final (what, first, then, taken) in [
    ('the same person again', _in('linnet'), [_ended, _in('linnet')], false),
    ('a renewed token', _in('linnet'), [_in('linnet', token: 'u')], false),
    ('somebody else', _in('linnet'), [_ended, _in('wren')], true),
    ('somebody else at once', _in('linnet'), [_in('wren')], true),
    (
      'another account',
      _in('linnet'),
      [_ended, _in('wren', account: 'wrens')],
      false,
    ),
    // The app started with nobody signed in: the data is linnet's still.
    ('the same person after a start', _ended, [_in('linnet')], false),
    ('somebody else after a start', _ended, [_in('wren')], true),
  ]) {
    test('$what ${taken ? 'takes the account over' : 'changes nothing'}', () async {
      const store = PreferencesOpenWebUiAccountOwnerMarkerStore();
      await store.write(
        'entry',
        openWebUiAccountOwnerMarker(token: 't-linnet', userId: 'linnet')!,
      );
      await PreferencesStore.put(choice, 'linnets-model');
      final cleared = <String?>[];
      final container = ProviderContainer(
        overrides: [
          authStateManagerProvider.overrideWith(() => _Auth(first)),
          activeServerProvider.overrideWith((ref) async => null),
          hostSignedOutProvider.overrideWithValue(cleared.add),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      final before = container.read(activeAccountHolderProvider);
      final auth = container.read(authStateManagerProvider.notifier) as _Auth;
      for (final next in then) {
        auth.publish(next);
        await pumpEventQueue();
      }
      check(container.read(activeAccountHolderProvider) != before).equals(taken);
      check(PreferencesStore.getString(choice))
          .equals(taken ? null : 'linnets-model');
      check(cleared).deepEquals([if (taken) 'entry']);
    });
  }
}
