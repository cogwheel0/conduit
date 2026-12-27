import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show modelForId;
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/shared_link_chat.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'hermes_service.dart' show hermesSessionOf;
import 'settled.dart';
import 'stored_chat.dart';

// Whose server hears a recording or is given words to say: the one a chat, a
// note or an answer belongs to. The model selected in the app is no answer for
// any of them, so nothing here reads it: what names nothing has no server.

/// An answer to read aloud, with the model that wrote it and the chat it is
/// in, which says whose that model was once it is gone; null for a Hermes
/// session and a shared link.
typedef ReadAloudAnswer = ({String content, String? model, Conversation? chat});

/// The Open WebUI server's speech: a note's, and its own chats'.
ServerSpeechProvider? openWebUiSpeech(ProviderContainer container) =>
    serverSpeechProviderFor(container.read, null);

/// The speech of [model]'s backend, by the core's rule; none for no model.
Future<ServerSpeechProvider?> speechOfModel(
  ProviderContainer container,
  Model? model,
) async {
  if (model == null) return null;
  if (isLibreChatModel(model)) {
    // Its engines load once per account; wait for that read.
    try {
      await readSettled(
        container,
        libreChatServerSpeechProvider.future,
      ).timeout(const Duration(seconds: 10));
    } on Object {
      return null;
    }
  }
  return serverSpeechProviderFor(container.read, model);
}

/// The speech of the backend of model [id], as a window names it.
Future<ServerSpeechProvider?> speechOfModelId(
  ProviderContainer container,
  String id,
) async => speechOfModel(container, await _model(container, id));

/// The speech of the service [chat] was saved with model [id] on. None once
/// that service no longer offers it, but for Open WebUI's own. What names no
/// model is Open WebUI's only in a chat known to be kept there.
Future<ServerSpeechProvider?> speechOfSavedModel(
  ProviderContainer container,
  String? id,
  Conversation? chat,
) async {
  final named = id?.trim() ?? '';
  final service = ModelService.saved(named, chat);
  final keeper = chatStorageKindOf(chat);
  // Every id that says no other service passes for Open WebUI's: in a chat
  // kept on this device it is not.
  if (service.isOpenWebUi && keeper == ChatStorageKind.directLocal) return null;
  if (named.isEmpty) {
    return service.isOpenWebUi && keeper == ChatStorageKind.openWebUi
        ? openWebUiSpeech(container)
        : null;
  }
  final model = await _model(container, named);
  return model != null && ModelService.of(model) == service
      ? speechOfModel(container, model)
      : null;
}

/// The speech of the backend stored chat [chatId] was saved with.
Future<ServerSpeechProvider?> speechOfStoredChat(
  ProviderContainer container,
  String chatId,
) async {
  if (hermesSessionOf(chatId) != null) return _ofHermesSession(container);
  final Conversation chat;
  try {
    chat = await readStoredChat(container, chatId);
  } on Object {
    return null;
  }
  return speechOfSavedModel(container, chat.model, chat);
}

/// The speech of the backend that wrote [answer] in chat [chatId]: its words
/// are given to no other.
Future<ServerSpeechProvider?> speechOfAnswer(
  ProviderContainer container,
  String chatId,
  ReadAloudAnswer answer,
) async {
  if (hermesSessionOf(chatId) != null) return _ofHermesSession(container);
  // A shared link's chat came from the Open WebUI server, which has its words.
  if (isSharedLinkChatId(chatId) && (answer.model?.trim() ?? '').isEmpty) {
    return openWebUiSpeech(container);
  }
  return speechOfSavedModel(container, answer.model, answer.chat);
}

ServerSpeechProvider? _ofHermesSession(ProviderContainer container) =>
    serverSpeechProviderFor(container.read, hermesChatModelNow(container.read));

/// The model [wanted] names, as the core minted it (Direct, Hermes and
/// LibreChat models are known by identity); null for a Direct or Hermes id
/// that is not available.
Future<Model?> _model(ProviderContainer container, String wanted) async {
  final account = AccountScope.capture(container);
  List<Model> models;
  try {
    models = await readSettled(container, modelsProvider.future);
  } on Object {
    models = container.read(modelsProvider).value ?? const <Model>[];
  }
  final known = models.where((m) => m.id == wanted).firstOrNull;
  if (known != null) return known;
  if (DirectModelId.decode(wanted) != null) {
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
      isCurrent: () => account.isCurrent,
    );
    if (usable != null) return usable;
  } on Object {
    // The list or the server could not be read: as not loaded yet.
  }
  return wanted.startsWith(kLibreChatModelIdPrefix)
      ? null
      : Model(id: wanted, name: wanted);
}
