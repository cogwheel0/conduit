part of 'sync_engine.dart';

extension _MissingChats on SyncEngine {
  /// Reads, beside everything else, the chats stored without their messages.
  /// A cycle or a refresh does not wait for it, as there can be thousands. One
  /// at a time; what a stop leaves, the next cycle goes on with.
  void _readMissingChats(Ref ref) {
    final db = _boundDb;
    final client = db == null ? null : _boundClient?.ownedBy(db);
    final pull = _buildPullSync();
    if (_missingChatsRead != null || client == null || pull == null) return;
    final epoch = _sessionEpoch;
    unawaited(
      _missingChatsRead = _tracked(() async {
        try {
          await readMissingChatBodies(
            client: client,
            pull: pull,
            db: db!,
            unread: _pullFetchMemo.withoutBody,
            goOn: () =>
                ref.mounted &&
                !_closed &&
                epoch == _sessionEpoch &&
                _boundAuthenticated == true &&
                ref.read(proxySignInNeededProvider) == null &&
                ref.read(isOnlineProvider),
            whenIdle: () async {
              final activity = InteractionActivity.instance;
              if (activity.isInteracting) await activity.whenIdle;
              await sendsAheadOf(client)?.letThemPass();
            },
          );
        } catch (error, stackTrace) {
          DebugLogger.error(
            'missing-chats-failed',
            scope: 'sync/engine',
            error: error,
            stackTrace: stackTrace,
          );
        } finally {
          _missingChatsRead = null;
        }
      }),
    );
  }
}
