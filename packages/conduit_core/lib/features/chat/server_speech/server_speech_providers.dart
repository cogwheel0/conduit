import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';

import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_server_speech.dart';

import 'direct_server_speech.dart';
import 'direct_voice_provider_settings.dart';
import 'hermes_server_speech.dart';
import 'openwebui_server_speech.dart';
import 'server_speech.dart';

/// The Voice provider's connection with its settings.
typedef DirectVoiceProvider = ({
  DirectConnectionProfile profile,
  DirectVoiceProviderSettings settings,
});

/// The Voice provider, when the chosen connection still exists, is enabled,
/// and speaks the OpenAI-compatible API; null otherwise.
final directVoiceProviderProvider = Provider<DirectVoiceProvider?>((ref) {
  final settings = ref.watch(
    appSettingsProvider.select((settings) => settings.directVoiceProvider),
  );
  if (settings == null) return null;
  final profiles = ref.watch(directConnectionProfilesProvider).value;
  final profile = profiles
      ?.where((profile) => profile.id == settings.profileId)
      .firstOrNull;
  if (profile == null || !canBeVoiceProvider(profile)) return null;
  return (profile: profile, settings: settings);
});

/// The signed-in LibreChat account's speech engines, read once per account:
/// null while it loads, or when it cannot be read. A read that failed is
/// tried again once the device is back online (it was offline, say), or the
/// app back in the foreground (the server failed while the device stayed
/// online) -- straight away when that happened while the read was out.
final libreChatServerSpeechProvider = FutureProvider<LibreChatServerSpeech?>((
  ref,
) async {
  final api = ref.watch(libreChatApiServiceProvider);
  if (api == null) return null;
  var failed = false;
  var recovered = false;
  void recover() {
    if (failed) {
      ref.invalidateSelf();
    } else {
      recovered = true;
    }
  }

  ref.listen<bool>(isOnlineProvider, (_, online) {
    if (online) recover();
  });
  final resumed = ref
      .read(appLifecycleProvider)
      .changes
      .where((phase) => phase == AppLifecyclePhase.resumed)
      .listen((_) => recover());
  ref.onDispose(resumed.cancel);
  try {
    return await LibreChatServerSpeech.forServer(api);
  } catch (_) {
    failed = true;
    if (recovered && ref.mounted) ref.invalidateSelf();
    return null;
  }
});

/// Speech for the selected model's own backend, or null when it has none.
///
/// Hermes chats use their gateway's audio relay, which only the Desktop
/// Gateway serves. Direct and Apple chats use the Voice provider. LibreChat
/// chats use their server's speech engines. Every other model belongs to the
/// Open WebUI server. Audio is never sent to a backend the chat does not
/// belong to; without one the device engines are used.
final serverSpeechProviderProvider = Provider<ServerSpeechProvider?>(
  (ref) => serverSpeechProviderFor(ref.watch, ref.watch(selectedModelProvider)),
);

/// Reads a provider: `ref.watch` in [serverSpeechProviderProvider], or a
/// container's `read` for a host that names the model itself.
typedef ServerSpeechRead = T Function<T>(ProviderListenable<T> provider);

/// Speech for [model]'s own backend, as [serverSpeechProviderProvider]
/// answers for the selected model; [read] reads everything else.
///
/// The desktop daemon, which keeps no model selected per chat, asks this for
/// the model a window names. A LibreChat server's engines load once per
/// account ([libreChatServerSpeechProvider]): until they have, this answers
/// null for its models.
ServerSpeechProvider? serverSpeechProviderFor(
  ServerSpeechRead read,
  Model? model,
) {
  if (model != null && isLibreChatModel(model)) {
    return read(libreChatServerSpeechProvider).asData?.value;
  }
  if (model != null && isHermesModel(model)) {
    final service = read(hermesApiServiceProvider);
    return service is HermesDesktopApiService
        ? HermesServerSpeech(service)
        : null;
  }
  if (model != null && isLocallyMintedDirectModel(model)) {
    // The registry mutates in place; discovery is its invalidation signal.
    read(directModelDiscoveryProvider);
  }
  if (model != null &&
      isDeviceDirectModel(read(directModelRegistryProvider), model)) {
    final voice = read(directVoiceProviderProvider);
    if (voice == null) return const NoVoiceProvider();
    return DirectServerSpeech(
      profile: voice.profile,
      settings: voice.settings,
      clientPool: read(directHttpClientPoolProvider),
    );
  }
  final api = read(apiServiceProvider);
  if (api == null) return null;
  return OpenWebUiServerSpeech(
    api,
    canTranscribe: read(openWebUiDictationSwitchedOnProvider),
  );
}

/// Whether [model] is a Direct or Apple model run from this device, rather
/// than a Direct connection an Open WebUI server relays.
bool isDeviceDirectModel(DirectModelRegistry registry, Model model) {
  if (!isLocallyMintedDirectModel(model)) return false;
  final binding = registry.resolve(model);
  return binding == null || binding.source == DirectModelSource.device;
}
