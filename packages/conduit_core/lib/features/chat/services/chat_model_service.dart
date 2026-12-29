import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show chatStorageKindOf;
import 'package:conduit_core/services/direct_replay_output.dart'
    show kSavedOnDirectConnectionMetadataKey, savedOnDirectConnection;

/// Where a model's words go. A chat changes from one to another only by the
/// user's hand: when its model is gone, an automatic choice may stand in for
/// it only within the same service.
///
/// Each Direct connection is a service of its own, and so is each of Apple's
/// two: On-Device answers here, Private Cloud Compute does not. An account's
/// server, its hidden models and coding agents included, is one, as are the
/// LibreChat account's and the Hermes connection in use.
extension type const ModelService._(String _name) {
  factory ModelService.of(Model model) =>
      switch (directBindingOf(model)?.profileId) {
        final profile? => ModelService._('direct:$profile'),
        null when isHermesModel(model) => _hermes,
        null when isLibreChatModel(model) => _libreChat,
        null => openWebUi,
      };

  /// The service of the model [chat] was saved with as [id], for one no
  /// longer listed. A server may name a model of its own like a Direct one:
  /// in an account's chat, only what the app saved with it
  /// ([savedOnDirectConnection]), or an answer that came over a Direct
  /// connection, says that it is one.
  factory ModelService.saved(String id, Conversation? chat) {
    final direct = DirectModelId.decode(id);
    if (direct != null &&
        (chatStorageKindOf(chat) != ChatStorageKind.openWebUi ||
            chat!.metadata[kSavedOnDirectConnectionMetadataKey] == id ||
            chat.messages.any(
              (m) =>
                  m.model == id && m.metadata?['transport'] == kDirectTransport,
            ))) {
      return ModelService._('direct:${direct.profileId}');
    }
    if (id.startsWith(kHermesModelIdPrefix) ||
        isNativeHermesConversation(chat)) {
      return _hermes;
    }
    return id.startsWith(kLibreChatModelIdPrefix) ||
            chatStorageKindOf(chat) == ChatStorageKind.libreChat
        ? _libreChat
        : openWebUi;
  }

  /// The Direct connection [profileId].
  const ModelService.direct(String profileId) : this._('direct:$profileId');

  /// The service of an answer written by model [id] in [chat], which was asked
  /// for by [transport]: the answer itself says that it came over a Direct
  /// connection, also where [chat] is from before it, or it is an earlier
  /// version of the one shown.
  factory ModelService.ofAnswer(
    String id,
    Conversation? chat, {
    required Object? transport,
  }) => switch (DirectModelId.decode(id)) {
    final direct? when transport == kDirectTransport => ModelService.direct(
      direct.profileId,
    ),
    _ => ModelService.saved(id, chat),
  };

  /// The service that [name] was stored for ([storedAs]).
  const ModelService.stored(String name) : this._(name);

  /// Its name in what this device keeps. A Hermes connection's own is not in it.
  String get storedAs => _name;

  static const _hermes = ModelService._('hermes');
  static const _libreChat = ModelService._('libreChat');

  /// The Open WebUI account's own.
  static const openWebUi = ModelService._('openWebUi');

  bool get isOpenWebUi => this == openWebUi;
  bool get isHermes => this == _hermes;
  bool get isLibreChat => this == _libreChat;
  bool get isDirect => _name.startsWith('direct:');
}
