part of 'chat_providers.dart';

/// Stops the answers that were left running at the Hermes of [connections], saved ones
/// that are about to go, or to be another's. What tells them is kept with each
/// ([_OpenHermesTurn]), also over a restart, but for
/// [_HermesRunProjectionStore.leftAtGateways]. Those that are written here are not among
/// them: the registry stops them.
///
/// Asked while the address and the credentials still stand, so it is waited for, but
/// not for long: one that can't be reached is let be, and nobody is told.
Future<void> stopLeftHermesAnswers(
  ProviderContainer ref,
  Iterable<String> connections,
) async {
  await Future.wait([
    for (final connection in connections)
      _stopLeftHermesAnswersAt(ref, connection).catchError(
        (Object error) => DebugLogger.warning(
          'left-answers-not-stopped',
          scope: 'hermes/transport',
          data: {'errorType': error.runtimeType.toString()},
        ),
      ),
  ]);
}

Future<void> _stopLeftHermesAnswersAt(
  ProviderContainer ref,
  String connection,
) async {
  final controller = ref.read(hermesConfigProvider.notifier);
  final written = ref.read(_hermesRunProjectionStoreProvider);
  final left = [
    for (final database in {
      ?ref.read(appDatabaseProvider),
      ref.read(directLocalDatabaseProvider),
    })
      for (final kept in await database.syncMetaDao.openHermesTurns())
        if (_openHermesTurnFrom(kept.turn) case final turn?
            when controller.connectionForIdentity(turn.connection)?.id ==
                    connection &&
                !written.writes(kept.answerId, chat: {kept.chatId}))
          (database: database, kept: kept, turn: turn),
  ];
  final ownChats = [
    for (final own in written.leftAtGateways.values)
      if (controller.connectionForIdentity(own.turn.connection)?.id == connection)
        own,
  ];
  if (left.isEmpty && ownChats.isEmpty) return;
  HermesBackendService? opened;
  Future<void> stop() async {
    final service = opened = await ref
        .read(pushBackendFactoryProvider)
        .openHermesService(connection);
    for (final (:turn, :question) in ownChats) {
      try {
        await _interruptHermesTurn(service, turn, question);
        written.leftAtGateways.remove((turn.connection, turn.session));
      } catch (error) {
        DebugLogger.warning(
          'left-answer-not-stopped',
          scope: 'hermes/transport',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }
    for (final (:database, :kept, :turn) in left) {
      try {
        if (service is HermesApiService) {
          // A response was stopped as its stream was closed.
          if (turn.run case final run? when turn.mode != kHermesResponsesMode) {
            await service.stopRun(run);
          }
          continue;
        }
        final chatId =
            await _resolveDurableChatOwner(database, kept.chatId) ?? kept.chatId;
        final row = await database.messagesDao.getMessage(chatId, kept.answerId);
        if (row == null) continue;
        final question = await _HermesAsks._questionOf(database, chatId, row);
        if (!await _interruptHermesTurn(service, turn, question)) continue;
        await _storeHermesEnd(
          ref,
          database: database,
          chatId: chatId,
          answerId: kept.answerId,
          turn: turn,
          end: (whole: null, tools: const [], text: null, status: 'completed'),
          stands: () => true,
        );
        await database.syncMetaDao.dropOpenHermesTurn(
          chatId,
          kept.answerId,
          only: (now) => _openHermesTurnFrom(now) == turn,
        );
      } catch (error) {
        DebugLogger.warning(
          'left-answer-not-stopped',
          scope: 'hermes/transport',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    }
  }

  try {
    await stop().timeout(const Duration(seconds: 6));
  } finally {
    opened?.close();
  }
}
