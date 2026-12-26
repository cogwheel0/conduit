part of 'turns_service.dart';

extension TurnsMerge on TurnsService {
  /// Merge Responses: [MergeTurn.sourceIds] (by default, the answers a
  /// merge may read) merged into one response and saved on
  /// [MergeTurn.targetId], through the core's merge, in the chat's scope.
  /// The text goes out as `messages.merge`, at most one frame per tick, and
  /// once more as it ends. [MergeTurn.stop] stops the running merge.
  Future<MergeStarted> merge(MergeTurn request) async {
    final account = AccountScope.capture(_container);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    if (request.stop) {
      final session = _sessionOf(request.chatId);
      final running = session?.merge;
      if (session != null && running != null && !session.scope.isDisposed) {
        await session.scope.container
            .read(comparisonMergeProvider.notifier)
            .cancel();
      }
      return MergeStarted(targetId: running?.targetId ?? request.targetId);
    }
    // An answer named twice would be weighed twice.
    if (request.sourceIds.toSet().length != request.sourceIds.length) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'reason': 'notMergeable'},
        debugMessage: 'an answer is named more than once',
      );
    }
    _refuseTemporary(request.chatId);
    final session = await _sessionFor(request.chatId, account: account);
    var started = false;
    // Reserved before the first await, so a second merge, or a send, edit
    // or regenerate ([_requireIdle]), is refused while this one is admitted.
    _Merge? run;
    _Claim? claim;
    try {
      if (isRunning(session.chatId ?? request.chatId) ||
          session.merge != null) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'busy'},
          debugMessage: 'that chat is answering or merging already',
        );
      }
      run = _Merge(
        chatId: request.chatId,
        messageId: request.messageId,
        targetId: request.targetId,
      );
      session.merge = run;
      claim = await _requireIdle(session, admitting: run);
      final displayed = session.scope.messages
          .where((m) => m.id == request.messageId && m.role == 'assistant')
          .lastOrNull;
      if (displayed == null) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no such answer in that conversation',
        );
      }
      final group = ChatComparisonGroup.fromMessage(displayed);
      final answers = <String, ChatComparisonAnswer>{
        for (final slot in group.slots)
          for (final answer in slot.answers) answer.messageId: answer,
      };
      final target = answers[request.targetId];
      final sources = request.sourceIds.isEmpty
          ? group.mergeableAnswers(shownId: request.targetId)
          : <ChatComparisonAnswer>[
              for (final id in request.sourceIds) ?answers[id],
            ];
      final parentId = group.parentId;
      if (!group.isComparison ||
          target == null ||
          parentId == null ||
          sources.length < 2 ||
          // Every answer named must be one of this question's.
          (request.sourceIds.isNotEmpty &&
              sources.length != request.sourceIds.length) ||
          !target.isMergeable ||
          sources.any((answer) => !answer.isMergeable)) {
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          args: <String, String>{'reason': 'notMergeable'},
          debugMessage: 'those answers cannot be merged',
        );
      }
      final scope = _actOn(session);
      final model = target.model ?? displayed.model ?? '';
      account.require('the merge started');
      // The account it runs under: its notice, when it ends, is that
      // account's only.
      final switches = _container.read(accountSwitchCountProvider);
      // The hold [_sessionFor] took is the merge's now; [_endMerge] lets it
      // go.
      final admitted = run;
      started = true;
      run.ticker = Timer.periodic(
        TurnsService._deltaInterval,
        (_) => _emitMerge(session, admitted),
      );
      final merging = scope
          .read(comparisonMergeProvider.notifier)
          .merge(
            targetMessageId: target.messageId,
            displayedMessageId: displayed.id,
            parentMessageId: parentId,
            model: model,
            responses: <String>[
              for (final answer in sources) answer.sourceText,
            ],
          );
      unawaited(
        merging.then<void>(
          (_) => _endMerge(session, admitted, switches: switches),
          onError: (Object error) => _endMerge(
            session,
            admitted,
            switches: switches,
            error: error is ComparisonMergeException
                ? error.reason.name
                : ComparisonMergeFailure.failed.name,
          ),
        ),
      );
      return MergeStarted(targetId: target.messageId);
    } finally {
      claim?.end();
      if (!started) {
        if (run != null && identical(session.merge, run)) session.merge = null;
        _release(session);
      }
    }
  }
}
