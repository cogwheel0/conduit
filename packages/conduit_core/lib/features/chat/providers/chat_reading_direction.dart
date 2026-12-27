import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart'
    show goesToOpenWebUi;
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';

final _serverInterfaceDefaultsProvider =
    FutureProvider.autoDispose<ServerInterfaceDefaults?>((ref) async {
      final api = ref.watch(apiServiceProvider);
      if (api == null || !ref.watch(isAuthenticatedProvider2)) return null;
      return api.getServerInterfaceDefaults();
    });

/// Which way the open chat's messages read: as the Open WebUI account's
/// Interface settings say, in a chat of that account's; in any other, and
/// until the settings are read, each paragraph as its own text does.
final chatReadingDirectionProvider = Provider.autoDispose<ChatTextDirection>((
  ref,
) {
  if (!goesToOpenWebUi(ref.watch)) return ChatTextDirection.auto;
  final settings = ref.watch(rawUserSettingsProvider).value;
  if (settings == null) return ChatTextDirection.auto;
  return InterfaceSettings.fromUserSettings(
    settings,
    serverDefaults: ref.watch(_serverInterfaceDefaultsProvider).value?.ui,
  ).chatDirection;
});
