part of 'sync_engine.dart';

extension _SyncSession on SyncEngine {
  Future<int?> _readWatermark(int cycleEpoch) async {
    final db = _boundDb;
    if (db == null) return null;
    if (!_cycleStillBound(cycleEpoch, 'before-watermark-state-read')) {
      return null;
    }
    final watermark = await db.syncMetaDao.getPullWatermark();
    if (!_cycleStillBound(cycleEpoch, 'after-watermark-state-read')) {
      return null;
    }
    return watermark;
  }

  void _schedulePreservedJoinable() {
    if (_joinable == null) {
      return;
    }
    if (_running) {
      assert(
        _joinable != null && !_joinable!.isCompleted,
        'A queued rerun requires a live joinable.',
      );
      // The current cycle already captured its own completer in _startCycle.
      // If the epoch change aborts that cycle, those callers receive null.
      // This preserved _joinable belongs to callers that queued a rerun while
      // the cycle was active; the finally block below will start their cycle.
      // Until that finally block runs, future reset paths must not clear
      // _joinable without also completing it or clearing _rerunRequested.
      _rerunRequested = true;
      return;
    }
    assert(_debounce == null);
    if (_debounce != null) {
      return;
    }
    _debounce = Timer(kSyncPullDebounce, _startCycle);
  }

  void _disposeSessionBoundState() {
    final activeDrainer = _drainer?.isDraining ?? false;
    _resetSessionBoundState(
      preserveDrainer: activeDrainer,
      retireActiveDrainerRemapper: activeDrainer,
    );
    if (!activeDrainer) {
      _disposeRetiredDrainerRemappers();
    }
    _boundDb = null;
    _boundClient = null;
    _boundChatLocks = null;
    _boundFolderLocks = null;
    _boundNoteLocks = null;
    _boundClock = null;
    _boundBackoff = null;
    _boundCompletionRunner = null;
    _boundAuthenticated = null;
  }

  /// [_tracked], unless the engine is closed.
  Future<void> _whileOpen(Future<void> Function() work) =>
      _closed ? Future<void>.value() : _tracked(work);

  void _clearStaleDrainerIfIdle(OutboxDrainer drainer) {
    final hasRetiredRemappers =
        _retiredDrainerRemappers[drainer]?.isNotEmpty ?? false;
    final hasRetiredForwards =
        _retiredDrainerRemapForwards[drainer]?.isNotEmpty ?? false;
    if (hasRetiredRemappers || hasRetiredForwards) {
      if (drainer.isDraining) {
        return;
      }
      _disposeRetiredDrainerRemappersFor(drainer);
    }
    if (!identical(_drainer, drainer) ||
        !_drainerStaleAfterDrain ||
        drainer.isDraining) {
      return;
    }
    _drainer = null;
    _drainerStaleAfterDrain = false;
  }
  void _retireActiveDrainerRemapperForCleanup() {
    final drainer = _drainer;
    final remapper = _remapper;
    final forward = _remapForward;
    if (drainer != null && remapper != null) {
      (_retiredDrainerRemappers[drainer] ??= <IdRemapper>[]).add(remapper);
      if (forward != null) {
        (_retiredDrainerRemapForwards[drainer] ??=
                <StreamSubscription<RemapEvent>>[])
            .add(forward);
      }
    } else {
      unawaited(forward?.cancel());
      unawaited(remapper?.dispose());
    }
    _remapForward = null;
    _remapper = null;
  }
}

/// What the engine asks its server, as long as it is there.
extension _ServerAsked on Ref {
  Future<bool> _needsHttps() async =>
      mounted && await read(proxySignInNeededProvider.notifier).needsHttps();

  Future<bool> _serverAnswers({
    bool refused = true,
    bool sentOn = false,
  }) async =>
      mounted &&
      await read(proxySignInNeededProvider.notifier)
          .serverAnswers(refused: refused, sentOn: sentOn);
}

extension _RefusedFolders on Ref {
  RefusedFolderChanges _refusedFolders(
    AppDatabase db,
    FolderLocks locks,
    SyncApiClient client,
  ) => RefusedFolderChanges(
    db: db,
    locks: locks,
    client: client,
    serverAnswers: _serverAnswers,
    session: () => mounted && identical(read(appDatabaseProvider), db)
        ? read(openWebUiAuthSessionEpochProvider)
        : null,
    tell: (refusal) => read(hostFolderChangeRefusedProvider)(refusal),
  );
}
