import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// An edit of the profile writes what it changed, and the rest as the server
/// has it.
void main() {
  late ApiService current;
  late String token;

  ProviderContainer signedIn(_Account server) {
    current = server;
    token = 'first-sign-in';
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWith((ref) => current),
        authTokenProvider3.overrideWith((ref) => token),
        authStateManagerProvider.overrideWith(_Auth.new),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('two edits one after the other are both kept, though the first '
      "one's save refreshes the sign-in", () async {
    final server = _Account();
    final container = signedIn(server);
    await container.read(authStateManagerProvider.future);
    final epoch = container.read(openWebUiAuthSessionEpochProvider);
    final profile = container.read(accountProfileProvider.notifier);
    await Future.wait([
      profile.edit(const AccountProfileChange(bio: 'Counts herons.')),
      profile.edit(const AccountProfileChange(name: 'Ada B.')),
    ]);
    check(server.fields).deepEquals({
      'name': 'Ada B.',
      'bio': 'Counts herons.',
      'gender': 'female',
      'dateOfBirth': '1990-01-01',
      'image': '/avatar.png',
    });
    check(container.read(openWebUiAuthSessionEpochProvider))
        .not((it) => it.identicalTo(epoch));
  });

  test('a field changed elsewhere meanwhile is kept, one emptied is cleared, '
      'and the photo stays', () async {
    final server = _Account();
    final container = signedIn(server);
    await container.read(accountProfileProvider.future);
    server.fields['bio'] = 'Written on the other phone.';
    await container
        .read(accountProfileProvider.notifier)
        .edit(const AccountProfileChange(gender: ''));
    check(server.fields).deepEquals({
      'name': 'Ada',
      'bio': 'Written on the other phone.',
      'gender': null,
      'dateOfBirth': '1990-01-01',
      'image': '/avatar.png',
    });
  });

  test('a refused one changes nothing, and the next one goes', () async {
    final server = _Account()..refuses = true;
    final profile = signedIn(server).read(accountProfileProvider.notifier);
    await check(profile.edit(const AccountProfileChange(bio: 'Lost')))
        .throws<StateError>();
    server.refuses = false;
    await profile.edit(const AccountProfileChange(name: 'Ada B.'));
    check(server.fields['name']).equals('Ada B.');
    check(server.fields['bio']).equals('Old');
  });

  test('the next edit starts from the ones on their way, and from nothing of '
      'a refused one', () async {
    final server = _Account();
    final container = signedIn(server);
    final held = (await container.read(accountProfileProvider.future))!;
    final profile = container.read(accountProfileProvider.notifier);
    server.refuses = true;
    final edit = profile.edit(const AccountProfileChange(bio: 'New'));
    check(profile.saving).isTrue();
    check(profile.withEdits(held).bio).equals('New');
    check(profile.withEdits(held).name).equals('Ada');
    await check(edit).throws<StateError>();
    check(profile.saving).isFalse();
    check(profile.withEdits(held).bio).equals('Old');
  });

  test('a refused field is as before at once, though the server is still being '
      'read for the next one', () async {
    final server = _Account();
    final container = signedIn(server);
    final held = (await container.read(accountProfileProvider.future))!;
    final profile = container.read(accountProfileProvider.notifier);
    server.refuses = true;
    final before = server.gate = Completer<void>();
    final name = profile.edit(const AccountProfileChange(name: 'Ada B.'));
    final bio = profile.edit(const AccountProfileChange(bio: 'New'));
    await server.readBegan.future;
    final reading = server.gate = Completer<void>();
    before.complete();
    await check(name).throws<StateError>();
    final shown = profile.withEdits(held);
    check((shown.name, shown.bio)).equals(('Ada', 'New'));
    server.refuses = false;
    reading.complete();
    await bio;
    check(server.fields['bio']).equals('New');
  });

  test('what was typed and refused is kept field by field, until that is asked '
      'for once more, and for nobody else', () async {
    final server = _Account()..refuses = true;
    final container = signedIn(server);
    await container.read(accountProfileProvider.future);
    final profile = container.read(accountProfileProvider.notifier);
    (String?, String?, String?, String?) refused() {
      final it = profile.refused;
      return (it?.name, it?.bio, it?.gender, it?.profileImageUrl);
    }

    await check(
      profile.edit(
        const AccountProfileChange(bio: 'Herons', profileImageUrl: 'data:a'),
      ),
    ).throws<StateError>();
    check(refused()).equals((null, 'Herons', null, null));
    final first = profile.edit(
      const AccountProfileChange(name: 'Ada B.', gender: 'x'),
    );
    // Asked for once more before it is answered: the newer word counts.
    final second = profile.edit(const AccountProfileChange(name: 'Ada C.'));
    await check(first).throws<StateError>();
    check(refused()).equals((null, 'Herons', 'x', null));
    await check(second).throws<StateError>();
    check(refused()).equals(('Ada C.', 'Herons', 'x', null));

    profile.letGo(const AccountProfileChange(gender: ''));
    server.refuses = false;
    await profile.edit(const AccountProfileChange(bio: 'Herons'));
    check(refused()).equals(('Ada C.', null, null, null));
    token = 'second-sign-in';
    container.invalidate(authTokenProvider3);
    check(profile.refused).isNull();
  });

  for (final anew in [false, true]) {
    test(
      'nothing is written once ${anew ? 'the same user signed in anew' //
            : 'another account is in use'}',
      () async {
        final home = _Account();
        final next = anew ? home : _Account(id: 'work');
        final container = signedIn(home);
        await container.read(accountProfileProvider.future);
        final gate = home.gate = Completer<void>();
        final profile = container.read(accountProfileProvider.notifier);
        final edit = profile.edit(const AccountProfileChange(name: 'Ada B.'));
        await home.readBegan.future;
        if (anew) {
          token = 'second-sign-in';
          container.invalidate(authTokenProvider3);
        } else {
          current = next;
          container.invalidate(apiServiceProvider);
        }
        check(profile.saving).isFalse();
        gate.complete();
        await check(edit).throws<StateError>();
        check([home.fields['name'], next.fields['name']])
            .deepEquals(['Ada', 'Ada']);
      },
    );
  }
}

/// Signed in all along; a refresh says so again, by way of loading, as the
/// real one does.
final class _Auth extends AuthStateManager {
  static const _signedIn = AuthState(
    status: AuthStatus.authenticated,
    token: 'first-sign-in',
  );

  @override
  Future<AuthState> build() async => _signedIn;

  @override
  Future<void> refresh() async {
    state = AsyncData(_signedIn.copyWith(status: AuthStatus.loading));
    ref.read(openWebUiAuthSessionEpochProvider);
    state = const AsyncData(_signedIn);
  }
}

/// An account as its server keeps it.
final class _Account extends ApiService {
  _Account({String id = 'home'})
    : super(
        serverConfig: ServerConfig(
          id: id,
          name: id,
          url: 'https://$id.example.test',
        ),
        workerManager: WorkerManager(),
      );

  final Map<String, String?> fields = {
    'name': 'Ada',
    'bio': 'Old',
    'gender': 'female',
    'dateOfBirth': '1990-01-01',
    'image': '/avatar.png',
  };
  bool refuses = false;

  /// Holds a read back until completed, when set, and says when it began.
  Completer<void>? gate;
  final readBegan = Completer<void>();

  @override
  Future<AccountMetadata> getAccountMetadata() async {
    if (gate case final gate?) {
      if (!readBegan.isCompleted) readBegan.complete();
      await gate.future;
    }
    return AccountMetadata(
      id: 'ada',
      email: 'ada@example.test',
      name: fields['name']!,
      role: 'user',
      isActive: true,
      bio: fields['bio'],
      gender: fields['gender'],
      dateOfBirth: fields['dateOfBirth'],
      profileImageUrl: fields['image'],
    );
  }

  @override
  Future<AccountMetadata> updateAccountMetadata({
    required String name,
    required String profileImageUrl,
    String? bio,
    String? gender,
    String? dateOfBirth,
    String? timezone,
  }) async {
    if (refuses) throw StateError('refused');
    String? kept(String? value) =>
        value == null || value.isEmpty ? null : value;
    fields.addAll({
      'name': name,
      'bio': kept(bio),
      'gender': kept(gender),
      'dateOfBirth': kept(dateOfBirth),
      'image': profileImageUrl,
    });
    return getAccountMetadata();
  }
}
