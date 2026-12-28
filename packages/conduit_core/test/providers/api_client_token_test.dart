import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The token of the sign-in that was announced.
final _announced = NotifierProvider<_Announced, String?>(_Announced.new);

final class _Announced extends Notifier<String?> {
  @override
  String? build() => null;

  void announce(String? token) => state = token;
}

/// A client carries its account's session from the moment it is made.
void main() {
  test('a client made before its sign-in is announced keeps its token, until '
      'that ends', () async {
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 'heron',
            name: 'Heron',
            url: 'https://heron.example.test',
          ),
        ),
        authTokenProvider3.overrideWith((ref) => ref.watch(_announced)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(apiTokenUpdaterProvider, (_, _) {});
    container.listen(apiServiceProvider, (_, _) {});
    final session = container.read(apiAuthTokenMirrorProvider.notifier)
      ..set('synthetic', account: 'heron');
    await container.read(activeServerProvider.future);
    await container.pump();
    final api = container.read(apiServiceProvider)!;
    check(api.authToken).equals('synthetic');
    final asked = api.captureAuthSnapshot();

    container.read(_announced.notifier).announce('synthetic');
    await container.pump();
    check(container.read(apiServiceProvider)).identicalTo(api);
    check(api.authToken).equals('synthetic');
    check(api.authSnapshotIsCurrent(asked)).isTrue();

    container.read(_announced.notifier).announce(null);
    await container.pump();
    check(api.authToken).isNull();

    // Another account's session is never this client's.
    session.set('other', account: 'egret');
    await container.pump();
    check(container.read(apiServiceProvider)?.authToken).isNull();
  });
}
