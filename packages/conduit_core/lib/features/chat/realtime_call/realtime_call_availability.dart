import 'dart:async';

import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/token_validator.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        UsesModel,
        chatModelNow,
        chatOwnsSelection,
        openChatIsOnAnotherHermesConnection;
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart'
    show hermesConnectionIdentity;
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/server_tls_http_client_factory.dart';
import 'package:conduit_core/services/settings_service.dart';

import 'realtime_bridge_transport.dart';
import 'realtime_call_ports.dart';

/// Builds the device's realtime audio engine, or returns null on a host
/// without one; calls are then Standard.
final realtimePcmAudioFactoryProvider =
    Provider<RealtimePcmAudioPort? Function()>((ref) => () => null);

/// Builds the device's WebRTC call, or returns null on a host without one;
/// Hermes calls are then Standard.
final realtimeWebRtcMediaFactoryProvider =
    Provider<RealtimeWebRtcMediaPort? Function()>((ref) => () => null);

/// Finds the realtime voice for a call with a model; see
/// [resolveRealtimeCallRoute].
final realtimeCallRouteResolverProvider =
    Provider<
      Future<RealtimeCallRoute> Function(Model model, {bool newChat})
    >(
      (ref) =>
          (model, {newChat = false}) =>
              resolveRealtimeCallRoute(ref, model, newChat: newChat),
    );

/// The override that makes a chat session scope find its call's voice for
/// the scope's own chat: the open conversation and whether it is temporary
/// are the scope's.
List<Override> chatSessionScopedRealtimeCallOverrides() => <Override>[
  realtimeCallRouteResolverProvider.overrideWith(
    (ref) =>
        (model, {newChat = false}) =>
            resolveRealtimeCallRoute(ref, model, newChat: newChat),
  ),
];

/// Why a call runs as a Standard call instead of a realtime one.
enum RealtimeCallBlock {
  /// The user chose Standard calls.
  standardChosen,

  /// Temporary chats keep Standard calls.
  temporaryChat,

  /// The model's backend has no realtime voice Conduit can use.
  unsupportedBackend,

  /// The Voice provider has no realtime model, voice or transcription model.
  voiceProviderIncomplete,

  /// The Open WebUI server has realtime calls off, or predates them.
  serverRealtimeOff,

  /// The account may not call, or its permissions could not be read.
  callNotPermitted,

  /// The account signed in with an API key, which realtime calls refuse.
  noSessionToken,

  /// The Hermes profile does not run voice calls through GPT-Live, has no
  /// OpenAI key for it, or could not say.
  hermesVoiceLiveOff,

  /// The chat's Hermes session is on another saved connection than the one in
  /// use, which would hear the call. A Standard call's first words offer to
  /// switch, as a typed message does.
  hermesOtherConnection,
}

/// The voice a realtime call with a model would use, or why it has none: a
/// [bridge] for Open WebUI and Direct, or the [hermes] gateway that opens a
/// GPT-Live call.
typedef RealtimeCallRoute = ({
  RealtimeBridgeTransport? bridge,
  HermesDesktopApiService? hermes,
  RealtimeCallBlock? block,
});

RealtimeCallRoute _blocked(RealtimeCallBlock block) =>
    (bridge: null, hermes: null, block: block);

/// Whether [service], found for a realtime call, may still open it: its
/// connection is the one in use, and the open chat's session is on it. Asked
/// again as the call is set up, as either can change until then.
bool hermesMayOpenCall(Ref ref, HermesDesktopApiService service) =>
    hermesConnectionIdentity(service.config) ==
        hermesConnectionIdentity(ref.read(hermesConfigProvider)) &&
    !openChatIsOnAnotherHermesConnection(ref);

/// Finds the realtime voice for a call with [model] in the open chat, or in
/// the new chat the call starts when [newChat]: Open WebUI's own when its
/// server offers one, the Voice provider for Direct and Apple chats. Fails
/// closed: anything unknown makes the call Standard.
Future<RealtimeCallRoute> resolveRealtimeCallRoute(
  Ref ref,
  Model model, {
  bool newChat = false,
}) async {
  if (ref.read(appSettingsProvider).voiceCallMode == VoiceCallMode.standard) {
    return _blocked(RealtimeCallBlock.standardChosen);
  }
  // A call that starts a new chat is not in the one open now, and the new
  // chat starts temporary as a new chat does: when the server enforces it, or
  // settings say so.
  final active = newChat ? null : ref.read(activeConversationProvider);
  final temporary = newChat
      ? newChatStartsTemporary(ref.read, model)
      : openChatIsTemporary(ref.read);
  // A Hermes session is kept by Hermes under a `local:` id of this app's:
  // that is no temporary chat (the user's temporary chats still are).
  final hermesSession =
      isHermesModel(model) && isHermesSessionConversation(active);
  if (temporary ||
      (active != null && isTemporaryChat(active.id) && !hermesSession)) {
    return _blocked(RealtimeCallBlock.temporaryChat);
  }
  // The voice hears all that is said: in the open chat, only its own model's.
  // As a Standard call, each turn asks for that model, or is refused.
  if (active != null && chatOwnsSelection(ref.read)) {
    final own = switch (chatModelNow(ref.read, active)) {
      UsesModel(:final model) => model,
      _ => null,
    };
    // Two services can have a model of the same id.
    if (own?.id != model.id ||
        ModelService.of(own!) != ModelService.of(model)) {
      return _blocked(RealtimeCallBlock.unsupportedBackend);
    }
  }
  // Hermes keeps the OpenAI key and opens GPT-Live calls itself, from its
  // Desktop Gateway; the Responses API server has no voice.
  if (isHermesModel(model)) {
    final service = ref.read(hermesApiServiceProvider);
    if (service is! HermesDesktopApiService) {
      return _blocked(RealtimeCallBlock.unsupportedBackend);
    }
    // The model's id does not say which connection it is from.
    if (!newChat && openChatIsOnAnotherHermesConnection(ref)) {
      return _blocked(RealtimeCallBlock.hermesOtherConnection);
    }
    try {
      final status = await service.voiceLiveStatus().timeout(
        const Duration(seconds: 3),
      );
      if (!status.gptLive || !status.available) {
        return _blocked(RealtimeCallBlock.hermesVoiceLiveOff);
      }
    } on Object {
      return _blocked(RealtimeCallBlock.hermesVoiceLiveOff);
    }
    if (!newChat && !hermesMayOpenCall(ref, service)) {
      return _blocked(RealtimeCallBlock.hermesOtherConnection);
    }
    return (bridge: null, hermes: service, block: null);
  }

  if (isDeviceDirectModel(ref.read(directModelRegistryProvider), model)) {
    final voice = ref.read(directVoiceProviderProvider);
    final settings = voice?.settings;
    final realtimeModel = settings?.realtimeModel;
    final realtimeVoice = settings?.realtimeVoice;
    final transcriptionModel = settings?.transcriptionModel;
    if (voice == null ||
        realtimeModel == null ||
        realtimeVoice == null ||
        transcriptionModel == null) {
      return _blocked(RealtimeCallBlock.voiceProviderIncomplete);
    }
    return (
      hermes: null,
      bridge: DirectRealtimeBridge(
        profile: voice.profile,
        model: realtimeModel,
        voice: realtimeVoice,
        transcriptionModel: transcriptionModel,
        instructions: settings!.realtimeInstructions,
      ),
      block: null,
    );
  }
  // A Direct connection relayed through Open WebUI is not a server model, and
  // the server's bridge only takes server models.
  if (isLocallyMintedDirectModel(model)) {
    return _blocked(RealtimeCallBlock.unsupportedBackend);
  }

  final api = ref.read(apiServiceProvider);
  final config = settledServerAnswer(ref.read(backendConfigProvider));
  if (config?.enableRealtimeCall != true ||
      config?.serverId != api?.serverConfig.id) {
    return _blocked(RealtimeCallBlock.serverRealtimeOff);
  }
  final permitted = await ref
      .read(chatCallPermittedProvider.future)
      .timeout(const Duration(seconds: 3), onTimeout: () => null);
  if (permitted != true) return _blocked(RealtimeCallBlock.callNotPermitted);
  final token = api?.authToken;
  if (api == null || token == null || TokenValidator.isApiKey(token)) {
    return _blocked(RealtimeCallBlock.noSessionToken);
  }
  final server = api.serverConfig;
  final chatId = active?.id;
  return (
    hermes: null,
    bridge: OpenWebUiRealtimeBridge(
      server: server,
      token: token,
      modelId: model.id,
      strings: ref.read(coreStringsProvider),
      // A chat the server has not created yet is not named.
      chatId: chatId == null || chatId.contains(':') ? null : chatId,
      terminalId: terminalAgentTerminalId(model),
      httpClient: ServerTlsHttpClientFactory.requiresCustomHttpClient(server)
          ? ServerTlsHttpClientFactory.createHttpClient(server)
          : null,
    ),
    block: null,
  );
}
