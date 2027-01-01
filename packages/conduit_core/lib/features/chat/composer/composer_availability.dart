// What the chat composer offers for the selected model: the attachment kinds
// of its + panel, the `$` and `#` triggers, and a Hermes Desktop Gateway's
// busy-turn messages. The rules mobile's composer
// (lib/features/chat/widgets/modern_chat_input.dart) and the desktop daemon's
// `composer.options` share.
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/composer/composer_mentions.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directModelDiscoveryProvider;
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show isNativeHermesConversation;
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show isLibreChatModel;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';

/// Reads a provider: `ref.watch` or `ref.read` in a widget, a container's
/// `read` in the daemon.
typedef ComposerAvailabilityRead = T Function<T>(
  ProviderListenable<T> provider,
);

/// What the + panel may attach for [model], before a host counts the pickers
/// it has.
///
/// * LibreChat: files and images.
/// * Hermes: files (documents are read on the device and sent as text,
///   whatever the server reads), images only when the server reports
///   `inputImages`.
/// * Open WebUI and Direct: files and images by the model's capabilities;
///   the server's own files and a web page only on Open WebUI; a Direct MCP
///   server's content only for a Direct model with one enabled. An Open WebUI
///   account may have files, or web pages, switched off.
typedef ComposerAttachmentKinds = ({
  bool file,
  bool serverFile,
  bool image,
  bool web,
  bool mcpContent,
});

ComposerAttachmentKinds composerAttachmentKinds(
  ComposerAvailabilityRead read,
  Model? model,
) {
  if (model != null && isLibreChatModel(model)) {
    return (
      file: true,
      serverFile: false,
      image: true,
      web: false,
      mcpContent: false,
    );
  }
  if (model != null && isHermesModel(model)) {
    final inputImages =
        read(hermesCapabilitiesProvider).asData?.value.inputImages == true;
    return (
      file: true,
      serverFile: false,
      image: inputImages,
      web: false,
      mcpContent: false,
    );
  }
  final directMode = model != null && hasReservedDirectIdentity(model);
  // Read for its changes: the registry of Direct models announces none itself.
  if (directMode) read(directModelDiscoveryProvider);
  final attaching = model != null && attachingAllowedFor(read, model);
  final imageInput = attaching && modelTakesImages(read, model);
  final fileInput = attaching && modelTakesFiles(read, model);
  final mcpContent =
      directMode &&
      read(directMcpServersProvider).maybeWhen(
        data: (servers) => servers.any((server) => server.enabled),
        orElse: () => false,
      );
  return (
    file: fileInput,
    serverFile: !directMode && fileInput,
    image: imageInput,
    web: !directMode && webPagesAllowedFor(read, model),
    mcpContent: mcpContent,
  );
}

/// [composerAttachmentKinds] while the message box has no model, where a file
/// waits for one (`MediaUploadCoordinator`, as on the phones): whether the
/// model reads it is said once it is there. What the server keeps waits for
/// nothing, and an account that may not add files is not offered them. [chat]
/// is the one shown, null for a new one.
ComposerAttachmentKinds composerAttachmentKindsBeforeModel(
  ComposerAvailabilityRead read,
  Conversation? chat,
) {
  final waits =
      isDirectLocalConversation(chat) ||
      read(openWebUiAttachingSwitchedOnProvider);
  return (
    file: waits,
    serverFile: false,
    image: waits,
    web: webPagesAllowedFor(read, null) && !demoIsOn(read),
    mcpContent: false,
  );
}

/// [ComposerAttachmentKinds.image] for a [model] not selected yet, once a
/// Hermes server has said what it takes.
Future<bool> modelTakesPictures(
  ComposerAvailabilityRead read,
  Model model,
) async {
  if (isLibreChatModel(model)) return true;
  if (!isHermesModel(model)) return modelTakesImages(read, model);
  return (await read(hermesCapabilitiesProvider.future)).inputImages;
}

/// Whether the Hermes connection in use takes files that a host holds
/// itself (the desktop's, which never go to Open WebUI): a Desktop Gateway
/// that stages uploads, once it has said so, and while it is asked again
/// (each session reports the gateway's contract). The API server, and an
/// older gateway without `file.attach`, take none. The phone reads a Hermes
/// chat's documents on the device instead ([composerAttachmentKinds]).
bool? hermesGatewayTakesFiles(ComposerAvailabilityRead read) =>
    hermesConnectionTakesFiles(
      read(hermesConfigProvider),
      read(hermesCapabilitiesProvider).value,
    );

/// [hermesGatewayTakesFiles] for a [config] and the [capabilities] its
/// gateway answered: null while that is not known (not asked yet, or the
/// gateway could not say), so a host waits and asks again rather than
/// refuse.
bool? hermesConnectionTakesFiles(
  HermesConfig config,
  HermesCapabilities? capabilities,
) {
  if (config.mode != HermesBackendMode.desktopGateway) return false;
  if (capabilities == null) return null;
  if (capabilities.desktopUploads) return true;
  return capabilities.desktopUploadsKnown ? false : null;
}

/// Whether `$` lists Open WebUI skills for [model]: an Open WebUI account,
/// and a model that is not Hermes, LibreChat or minted on the device.
bool composerSkillsAvailable(ComposerAvailabilityRead read, Model? model) {
  if (!read(openWebUiAccountAvailableProvider)) return false;
  return mentionsGoAsMarkup(model);
}

/// Whether a model or a skill picked in the message box goes to [model] as
/// Open WebUI's markup (`ComposerMention.wireToken`), which only its server
/// reads. A Hermes, LibreChat or Direct turn is sent the text as shown, also
/// for a name picked before the model was changed.
bool mentionsGoAsMarkup(Model? model) =>
    model == null ||
    (!isHermesModel(model) &&
        !isLibreChatModel(model) &&
        !isLocallyMintedDirectModel(model));

/// The skills among [mentions], by name, that do nothing in a message to [model]: it
/// is sent their names as plain text ([mentionsGoAsMarkup]), which the box says.
List<String> skillsLeftOut(Iterable<ComposerMention> mentions, Model? model) =>
    mentionsGoAsMarkup(model)
    ? const []
    : [
        for (final mention in mentions)
          if (mention.kind == ComposerMentionKind.skill) mention.label,
      ];

/// Whether `#` lists context for [model]: Open WebUI notes, knowledge and
/// files, which a Hermes or LibreChat turn cannot resolve, and an account may
/// have switched off ([attachingAllowedFor]).
bool composerContextAvailable(ComposerAvailabilityRead read, Model? model) =>
    model == null ||
    (!isHermesModel(model) &&
        !isLibreChatModel(model) &&
        attachingAllowedFor(read, model));

/// Whether a Hermes Desktop Gateway takes the messages typed in [chat] while
/// [model] answers there, to steer the turn or as the next one: in a chat
/// Hermes keeps, or a new one ([chat] null). A turn it starts by itself has no
/// place in a chat kept elsewhere: that one queues them here.
bool hermesTakesBusyMessages(
  ComposerAvailabilityRead read,
  Model? model,
  Conversation? chat,
) =>
    isHermesDesktopComposer(read, model) &&
    (chat == null || isNativeHermesConversation(chat));

/// Whether [model] sends to a Hermes Desktop Gateway.
bool isHermesDesktopComposer(ComposerAvailabilityRead read, Model? model) =>
    model != null &&
    isHermesModel(model) &&
    read(hermesConfigProvider).mode == HermesBackendMode.desktopGateway;

/// Whether a running turn of [model] can be redirected, keeping its work so
/// far (Hermes Desktop's Redirect): a Desktop Gateway that serves
/// `session.redirect`, which it says once a chat is open on it.
bool composerRedirectAvailable(
  ComposerAvailabilityRead read,
  Model? model,
  Conversation? chat,
) {
  if (!hermesTakesBusyMessages(read, model, chat)) return false;
  // Read so that a host recomputes once the gateway's contract is known.
  read(hermesDesktopContractProvider);
  final service = read(hermesApiServiceProvider);
  return service is HermesDesktopApiService && service.redirectAvailable;
}
