import 'dart:convert';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';

/// Server feature flags cached under the token's own scope while the user
/// is not restored yet.
void main() {
  const testUser = User(
    id: 'user-1',
    username: 'user',
    email: 'user@example.com',
    role: 'user',
  );

  Future<void> putActiveServer(String id) =>
      PreferencesStore.put(PreferenceKeys.activeServerId, id);

  Map<String, dynamic>? readFlags() {
    final raw = PreferencesStore.getString(
      PreferenceKeys.serverFeatureAvailability,
    );
    return raw == null
        ? null
        : (jsonDecode(raw) as Map).cast<String, dynamic>();
  }

  setUp(() async {
    PreferencesStore.debugReset();
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
  });

  tearDown(PreferencesStore.debugReset);

  test(
    'persists feature flags with a token fallback before user restore',
    () async {
      await putActiveServer('server-1');

      final currentUser = NotifierProvider<_UserNotifier, User?>(
        () => _UserNotifier(null),
      );
      final container = ProviderContainer(
        overrides: [
          authTokenProvider3.overrideWithValue('startup-token'),
          currentUserProvider2.overrideWith((ref) => ref.watch(currentUser)),
        ],
      );
      addTearDown(container.dispose);

      expect(container.read(notesFeatureEnabledProvider), isTrue);

      container.read(notesFeatureEnabledProvider.notifier).setEnabled(false);
      await Future<void>.delayed(Duration.zero);

      container.read(currentUser.notifier).set(testUser);

      expect(container.read(notesFeatureEnabledProvider), isFalse);
      await Future<void>.delayed(Duration.zero);

      final cachedAfterUserRestore = readFlags();
      expect(cachedAfterUserRestore, contains('server-1::user-1'));
      expect(cachedAfterUserRestore!['server-1::user-1'], {'notes': false});

      container.read(notesFeatureEnabledProvider.notifier).setEnabled(true);
      await Future<void>.delayed(Duration.zero);

      final startupContainer = ProviderContainer(
        overrides: [
          authTokenProvider3.overrideWithValue('startup-token'),
          currentUserProvider2.overrideWithValue(null),
        ],
      );
      addTearDown(startupContainer.dispose);

      expect(startupContainer.read(notesFeatureEnabledProvider), isTrue);
    },
  );

  test('a token renewed before the user is restored keeps the token '
      'fallback scope and its flags', () async {
    await putActiveServer('server-1');
    final token = NotifierProvider<_TokenNotifier, String>(
      () => _TokenNotifier(_session(1)),
    );
    final container = ProviderContainer(
      overrides: [
        authTokenProvider3.overrideWith((ref) => ref.watch(token)),
        currentUserProvider2.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    container.read(notesFeatureEnabledProvider.notifier).setEnabled(false);

    container.read(token.notifier).set(_session(2));

    expect(container.read(notesFeatureEnabledProvider), isFalse);
  });
}

String _session(int exp) =>
    sessionToken(user: 'user-1', session: 'session-a', exp: 4102444800 + exp);

class _UserNotifier extends Notifier<User?> {
  _UserNotifier(this._initial);

  final User? _initial;

  @override
  User? build() => _initial;

  void set(User? user) {
    state = user;
  }
}

class _TokenNotifier extends Notifier<String> {
  _TokenNotifier(this._initial);

  final String _initial;

  @override
  String build() => _initial;

  void set(String token) => state = token;
}
