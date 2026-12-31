import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart'
    show
        PersonalConnectionsAccess,
        PersonalConnectionsBlock,
        personalConnectionsAccessProvider;
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'settled.dart';

/// A server feature's rule ([read]) once the backend config and the
/// account's permissions have settled: nothing watches them here, so a cold
/// read would see them loading.
///
/// The config cached at connect time can be read before sign-in, when the
/// server leaves its feature flags out. When [stale] says the answer may be
/// that cached config's, the config is read again once and [read] asked
/// again. Every service that offers a server feature (the composer's tools,
/// personal connections, webhooks) asks through here, so none of them
/// answers from a pre-sign-in config while another refreshes it.
Future<T> readServerRule<T>(
  ProviderContainer container,
  T Function() read, {
  required bool Function(T value) stale,
}) async {
  // Each read starts right before it is awaited: one started early and
  // failing while another is awaited would be an error nobody handles.
  Future<void> settled(Future<Object?> Function() source) async {
    try {
      await source();
    } on Object {
      // A failed source reads as a refusal, as core's rules have it.
    }
  }

  Future<void> config() =>
      settled(() => readSettled(container, backendConfigProvider.future));

  await config();
  await settled(() => readSettled(container, userPermissionsProvider.future));
  // An account that settles meanwhile starts the config over: still loading, it
  // would read as a refusal, and be asked for once more.
  if (container.read(backendConfigProvider).isLoading) await config();
  var value = read();
  if (stale(value)) {
    try {
      await container
          .read(backendConfigProvider.notifier)
          .refresh(firstWillDo: true);
    } on Object {
      // Still off, then.
    }
    value = read();
  }
  return value;
}

/// Whether something of the Open WebUI server is there for its account by
/// [available], once the server's settings and the account's permissions were
/// read: a no that is old, or whose last read failed, is asked for once more.
/// True also where that can't be known: the read of the data says so then, and
/// it is no refusal.
Future<bool> offeredOrUnread(
  ProviderContainer container,
  ProviderListenable<bool> available, {
  required bool? Function(BackendConfig config) switchedOn,
}) async {
  if (container.read(available)) return true;
  if (container.read(apiServiceProvider) == null) return false;
  const wait = Duration(seconds: 10);
  try {
    // The config answers with its cached copy first and refreshes behind it,
    // so right after a sign-in the rule can still read the old one.
    await container
        .read(backendConfigProvider.notifier)
        .refresh()
        .timeout(wait);
    await readSettled(container, userPermissionsProvider.future).timeout(wait);
    if (container.read(available)) return true;
    await container
        .read(userPermissionsRereadsProvider)
        .mayHaveChanged()
        .timeout(wait);
  } on Object {
    // A failed read leaves the server's last word.
  }
  return container.read(available) ||
      accountPermissionsUnread(container.read, switchedOn: switchedOn) != null;
}

/// Whether the signed-in account may use personal connections now
/// ([readServerRule] over core's rule).
Future<PersonalConnectionsAccess> readPersonalConnectionsAccess(
  ProviderContainer container,
) async {
  if (container.read(apiServiceProvider) == null) {
    return const PersonalConnectionsAccess.blocked(
      PersonalConnectionsBlock.noAccount,
    );
  }
  return readServerRule(
    container,
    () => container.read(personalConnectionsAccessProvider),
    stale: (access) => access.block == PersonalConnectionsBlock.serverDisabled,
  );
}
