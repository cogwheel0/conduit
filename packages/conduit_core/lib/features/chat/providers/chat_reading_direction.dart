import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart'
    show goesToOpenWebUi;
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/persistence/last_interface_settings.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';

final _serverInterfaceDefaultsProvider =
    FutureProvider.autoDispose<ServerInterfaceDefaults?>((ref) async {
      final api = ref.watch(apiServiceProvider);
      if (api == null || !ref.watch(isAuthenticatedProvider2)) return null;
      return api.getServerInterfaceDefaults();
    });

/// Which way the open chat's messages read: as the Open WebUI account's
/// Interface settings say, or said last until they are read, in a chat of that
/// account's; in any other each paragraph as its own text does.
final chatReadingDirectionProvider = Provider.autoDispose<ChatTextDirection>((
  ref,
) {
  if (!goesToOpenWebUi(ref.watch)) return ChatTextDirection.auto;
  final account = ref.watch(apiServiceProvider)?.serverConfig.id;
  final own = ref.watch(rawUserSettingsProvider);
  final server = ref.watch(_serverInterfaceDefaultsProvider);
  if (account == null) return ChatTextDirection.auto;
  if (own.value == null) {
    return lastInterfaceSettings(account)?.chatDirection ??
        ChatTextDirection.auto;
  }
  final defaults = interfaceDefaultsOf(
    account,
    server.value ?? const ServerInterfaceDefaults(known: false),
  );
  final settings = InterfaceSettings.fromUserSettings(
    own.value,
    serverDefaults: defaults,
  );
  // While one is read again, its value can be another account's.
  if (defaults != null && !own.isLoading && !server.isLoading) {
    unawaited(keepInterfaceSettings(account, settings));
  }
  return settings.chatDirection;
});
