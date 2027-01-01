part of 'chat_providers.dart';

/// What renews a client's sign-in where that is still saved; null where it is gone, and a
/// renewed one is nobody's to keep.
typedef HermesSavedSignIn = ({
  HermesDesktopCredentialsWriter write,
  HermesDesktopTokensReader read,
  HermesDesktopTokenGuard guard,
});

/// Makes the client that stops what was left at a connection, from a copy of it.
final leftHermesClientProvider =
    Provider<HermesBackendService Function(HermesConfig, HermesSavedSignIn?)>(
      (ref) => (config, signIn) => switch (config.mode) {
        HermesBackendMode.responsesApi => HermesApiService(config: config),
        HermesBackendMode.desktopGateway => HermesDesktopApiService(
          config: config,
          dashboardBridgeFactory: ref.read(hostHermesDashboardBridgeFactoryProvider),
          onCredentialsChanged: signIn?.write,
          readStoredTokens: signIn?.read,
          guardTokens: signIn?.guard,
        ),
      },
    );

/// The answers left running at connection [id], read inside a change that takes its
/// address or sign-in away: [read] gives the connection as it still is. Once that change is
/// through, what is returned tells their Hermes to stop, and nobody waits for it. Null
/// where none was left.
///
/// What tells of them is kept with each ([_OpenHermesTurn]), also over a restart, but for
/// [_HermesRunProjectionStore.leftAtGateways]. Those that are written here are not among
/// them: the registry stops them. Nor are those in another account's chats.
///
/// One that can't be reached is let be. Nothing is sent once [over] is cancelled.
Future<void Function()?> leftHermesAnswersAt(
  ProviderContainer ref,
  String id,
  Future<HermesConfig> Function() read, {
  required CancelToken over,
}) async {
  try {
    final controller = ref.read(hermesConfigProvider.notifier);
    bool isHere(_OpenHermesTurn turn) =>
        controller.connectionForIdentity(turn.connection)?.id == id;
    final written = ref.read(_hermesRunProjectionStoreProvider);
    final own = [
      for (final left in written.leftAtGateways.values)
        if (isHere(left.turn)) left,
    ];
    final stored = [
      for (final database in {
        ?ref.read(appDatabaseProvider),
        ref.read(directLocalDatabaseProvider),
      })
        for (final kept in await database.syncMetaDao.openHermesTurns())
          if (_openHermesTurnFrom(kept.turn) case final turn?
              when isHere(turn) &&
                  !written.writes(kept.answerId, chat: {kept.chatId}))
            (database: database, kept: kept, turn: turn),
    ];
    if (own.isEmpty && stored.isEmpty) return null;
    final config = (await read()).copyWith(enabled: true);
    if (!config.mayUsePlainHttp) return null;
    return () => unawaited(
      _stopLeftHermesAnswers(ref, id, config, own, stored, over)
          .catchError(_leftNotStopped),
    );
  } catch (error) {
    _leftNotStopped(error);
    return null;
  }
}

void _leftNotStopped(Object error) => DebugLogger.warning(
  'left-answer-not-stopped',
  scope: 'hermes/transport',
  data: {'errorType': error.runtimeType.toString()},
);

/// Stops [turn], and says whether nothing more is to be heard of it: an API server tells
/// the end of its run itself.
Future<bool> _stopLeftHermesTurn(
  HermesBackendService service,
  _OpenHermesTurn turn,
  ChatMessage? question,
) async {
  if (service is! HermesApiService) {
    return _interruptHermesTurn(service, turn, question);
  }
  // A response was stopped as its stream was closed.
  if (turn.run case final run? when turn.mode != kHermesResponsesMode) {
    await service.stopRun(run);
  }
  return false;
}

Future<void> _stopLeftHermesAnswers(
  ProviderContainer ref,
  String id,
  HermesConfig config,
  List<({_OpenHermesTurn turn, ChatMessage? question})> own,
  List<
    ({
      AppDatabase database,
      ({String chatId, String answerId, Map<String, dynamic> turn}) kept,
      _OpenHermesTurn turn,
    })
  >
  stored,
  CancelToken over,
) async {
  final controller = ref.read(hermesConfigProvider.notifier);
  HermesConfig? now;
  try {
    now = await controller.settledConnectionConfig(id);
  } catch (_) {
    // Deleted.
  }
  if (over.isCancelled) return;
  // The dashboard's session goes with the address.
  if (config.mode == HermesBackendMode.desktopGateway &&
      config.desktopAuthKind == HermesDesktopAuthKind.dashboardCookie &&
      HermesConfig.connectionOrigin(config.baseUrl) !=
          HermesConfig.connectionOrigin(now?.baseUrl ?? '')) {
    return;
  }
  String? renewal(HermesConfig? it) =>
      it?.desktopCredentials?.nativeTokens?.refreshToken;
  final service = ref.read(leftHermesClientProvider)(
    config,
    now != null && renewal(now) != null && renewal(now) == renewal(config)
        ? controller.tokenAccessFor(now)
        : null,
  );

  Future<void> stop() async {
    for (final (:turn, :question) in own) {
      if (over.isCancelled) return;
      try {
        await _stopLeftHermesTurn(service, turn, question);
        ref
            .read(_hermesRunProjectionStoreProvider)
            .leftAtGateways
            .remove((turn.connection, turn.session));
      } catch (error) {
        _leftNotStopped(error);
      }
    }
    for (final (:database, :kept, :turn) in stored) {
      if (over.isCancelled) return;
      try {
        final chatId =
            await _resolveDurableChatOwner(database, kept.chatId) ?? kept.chatId;
        final row = await database.messagesDao.getMessage(chatId, kept.answerId);
        // Hermes itself stores a chat of its own list.
        final question = row == null
            ? null
            : await _HermesAsks._questionOf(database, chatId, row);
        if (over.isCancelled ||
            !await _stopLeftHermesTurn(service, turn, question) ||
            over.isCancelled) {
          continue;
        }
        await _storeHermesEnd(
          ref,
          database: database,
          chatId: chatId,
          answerId: kept.answerId,
          turn: turn,
          end: (whole: null, tools: const [], text: null, status: 'completed'),
          stands: () => !over.isCancelled,
        );
        await database.syncMetaDao.dropOpenHermesTurn(
          chatId,
          kept.answerId,
          only: (now) => _openHermesTurnFrom(now) == turn,
        );
      } catch (error) {
        _leftNotStopped(error);
      }
    }
  }

  try {
    await Future.any<void>([
      stop(),
      over.whenCancel,
    ]).timeout(const Duration(seconds: 30));
  } finally {
    service.close();
  }
}
