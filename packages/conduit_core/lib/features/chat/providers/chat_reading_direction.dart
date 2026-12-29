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
  final own = _said(ref.watch(rawUserSettingsProvider));
  final server = _said(ref.watch(_serverInterfaceDefaultsProvider));
  if (account == null) return ChatTextDirection.auto;
  if (own == null) {
    return lastInterfaceSettings(account)?.chatDirection ??
        ChatTextDirection.auto;
  }
  final defaults = interfaceDefaultsOf(
    account,
    server ?? const ServerInterfaceDefaults(known: false),
  );
  final settings = InterfaceSettings.fromUserSettings(
    own,
    serverDefaults: defaults,
  );
  if (server != null && defaults != null) {
    unawaited(keepInterfaceSettings(account, settings));
  }
  return settings.chatDirection;
});

/// What [answer] says of the account in use. While it is read again, or that has
/// failed, its value can be the last account's.
T? _said<T>(AsyncValue<T> answer) =>
    answer.isLoading || answer.hasError ? null : answer.value;
