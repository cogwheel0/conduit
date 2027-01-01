part of 'chat_providers.dart';

/// Keeps [message], which is sent from the chat on show, until it is safe
/// ([SentMessages]). [fromBox] says that it takes what is attached in the message
/// box. [model] is the one it goes to, if that is known. Null where this chat keeps
/// no drafts.
SentMessage? _keepSent(
  dynamic ref,
  String message, {
  required bool fromBox,
  required Model? model,
  StoredComposerModel? waitsFor,
}) {
  try {
    final messages = ref.read(sentMessagesProvider) as SentMessages;
    if (fromBox) {
      if (PressedMessage.take() case final pressed?) return pressed;
    }
    final active = ref.read(activeConversationProvider) as Conversation?;
    final folderId = ref.read(newChatDraftFolderProvider) as String?;
    final temporary = openChatIsTemporary(ref.read);
    final windows = ref.read(windowsKeepDraftsProvider) as bool;
    final from = windows && active == null && !temporary
        ? newChatDraftOfAnyModel(ref.read, folderId: folderId)
        : resolveComposerDraftContext(
            ref.read,
            active: active,
            selected: ref.read(selectedModelProvider) as Model?,
            pendingFolderId: folderId,
            temporaryEnabled: temporary,
          );
    return messages.keep(
      from,
      message,
      model: switch ((model, active == null ? waitsFor : null)) {
        (_, final waited?) => waited,
        (final model?, _) => storedModel(
          ref.read,
          model,
          usual: !(ref.read(isManualModelSelectionProvider) as bool),
        ),
        _ => StoredComposerModel.undecided,
      },
      plain: windows,
      withItems: fromBox,
      boxTakesBack: fromBox && !windows,
    );
  } catch (error) {
    // Its drafts' storage can't be opened: the message goes out all the same.
    DebugLogger.warning(
      'sent-words-not-kept',
      scope: 'chat/drafts',
      data: {'errorType': error.runtimeType.toString()},
    );
    return null;
  }
}

/// [_keepSent] for a message that goes to the model of [turn].
SentMessage? _keepSentWith(
  dynamic ref,
  String message,
  TurnModel turn, {
  required bool fromBox,
}) => _keepSent(
  ref,
  message,
  fromBox: fromBox,
  model: turn.now(ref),
  waitsFor: turn.waitsFor,
);

/// One press of Send for [message], kept as its message box is emptied. Whoever
/// emptied it runs the send with it ([PressedMessage.during]), and puts the words
/// back where neither the chat nor the send took them.
PressedMessage pressMessage(dynamic ref, String message) {
  try {
    return PressedMessage(
      _keepSentWith(
        ref,
        message,
        TurnModel.chosenNow(ref, ref.read(activeConversationProvider)),
        fromBox: true,
      ),
    );
  } catch (_) {
    // As in [_keepSent]: the message goes out all the same.
    return PressedMessage(null);
  }
}

/// Keeps [words], to which [question] of the chat on show was edited, until the edit
/// is safe: who sent it says so, or that it was refused. Null where this chat keeps
/// no drafts.
///
/// Hermes can lose the question with the edit: the pictures it was sent with are kept
/// then, too. A document is only its text by now, and no file any more.
SentMessage? keepEditedMessage(
  dynamic ref,
  String words, {
  required ChatMessage? question,
}) {
  final kept = _keepSent(ref, words, fromBox: false, model: null);
  if (kept == null ||
      question == null ||
      !isNativeHermesConversation(
        ref.read(activeConversationProvider) as Conversation?,
      )) {
    return kept;
  }
  final pictures = [
    for (final file in question.files ?? const <Map<String, dynamic>>[])
      if (file case {'type': 'image', 'url': final String url}
          when url.startsWith(_pictureInMessage))
        (url: url, name: file['name'] is String ? file['name'] as String : null),
  ];
  if (pictures.isNotEmpty) {
    kept.holds((begins) => _keepPictures(pictures, begins));
  }
  return kept;
}

const _pictureInMessage = 'data:image/';

/// [pictures] of a message as files of a draft that goes to Hermes, in the app's own
/// storage. One that can't be written there is left out.
Future<List<String>> _keepPictures(
  List<({String url, String? name})> pictures,
  void Function(String kept) begins,
) async {
  final items = <String>[];
  for (final (index, (:url, :name)) in pictures.indexed) {
    var size = 0;
    try {
      final type = url
          .substring(_pictureInMessage.length, url.indexOf(';'))
          .split('+')
          .first;
      final called =
          name ?? 'image-${index + 1}.${type == 'jpeg' ? 'jpg' : type}';
      final kept = await keepBytes(
        called,
        _bytesOf(url).map((bytes) {
          size += bytes.length;
          return bytes;
        }),
        begins: begins,
      );
      if (kept == null) continue;
      items.add(
        StoredComposerFile(
          id: const Uuid().v4(),
          name: called,
          size: size,
          kept: kept,
          isImage: true,
          destination: AttachmentDestination.hermes,
        ).encode(),
      );
    } on Object catch (error) {
      DebugLogger.warning(
        'edited-picture-not-kept',
        scope: 'chat/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }
  return items;
}

/// A piece at a time: a picture can be many megabytes.
Stream<List<int>> _bytesOf(String dataUrl) async* {
  const piece = 1 << 18;
  for (var at = dataUrl.indexOf(',') + 1; at < dataUrl.length; at += piece) {
    yield base64.decode(
      dataUrl.substring(at, math.min(at + piece, dataUrl.length)),
    );
  }
}

/// Runs [send] while [sent] is kept for it, and tells it what became of the
/// message. With [own] nobody else does.
Future<void> _whileKept(
  dynamic ref,
  SentMessage? sent, {
  required bool own,
  required void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  required Future<void> Function(
    void Function(ChatSendPlaceholderHandle handle)
    onAssistantPlaceholderCreated,
  )
  send,
}) async {
  ChatSendPlaceholderHandle? handle;
  // Asked now: a page can be gone once its send is over.
  final shownIn = sent == null || !own ? null : _shownIn(ref);
  try {
    await send((placed) {
      handle = placed;
      if (sent != null) placed._keptAs(sent);
      onAssistantPlaceholderCreated?.call(placed);
    });
  } finally {
    final placed = handle;
    if (own && sent == null) placed?._stands = !placed.accepted;
    if (own && sent != null) {
      // Not placed in the chat, it goes back to where it was sent from. So does
      // one that its chat can't send again, unless a Hermes or Direct run can
      // have taken it.
      if (placed != null &&
          sent.boxTakesBack &&
          !placed.taken &&
          !_goesAgainIn(shownIn!, placed)) {
        placed._backInBox = true;
      }
      if (placed == null || placed.backInBox || placed.accepted) {
        // Its box has yet to store the words again: the record stays until then.
        if (!sent.fromPress || (placed?.accepted ?? false)) sent.refused();
      } else {
        placed._stands = true;
        standsFailed(sent, shownIn!);
      }
    }
  }
}

/// The transcript's own answer to whether Retry can send the message again.
bool _goesAgainIn(
  ProviderContainer shownIn,
  ChatSendPlaceholderHandle placed,
) {
  try {
    final messages = shownIn.read(chatMessagesProvider);
    final answer = messages.indexWhere(
      (message) => message.id == placed.assistantMessageId,
    );
    return answer < 0 || answerGoesAgain(messages, answer);
  } on StateError {
    return true; // Closed as it failed.
  }
}

/// [sent] stands in the chat on show, and unless it is safe nobody took it.
void standsUntaken(dynamic ref, SentMessage sent) =>
    standsFailed(sent, _shownIn(ref));

ProviderContainer _shownIn(dynamic ref) => ref is ProviderContainer
    ? ref
    : (ref.read(sentMessagesProvider) as SentMessages).container;

/// [sent] failed, and is seen so in the chat that [shownIn] has on show: it is kept
/// until that chat is left or closed ([SentMessages.chatClosed]), which puts its
/// words back into the draft. Taken out of the chat by the user, it is gone; one
/// that failed before it stood there is not sent.
void standsFailed(SentMessage sent, ProviderContainer shownIn) {
  if (!sent.stands(shownIn)) return;
  late final String? chatId;
  late final ProviderSubscription<List<ChatMessage>> watch;
  bool isIn(List<ChatMessage> shown) =>
      shown.any((message) => message.id == sent.messageId);
  void look(List<ChatMessage> shown) {
    if (isIn(shown)) return;
    watch.close();
    if (!sent.standsIn(shownIn)) return;
    final stays =
        chatId != null && shownIn.read(activeConversationProvider)?.id == chatId;
    stays && !sent.isOpen ? sent.safe().ignore() : sent.notSent();
  }

  try {
    if (!isIn(shownIn.read(chatMessagesProvider))) return sent.notSent();
    chatId = shownIn.read(activeConversationProvider)?.id;
    watch = shownIn.listen(chatMessagesProvider, (_, shown) => look(shown));
  } on StateError {
    // Closed as it failed.
    return sent.notSent();
  }
}
