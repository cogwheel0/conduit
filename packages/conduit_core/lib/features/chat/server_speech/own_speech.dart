/// Whose server hears what is said, or is given words to say: the one of the
/// chat, note, channel or answer they belong to. What names none has none and
/// stays on the device; the model selected in the app is no answer for it.
///
/// The phones and the desktop daemon ask here, and nowhere else.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show modelForId;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ChatModelRead,
        FindingModel,
        NoModel,
        UsesModel,
        chatModelNow,
        hermesChatIsElsewhere;
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/shared_link_chat.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/read_settled.dart';
import 'package:riverpod/riverpod.dart';

import 'server_speech.dart';
import 'server_speech_providers.dart';

/// The accounts in charge at one moment.
typedef SpeechAccounts = ({
  Object openWebUi,
  String? libreChat,
  String? hermes,
});

SpeechAccounts speechAccounts(ServerSpeechRead read) => (
  openWebUi: read(openWebUiAuthSessionEpochProvider),
  libreChat: read(activeLibreChatAccountProvider)?.id,
  hermes: read(hermesActiveConnectionIdProvider),
);

/// Whose an answer to read aloud is, as it was when Read Aloud was pressed:
/// the chat it is in (null for a Hermes session and a shared link), the model
/// that wrote what is shown of it, and the accounts in charge. A reading keeps
/// it, for a retry too.
class AnswerOwner {
  const AnswerOwner({
    required this.chatId,
    required this.chat,
    required this.model,
    required this.accounts,
  });

  /// Of an answer [model] wrote in the chat open now.
  factory AnswerOwner.open(ServerSpeechRead read, {required String? model}) {
    final chat = read(activeConversationProvider);
    return AnswerOwner(
      chatId: chat?.id ?? '',
      chat: chat,
      model: model,
      accounts: speechAccounts(read),
    );
  }

  final String chatId;
  final Conversation? chat;
  final String? model;
  final SpeechAccounts accounts;

  /// Whether the accounts its chat and its model belong to are still the ones
  /// in charge. Otherwise its words are given to nobody.
  bool isCurrent(ServerSpeechRead read) {
    final keeper = chatStorageKindOf(chat);
    if (keeper == ChatStorageKind.directLocal) return true;
    final now = speechAccounts(read);
    final service = ModelService.saved(model?.trim() ?? '', chat);
    final session = chatId.startsWith(kHermesSessionConversationIdPrefix);
    if ((session || service.isHermes) && now.hermes != accounts.hermes) {
      return false;
    }
    if (keeper == ChatStorageKind.libreChat || service.isLibreChat) {
      return now.libreChat == accounts.libreChat;
    }
    return session || identical(now.openWebUi, accounts.openWebUi);
  }

  /// The speech of the backend that wrote it: its words are given to no other.
  /// Only while it [isCurrent].
  Future<ServerSpeechProvider?> speech(ProviderContainer container) async {
    if (chatId.startsWith(kHermesSessionConversationIdPrefix)) {
      return _hermesSpeech(container.read, chat);
    }
    // A shared link's chat came from the Open WebUI server, which has its
    // words.
    if (isSharedLinkChatId(chatId) && (model?.trim() ?? '').isEmpty) {
      return openWebUiSpeech(container.read);
    }
    return speechOfSavedModel(container, model, chat);
  }
}

/// The Open WebUI server's speech: its own chats', a note's, a channel's.
ServerSpeechProvider? openWebUiSpeech(ServerSpeechRead read) =>
    serverSpeechProviderFor(read, null);

/// [openWebUiSpeech] for what is said into a note or a channel of the account
/// in charge now: once another is, it takes nothing more
/// ([SpeechAccountChangedException]).
ServerSpeechProvider? accountSpeech(ServerSpeechRead read) {
  final speech = openWebUiSpeech(read);
  if (speech == null) return null;
  final session = read(openWebUiAuthSessionEpochProvider);
  return _AccountSpeech(
    speech,
    () => identical(session, read(openWebUiAuthSessionEpochProvider)),
  );
}

/// What was said is another account's than the one in charge by now: it was
/// sent nowhere.
final class SpeechAccountChangedException implements Exception {
  const SpeechAccountChangedException();
}

final class _AccountSpeech implements ServerSpeechProvider {
  const _AccountSpeech(this._speech, this._isCurrent);

  final ServerSpeechProvider _speech;
  final bool Function() _isCurrent;

  void _require() {
    if (!_isCurrent()) throw const SpeechAccountChangedException();
  }

  @override
  ServerSpeechSource get source => _speech.source;
  @override
  bool get canTranscribe => _speech.canTranscribe;
  @override
  bool get canSynthesize => _speech.canSynthesize;
  @override
  bool get offersVoiceChoice => _speech.offersVoiceChoice;

  @override
  Future<String> transcribe(
    Uint8List audio, {
    required String fileName,
    required String mimeType,
    String? language,
  }) async {
    _require();
    return _speech.transcribe(
      audio,
      fileName: fileName,
      mimeType: mimeType,
      language: language,
    );
  }

  @override
  Future<SynthesizedSpeech> synthesize(
    String text, {
    String? preferredVoice,
    double? speed,
  }) async {
    _require();
    return _speech.synthesize(
      text,
      preferredVoice: preferredVoice,
      speed: speed,
    );
  }
}

/// The speech of the service the open chat's next message goes to, or of the
/// new chat's, as far as is known now: a LibreChat server says how it speaks
/// once per account ([warmOpenChatSpeech]).
///
/// Where the chat is kept comes first. One kept on this device takes messages
/// for this device's own connections alone, though a default model may stand in
/// for its own; a LibreChat server's takes its own. In any other the model
/// decides, and with that gone, only Open WebUI hears a chat of its own.
ServerSpeechProvider? openChatSpeech(ChatModelRead read) {
  final chat = read(activeConversationProvider);
  if (isHermesSessionConversation(chat)) return _hermesSpeech(read, chat);
  final keeper = chatStorageKindOf(chat);
  if (keeper == ChatStorageKind.libreChat) {
    return read(libreChatServerSpeechProvider).asData?.value;
  }
  final model = switch (chatModelNow(read, chat)) {
    UsesModel(:final model) => model,
    FindingModel(:final shown) => shown,
    NoModel() => null,
  };
  if (keeper == ChatStorageKind.directLocal &&
      (model == null ||
          !isDeviceDirectModel(read(directModelRegistryProvider), model))) {
    return null;
  }
  if (model != null) {
    return isHermesModel(model)
        ? _hermesSpeech(read, chat)
        : serverSpeechProviderFor(read, model);
  }
  if (chat == null) return null;
  final named = chat.model?.trim() ?? '';
  return _isOpenWebUis(ModelService.saved(named, chat), named, chat)
      ? openWebUiSpeech(read)
      : null;
}

/// [openChatSpeech] for a reply that model [modelId] writes in the open chat,
/// whichever is chosen by now. One no list has says by its id whose it is; a
/// Direct one has nobody then.
ServerSpeechProvider? speechOfReply(ChatModelRead read, String modelId) {
  final chat = read(activeConversationProvider);
  final keeper = chatStorageKindOf(chat);
  if (isHermesSessionConversation(chat) ||
      keeper == ChatStorageKind.libreChat) {
    return openChatSpeech(read);
  }
  final model = [
    ?read(selectedModelProvider),
    ...?read(modelsProvider).value,
  ].where((model) => model.id == modelId).firstOrNull;
  if (keeper == ChatStorageKind.directLocal &&
      (model == null ||
          !isDeviceDirectModel(read(directModelRegistryProvider), model))) {
    return null;
  }
  final service = model == null
      ? ModelService.saved(modelId, chat)
      : ModelService.of(model);
  if (service.isHermes) return _hermesSpeech(read, chat);
  if (model != null) return serverSpeechProviderFor(read, model);
  return _unlisted(modelId) != null && _isOpenWebUis(service, modelId, chat)
      ? openWebUiSpeech(read)
      : null;
}

/// Has a LibreChat server say how it speaks, so that [openChatSpeech] knows by
/// the time of a call's first reply. Nobody waits for it.
void warmOpenChatSpeech(ProviderContainer container) =>
    unawaited(_libreChatSpeech(container));

/// Who hears what is dictated into a message box: the open chat's service, or
/// what the page around the box says instead, as a channel's does.
final composerSpeechProvider = Provider<ServerSpeechProvider? Function()>(
  (ref) =>
      () => openChatSpeech(ref.read),
);

/// The speech of [model]'s backend, by the core's rule; none for no model.
Future<ServerSpeechProvider?> speechOfModel(
  ProviderContainer container,
  Model? model,
) async {
  if (model == null) return null;
  return isLibreChatModel(model)
      ? _libreChatSpeech(container)
      : serverSpeechProviderFor(container.read, model);
}

/// The speech of the backend of model [id], as a window names it.
Future<ServerSpeechProvider?> speechOfModelId(
  ProviderContainer container,
  String id,
) async => speechOfModel(container, await _model(container, id));

/// The speech of the service [chat] was saved with model [id] on. None once
/// that service no longer offers it, but for a server that keeps the chat. What
/// names no model is Open WebUI's only in a chat known to be kept there.
Future<ServerSpeechProvider?> speechOfSavedModel(
  ProviderContainer container,
  String? id,
  Conversation? chat,
) async {
  if (isHermesSessionConversation(chat)) {
    return _hermesSpeech(container.read, chat);
  }
  final named = id?.trim() ?? '';
  final service = ModelService.saved(named, chat);
  if (_isLibreChats(service, chat)) return _libreChatSpeech(container);
  if (service.isOpenWebUi && !_isOpenWebUis(service, named, chat)) return null;
  if (named.isEmpty) {
    return service.isOpenWebUi ? openWebUiSpeech(container.read) : null;
  }
  if (service.isHermes && hermesChatIsElsewhere(container.read, chat)) {
    return null;
  }
  final model = await _model(container, named, of: service);
  return model != null && ModelService.of(model) == service
      ? speechOfModel(container, model)
      : null;
}

/// Whether [service], which model id [named] of [chat] says, really is Open
/// WebUI. Every id that says no other service passes for its own: in a chat
/// kept on this device it is not, and none at all only in a chat kept there.
bool _isOpenWebUis(ModelService service, String named, Conversation? chat) =>
    service.isOpenWebUi &&
    switch (chatStorageKindOf(chat)) {
      ChatStorageKind.openWebUi => true,
      ChatStorageKind.directLocal => false,
      _ => named.isNotEmpty,
    };

/// Whether [chat] is kept by the LibreChat server whose [service] it is: every
/// answer in it is that server's, whatever its model is called.
bool _isLibreChats(ModelService service, Conversation? chat) =>
    service.isLibreChat && chatStorageKindOf(chat) == ChatStorageKind.libreChat;

/// The Hermes gateway's, unless [chat]'s session is on another one.
ServerSpeechProvider? _hermesSpeech(ChatModelRead read, Conversation? chat) =>
    hermesChatIsElsewhere(read, chat)
    ? null
    : serverSpeechProviderFor(read, hermesChatModelNow(read));

/// Its engines load once per account: waits for that read.
Future<ServerSpeechProvider?> _libreChatSpeech(
  ProviderContainer container,
) async {
  try {
    return await readSettled(
      container,
      libreChatServerSpeechProvider.future,
    ).timeout(_limit);
  } on Object {
    return null;
  }
}

/// The model [wanted] names, as the core minted it (Direct, Hermes and
/// LibreChat models are known by identity); null for one of those that is not
/// available.
///
/// Whoever waits has the device's voice as well: what has not been told by
/// then is taken as the last list says.
///
/// [of]: the service it was saved on, where that is known: a server may name a
/// model of its own like a Direct one.
Future<Model?> _model(
  ProviderContainer container,
  String wanted, {
  ModelService? of,
}) => _lookUpModel(container, wanted, of).timeout(
      _limit,
      onTimeout: () =>
          (container.read(modelsProvider).value ?? const <Model>[])
              .where((model) => model.id == wanted)
              .firstOrNull ??
          _unlisted(wanted, of),
    );

/// How long a server is asked for before the device speaks or listens instead.
const _limit = Duration(seconds: 10);

/// Model [wanted] that no list names: an Open WebUI one not loaded yet, or null
/// for one of the others, which are known by identity.
Model? _unlisted(String wanted, [ModelService? of]) =>
    of?.isOpenWebUi != true && DirectModelId.decode(wanted) != null ||
        wanted.startsWith(kHermesModelIdPrefix) ||
        wanted.startsWith(kLibreChatModelIdPrefix)
    ? null
    : Model(id: wanted, name: wanted);

Future<Model?> _lookUpModel(
  ProviderContainer container,
  String wanted,
  ModelService? of,
) async {
  final session = container.read(openWebUiAuthSessionEpochProvider);
  List<Model> models;
  try {
    models = await readSettled(container, modelsProvider.future);
  } on Object {
    models = container.read(modelsProvider).value ?? const <Model>[];
  }
  final known = models.where((m) => m.id == wanted).firstOrNull;
  if (known != null) return known;
  if (of?.isOpenWebUi != true && DirectModelId.decode(wanted) != null) {
    try {
      final state = await readSettled(
        container,
        directModelDiscoveryProvider.future,
      );
      return state.models.where((m) => m.id == wanted).firstOrNull;
    } on Object {
      return null;
    }
  }
  if (wanted.startsWith(kHermesModelIdPrefix)) return null;
  // One the server hides from the picker but still offers (a chat saved
  // on it), by the core's one rule; else an Open WebUI model the list
  // has not loaded yet.
  try {
    final usable = await modelForId(
      container.read,
      wanted,
      isCurrent: () =>
          identical(session, container.read(openWebUiAuthSessionEpochProvider)),
    );
    if (usable != null) return usable;
  } on Object {
    // The list or the server could not be read: as not loaded yet.
  }
  return _unlisted(wanted, of);
}
