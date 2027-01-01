part of 'chat_providers.dart';

/// The error an answer of [source] that failed with [e] keeps: why
/// ([AnswerFailure]) and the same in English, or the failed relay to one of
/// the user's devices the refusal reported.
ChatMessageError chatMessageErrorFor(
  Object e, [
  AnswerSource source = const AnswerSource(AnswerSource.genericKind),
]) {
  if (e is TemporaryChatNeedsConnectionException && e.httpsOnly) {
    return answerErrorFor(AnswerErrorCode.httpsOnly, source);
  }
  if (_ownErrorText(e) case final text?) return ChatMessageError(content: text);
  if (e is DirectProviderException) {
    return _directAnswerErrorOf(e.message, e.failure, source);
  }
  if (e is LibreChatApiException) return libreChatAnswerError(e, source);
  if (e is ChatCompletionHttpException) {
    if (e.relay case final relay?) {
      return ChatMessageError(
        content:
            e.words ??
            answerServerWords(e.detail, sensitiveValues: source.secrets) ??
            '',
        relay: relay,
      );
    }
    // Read where the refusal arrived: the server in use may be another now.
    final failure =
        e.failure ??
        openWebUiAnswerError(
          e.detail,
          status: e.statusCode,
          viaTether: false,
          serverName: source.name,
          sensitiveValues: source.secrets,
        ).failure!;
    return ChatMessageError(
      content: answerErrorEnglish(
        failure.known!,
        kind: 'Open WebUI',
        words: failure.words,
      ),
      failure: failure,
    );
  }
  if (hermesAnswerErrorOf(e, source, sensitiveValues: source.secrets)
      case final error?) {
    return error;
  }
  return answerErrorFor(answerErrorCodeOfException(e), source);
}

/// A send refused while it was prepared, before anything went to a server:
/// the chat, account or connection it was asked for changed meanwhile, or
/// its model is not one its chat sends with. Its placeholder ends with
/// [kMessageNotSentMessage].
class ChatSendNotSent extends StateError {
  ChatSendNotSent(super.message);
}

/// Not sent, as what the question about its Hermes chat said of the earlier
/// messages no longer holds: the next try asks again.
final class HermesHistoryChanged extends ChatSendNotSent {
  HermesHistoryChanged()
    : super('Not sent: the Hermes connection changed. Try again.');
}

/// A turn refused because the account's settings, which hold a tool server or
/// terminal picked for it, could not be read: no answer was asked for. The
/// outbox keeps a failure as its [toString].
final class ChatSettingsUnread implements Exception {
  const ChatSettingsUnread();

  @override
  String toString() => kSettingsUnreadMessage;
}

/// Why a temporary chat doesn't go to [api]'s server, which there are no live
/// updates from.
Future<TemporaryChatNeedsConnectionException> _withoutLiveUpdates(
  ApiService api,
) async => TemporaryChatNeedsConnectionException(
  httpsOnly: await api.leadsToHttps(),
);

/// What a failure says as text alone, in English ([chatMessageErrorFor]).
String chatErrorContentForException(Object e) =>
    chatMessageErrorFor(e).content ?? '';

/// The failures that keep a sentence of their own.
String? _ownErrorText(Object e) {
  if (e is ChatSendNotSent) return kMessageNotSentMessage;
  if (e is ChatSettingsUnread) return kSettingsUnreadMessage;
  if (e is HeldReplyUnresolved) return kHeldReplyUnresolvedMessage;
  if (e is ChatBackendNotReadyException) {
    final text = switch (e.reason) {
      ChatBackendNotReady.directChatOtherModel => kDirectChatOtherModelMessage,
      ChatBackendNotReady.tailscaleNotConnected =>
        kTailscaleNotConnectedMessage,
      ChatBackendNotReady.tailscaleNotInBuild => kTailscaleNotInBuildMessage,
      ChatBackendNotReady.tailscaleNoRoute => kTailscaleNoRouteMessage,
      ChatBackendNotReady.tailscaleNotAllowed => kTailscaleNotAllowedMessage,
      ChatBackendNotReady.savedServersUnread => kSavedServersUnreadMessage,
      _ => null,
    };
    if (text != null) return text;
  }
  if (tailscaleAlwaysRefusalMessage(e) case final refused?) return refused;
  if (e is _DirectConversationOwnerUnavailable) {
    return 'This conversation is no longer available.';
  }
  if (e is TemporaryChatNeedsConnectionException) {
    return 'Temporary chats need a live connection to the server. Check '
        'your connection and try again.';
  }
  // Open WebUI 0.13's answer to a temporary chat it no longer holds: one it
  // forgot after a day or a restart, or one first sent from another session.
  if (e is ChatCompletionHttpException &&
      e.statusCode == 404 &&
      e.detail.trim() == TemporaryChatUnavailable.serverDetail) {
    return TemporaryChatUnavailable.userMessage;
  }
  // Only a regeneration whose question has an answer gets here: anything
  // else the server holds waits for its answer.
  if (e is ChatCompletionHeld) return kReplyStillRunningMessage;
  if (fileRefusalOf(e) case final refusal?) return fileRefusalStoredText(refusal);
  if (e is DirectChatInputException) return e.message;
  if (e is ChatContextNotTakenException) return e.message;
  if (e is CodeInterpreterUnavailableException) {
    return '${e.message} Send the message again without it.';
  }
  return null;
}

/// The error a Direct answer that ended with [event] keeps.
ChatMessageError _directAnswerError(
  DirectStreamError event,
  DirectConnectionProfile profile,
) => _directAnswerErrorOf(
  event.message,
  event.failure,
  AnswerSource.direct(profile),
);

ChatMessageError _directAnswerErrorOf(
  String message,
  DirectFailure? failure,
  AnswerSource source,
) {
  // Without a reason the words are Conduit's own and say what to do. Apple's
  // are too, and the Mac app knows them by their text.
  if (failure == null ||
      source.kind.startsWith('Apple ') ||
      isDirectToolLoopNoAnswerError(message)) {
    return ChatMessageError(content: message);
  }
  final toolServer = failure.toolServer;
  return answerErrorFor(
    failure.code,
    toolServer == null ? source : AnswerSource('MCP', name: toolServer),
    words: failure.words,
  );
}

/// Who [answer] was asked of, whichever server is in use.
AnswerSource _sourceOf(dynamic ref, ChatMessage answer) =>
    switch (answer.metadata?['transport']) {
      kDirectTransport => _directSource(
        ref,
        DirectModelId.decode(answer.model ?? '')?.profileId,
      ),
      kHermesTransport => _hermesSource(ref),
      kLibreChatTransport => _libreChatSource(ref),
      _ => _openWebUiSource(ref),
    };

/// Who a turn of model [modelId] in [chat] (null: a new one) is asked of, as
/// the error of its answer names them: for whoever tells of a failure that no
/// answer may hold. Taken as the turn starts; what the app sends them meanwhile
/// is among its secrets.
AnswerSource answerSourceOfTurn(
  dynamic ref, {
  required Conversation? chat,
  required String modelId,
}) {
  if (isNativeHermesConversation(chat)) return _hermesSource(ref);
  if (isLibreChatConversation(chat)) return _libreChatSource(ref);
  final selected = ref.read(selectedModelProvider) as Model?;
  final model = selected?.id == modelId
      ? selected
      : ((ref.read(modelsProvider) as AsyncValue<List<Model>>).value ??
                const <Model>[])
            .where((model) => model.id == modelId)
            .firstOrNull;
  // One the account's server passes on is that server's to answer.
  if (directBindingOf(model)?.source == DirectModelSource.openWebUi) {
    return _openWebUiSource(ref);
  }
  final service = model == null
      ? ModelService.saved(modelId, chat)
      : ModelService.of(model);
  return service.isDirect
      ? _directSource(
          ref,
          directBindingOf(model)?.profileId ??
              DirectModelId.decode(modelId)?.profileId,
        )
      : service.isHermes
      ? _hermesSource(ref)
      : service.isLibreChat
      ? _libreChatSource(ref)
      : _openWebUiSource(ref);
}

/// The Direct connection [profileId], as its answers' errors name it.
AnswerSource _directSource(dynamic ref, String? profileId) {
  final profiles =
      (ref.read(effectiveDirectConnectionProfilesProvider)
              as AsyncValue<List<DirectConnectionProfile>>)
          .value;
  final profile = profiles
      ?.where((profile) => profile.id == profileId)
      .firstOrNull;
  if (profile == null) return const AnswerSource(AnswerSource.genericKind);
  final source = AnswerSource.direct(profile);
  return AnswerSource(
    source.kind,
    name: source.name,
    secrets: directProfileSensitiveValues(profile),
  );
}

/// The Open WebUI server in use, as an answer's error names it.
AnswerSource _openWebUiSource(dynamic ref) {
  String? name;
  ApiService? api;
  try {
    name = (ref.read(activeServerProvider) as AsyncValue<ServerConfig?>)
        .value
        ?.name;
    api = ref.read(apiServiceProvider) as ApiService?;
  } catch (_) {
    // No server to name: its kind does.
  }
  return AnswerSource('Open WebUI', name: name, secrets: _sentTo(api));
}

/// Read anew each time: a session can renew while a turn runs.
Iterable<String> _sentTo(ApiService? api) sync* {
  yield* api?.sentSecrets ?? const [];
}

/// The Hermes connection in use, as an answer's error names it.
AnswerSource _hermesSource(dynamic ref) {
  final config = ref.read(hermesConfigProvider) as HermesConfig;
  final service =
      ref.read(hermesApiServiceProvider) as HermesBackendService?;
  return AnswerSource(
    'Hermes',
    name: config.name,
    secrets: service == null
        ? config.sensitiveValues
        : hermesSentSecrets(service),
  );
}

/// The LibreChat server in use, as an answer's error names it.
AnswerSource _libreChatSource(dynamic ref) {
  final account =
      ref.read(activeLibreChatAccountProvider) as LibreChatAccount?;
  return libreChatSource(
    ref.read(libreChatApiServiceProvider) as LibreChatApiService?,
    name: account?.serverTitle,
  );
}

/// What a LibreChat reply that ended with [frame] failed with: a provider's
/// refusal comes in an ordinary final frame, as the reply's one part.
ChatMessageError? _libreChatFrameError(
  LibreChatStreamFinal? frame,
  AnswerSource source,
) {
  final reply = LibreChatMessage.fromJson(frame?.responseMessage);
  return reply == null ? null : LibreChatMessageMapper.errorOf(reply, source);
}
