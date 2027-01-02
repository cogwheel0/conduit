part of 'assistant_message_widget.dart';

/// A Hermes answer, in the steps it was written in.
extension _AssistantMessageSteps on _AssistantMessageWidgetState {
  /// [text] of [message], in the steps that Hermes stores or will store.
  AnswerText _textInSteps(ChatMessage message, String text, String? chatId) {
    final ids = widget.answerIds ?? const <String>[];
    if (ids.length > 1 && !widget.isStreaming) {
      final part = textOfPart(ref, message.id, ids);
      if (part != null) return part;
    }
    // Where a step ends is told before the next one's words: by the message as it
    // is now, which this row is built with only later.
    final live = widget.isStreaming && ref.read(chatMessagesProvider.exists)
        ? ref.read(chatMessageByIdProvider(message.id))
        : null;
    final now = live == null ? message : readPartOfAnswer(ref, live, ids);
    return AnswerText.inSteps(
      _pieces
          .of(
            [
              ...partsBefore(ref, message.id, ids),
              now.copyWith(content: text, isStreaming: widget.isStreaming),
            ],
            chatId: chatId,
            shown: ref.read(activeHermesThoughtsShownProvider),
          )
          .last,
    );
  }

  PacedAnswerText _paced(
    String text, {
    required String scopeId,
    List<int> steps = const [],
    required Widget Function(
      String text, {
      required bool isStreaming,
      required bool fades,
    })
    builder,
  }) => PacedAnswerText(
    answerId: _messageId,
    scopeId: scopeId,
    text: text,
    steps: steps,
    isStreaming: _uiTreatsAsStreaming,
    awaitsFollowUps:
        widget.showFollowUps &&
        !widget.readOnly &&
        _resolveActiveFollowUps().isEmpty,
    keeper: answerKeeper,
    builder: builder,
  );

  /// A Hermes answer, each of its [steps] as a text of its own. The words come
  /// at one pace through all of them.
  Widget _buildSteps(
    AnswerText text,
    List<HermesAnswerPiece> steps,
    List<ChatSourceReference> sources,
    List<Map<String, dynamic>>? output,
  ) {
    final scopeId = _markdownStateScopeId();
    final answerId = _messageId;
    return VisualizationMessageScope(
      output: output,
      send: _sendPageMessage,
      child: _paced(
        text.words,
        scopeId: scopeId,
        steps: text.stepStarts,
        builder: (words, {required isStreaming, required fades}) => AnswerSteps(
          key: ValueKey(scopeId),
          steps: steps,
          out: words.length,
          isStreaming: isStreaming,
          isFirst: !_wordsGoOnFrom,
          isLast: !_wordsGoOn,
          keeper: answerKeeper,
          composerTargetId: chatComposerTextInsertionTargetId,
          drawnWith: [
            scopeId,
            answerId,
            fades,
            if (sources.isNotEmpty) sources,
          ],
          builder:
              (
                source, {
                required scope,
                required isStreaming,
                required isFirst,
                required isLast,
                required isSelectable,
                required isNew,
                required order,
              }) => StreamingMarkdownWidget(
                content: _processContentForImages(source),
                isStreaming: isStreaming,
                enableStreamingTextFade: fades,
                isFirst: isFirst,
                isLast: isLast,
                isSelectable: isSelectable,
                isNew: isNew,
                fadingOrder: order,
                askConduitComposerTargetId: chatComposerTextInsertionTargetId,
                stateScopeId: '$scopeId$scope',
                answerId: answerId,
                onTapLink: _markdownLinkTapCallback,
                keeper: answerKeeper,
                sources: sources,
                imageBuilderOverride: _markdownImageBuilder,
              ),
        ),
      ),
    );
  }
}
