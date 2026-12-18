/// A send refused while inbuilt Tailscale was not ready waits in the outbox
/// (#1860); the node becoming ready pulls, and sends what the refusal held.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleReadyProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_core/testing.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  test('becoming ready pulls and sends what the refusal held, once; losing '
      'it does neither', () {
    fakeAsync((async) {
      final sync = _RecordingSync();
      final ready = NotifierProvider<_Flag, bool>(_Flag.new);
      final container = ProviderContainer(
        overrides: [
          appLifecycleProvider.overrideWithValue(FakeAppLifecycle()),
          isAuthenticatedProvider2.overrideWithValue(false),
          isOnlineProvider.overrideWithValue(true),
          appDatabaseProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWithValue(null),
          libreChatSyncEngineProvider.overrideWithValue(null),
          primarySyncProvider.overrideWithValue(sync),
          tailscaleReadyProvider.overrideWith((ref) => ref.watch(ready)),
        ],
      );
      addTearDown(container.dispose);
      // Held as the app's startup listeners hold it.
      container.listen(syncTriggersProvider, (_, _) {});
      async.elapse(Duration.zero);
      check(sync.calls).isEmpty();

      container.read(ready.notifier).value = true;
      async.elapse(Duration.zero);
      check(sync.calls)
          .deepEquals(['pull:tailscale-ready', 'drain-after-tailscale']);

      container.read(ready.notifier).value = false;
      async.elapse(Duration.zero);
      check(sync.calls).length.equals(2);
    });
  });
}

final class _RecordingSync implements PrimarySync {
  final List<String> calls = [];

  @override
  bool get canSync => true;

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    calls.add('pull:$reason');
    return null;
  }

  @override
  Future<void> drainNow() async => calls.add('drain-now');

  @override
  Future<void> drainOutbox() async => calls.add('drain-outbox');

  @override
  Future<void> drainAfterTailscaleReady() async =>
      calls.add('drain-after-tailscale');

  @override
  Future<void> reconcileNow() async {}

  @override
  Future<Conversation?> pullChatNow(String chatId) async => null;
}

final class _Flag extends Notifier<bool> {
  @override
  bool build() => false;

  set value(bool next) => state = next;
}
