part of 'chats_service.dart';

/// One message of a chat as the windows show it: its versions, whether it is
/// being written or waits to be sent, and what its row offers.
extension _ChatsServiceMessage on ChatsService {
  String? _otherAuthor(core.ChatMessage question) {
    final me = _container.read(currentUserProvider2);
    return question.otherAuthorName(me?.id, me?.name ?? me?.username);
  }

  ChatMessageDto _message(
    core.ChatMessage message, {
    required String chatId,
    // Of the whole answer, for the last of its messages.
    required List<core.ChatStatusUpdate> tools,
    // Whether its answer has others.
    required bool isStep,
    required bool hermesIsHere,
    required int index,
    required AnswerPresentations answers,
    core.ChatMessage? parent,
    Conversation? conversation,
    Map<String, Model> models = const <String, Model>{},
    QueuedCompletionDto? queued,
    List<String>? answerParts,
    String? wholeText,
    String? regenerateFrom,
    DateTime? timeLine,
    Map<String, AnswerState> states = const <String, AnswerState>{},
    required Set<String> written,
    required Set<String> ranOut,
    required List<core.ChatSourceReference> carriedHere,
    required List<List<core.ChatSourceReference>> versionsCarried,
    required ParsedBlocks? parsedMessage,
    required List<ParsedBlocks?> parsedVersions,
  }) {
    final assistant = message.role == 'assistant';
    final opening = _container.read(madeItemOpeningProvider);
    // A question more than one model answered: its answers, by column.
    final group = assistant && message.versions.isNotEmpty
        ? ChatComparisonGroup.fromMessage(message)
        : null;
    final compared = group != null && group.isComparison;
    final unfinished = <String>{
      ...?(message.metadata?[kMessageUnfinishedAnswersMetadataKey] as List?)
          ?.whereType<String>(),
    };
    final merged = message.mergedResponse?.content.trim();
    final retry = _retryWithoutEffort(message, conversation, models);
    final mergeableIds = !compared
        ? const <String>[]
        : [
            for (final a in group.mergeableAnswers(shownId: message.id))
              a.messageId,
          ];
    return ChatMessageDto(
      id: message.id,
      role: message.role,
      answerParts: answerParts,
      regenerateFrom: regenerateFrom,
      timeLineMs: timeLine?.millisecondsSinceEpoch,
      content: message.content,
      shownText: message.role == 'user' ? shownTextOf(message.content) : null,
      timestampMs: message.timestamp.millisecondsSinceEpoch,
      model: message.model,
      modelName: answers.modelNameOf(message),
      questionActions: answers.questionActionsAt(index),
      authorName: message.role == 'user' ? _otherAuthor(message) : null,
      streaming: written.contains(message.id),
      errorCode: message.error == null ? null : ConduitErrorCodes.serverError,
      contextSummary: message.contextSummary,
      serverRows: serverRowDtos(serverWrittenRows(message)),
      serverWritten: serverWrittenDto(message),
      hidden: transcriptRowIsSkipped(message),
      versions: <ChatMessageVersionDto>[
        for (final (index, version) in message.versions.indexed)
          ChatMessageVersionDto(
            id: version.id,
            content: version.content,
            shownText: message.role == 'user'
                ? shownTextOf(version.content)
                : null,
            timestampMs: version.timestamp.millisecondsSinceEpoch,
            model: version.model,
            modelName: _nonEmpty(version.modelName),
            displayName: assistant ? answers.versionNameOf(version) : null,
            sources: chatSourceDtos([
              ...version.sources,
              ...versionsCarried[index],
            ]),
            usage: answerUsage(
              version.usage,
              contextLength: answerContextLength(
                _container,
                version.model,
                models,
              ),
            ),
            blocks: MessageBlocks.opened(
              parsedVersions[index]?.blocks ?? const <MessageBlockDto>[],
              opening,
              shown: const [],
              hermesIsHere: hermesIsHere,
            ),
            artifacts:
                parsedVersions[index]?.artifacts ?? const <ArtifactDto>[],
            slot: compared ? (version.modelIdx ?? 0) : null,
            merged: mergedAnswerText(version.merged),
            streaming:
                unfinished.contains(version.id) &&
                states[version.id] != AnswerState.waiting,
            errorCode: version.error == null
                ? null
                : ConduitErrorCodes.serverError,
            openWebUiLinks: answerLinksAreOpenWebUi(
              conversation,
              message,
              versionIndex: index,
            ),
          ),
      ],
      sources: chatSourceDtos([...message.sources, ...carriedHere]),
      usage: answerUsage(
        message.usage,
        contextLength: answerContextLength(_container, message.model, models),
      ),
      rating: switch (message.metadata?[kMessageRatingMetadataKey]) {
        final int rating => rating,
        _ => null,
      },
      files: chatFileDtos(message.files),
      blocks: withToolLines(
        _container,
        message.id,
        MessageBlocks.opened(
          isStep && parsedMessage != null
              ? MessageBlocks.withFilesChangedBy(tools, parsedMessage.blocks)
              : parsedMessage?.blocks ?? const <MessageBlockDto>[],
          opening,
          shown: isAnswerOfHermes(conversation, message, chatId: chatId)
              ? hermesShown(tools)
              : const [],
          hermesIsHere: hermesIsHere,
        ),
      ),
      artifacts: parsedMessage?.artifacts ?? const <ArtifactDto>[],
      parentId: message.metadata?['parentId']?.toString(),
      slot: compared ? message.modelSlot : null,
      merged: merged == null || merged.isEmpty ? null : merged,
      retryWithoutEffort: retry,
      answer: answers.at(
        index,
        message,
        wholeText: wholeText,
        queued: queued != null,
        retryWithoutEffort: retry,
        mergeable:
            group?.parentId != null &&
            mergeableIds.length >= 2 &&
            mergeableIds.contains(message.id),
      ),
      comparison: !compared
          ? const <ComparisonSlotDto>[]
          : <ComparisonSlotDto>[
              for (final slot in group.slots)
                ComparisonSlotDto(
                  index: slot.index,
                  answerIds: <String>[
                    for (final answer in slot.answers) answer.messageId,
                  ],
                  model: slot.current.model,
                ),
            ],
      mergeableIds: mergeableIds,
      siblingIds: siblingIdsOf(message, parent),
      queued: assistant ? queued : null,
      held: message.isHeldByServer,
      questionRanOut: ranOut.contains(message.id),
      openWebUiLinks:
          assistant && answerLinksAreOpenWebUi(conversation, message),
    );
  }

  /// Whether [message], a failed answer of [conversation], was refused over
  /// the reasoning effort the chat or the picker sent (the core's
  /// [isReasoningEffortRejection], as a phone's footer asks it).
  bool _retryWithoutEffort(
    core.ChatMessage message,
    Conversation? conversation,
    Map<String, Model> models,
  ) {
    if (message.role != 'assistant' || conversation == null) return false;
    final error = message.error?.content;
    final content = message.content;
    if (error == null && !assistantContentLooksLikeError(content)) return false;
    try {
      return isReasoningEffortRejection(
        _ConversationReader(_container, conversation),
        errorText: '${error ?? ''}\n$content',
        retryModel: models[message.model],
      );
    } on Object {
      return false;
    }
  }

  /// Hermes chat [chatId]'s messages as [get] shows them: of one a restore or
  /// undo left stale, only what its gateway answers now.
  Future<List<core.ChatMessage>> _hermesAnswers(
    String chatId,
    String sessionId,
    HermesService hermes,
  ) async {
    final other = await hermes.elsewhere(sessionId);
    if (turns?.staleHermesRevision(chatId) == null) {
      return other?.messages ?? await hermes.transcript(sessionId);
    }
    if (other != null) throw ChatsService._staleNotRead(null);
    try {
      final read = await hermes.gatewayTranscript(sessionId, reload: true);
      return read ?? (throw ChatsService._staleNotRead(null));
    } on RpcError {
      rethrow;
    } on Object catch (error) {
      throw ChatsService._staleNotRead(error);
    }
  }
}

/// A reader that answers [activeConversationProvider] with one chat and
/// everything else from the account's container: how the daemon asks a
/// core rule written for the open chat about any chat.
final class _ConversationReader {
  _ConversationReader(this._container, this._conversation);

  final ProviderContainer _container;
  final Conversation _conversation;

  T read<T>(ProviderListenable<T> provider) =>
      identical(provider, activeConversationProvider)
      ? _conversation as T
      : _container.read(provider);
}
