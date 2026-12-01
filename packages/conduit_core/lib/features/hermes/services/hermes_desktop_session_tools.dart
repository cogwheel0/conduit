part of 'hermes_desktop_api_service.dart';

/// The most characters of messages an export reads, as Hermes Desktop
/// bounds its own (`getAllSessionMessages`): past it, Hermes's web
/// dashboard export is the way.
const int kHermesExportMaxJsonCharacters = 32000000;

/// The transcript is longer than an export reads ([kHermesExportMaxJsonCharacters]).
final class HermesExportTooLarge implements Exception {
  const HermesExportTooLarge();

  @override
  String toString() =>
      'This Hermes chat is too long to export from here; export it from '
      "Hermes's web dashboard.";
}

/// A Desktop Gateway's session search, export and checkpoints, as Hermes
/// Desktop offers them over the same gateway.
extension HermesDesktopSessionTools on HermesDesktopApiService {
  /// The gateway's full-text search of its sessions for [query] (by id
  /// first, then the messages' text), at most [limit] conversations.
  ///
  /// Throws [HermesSessionSearchUnavailable] on a gateway without it.
  Future<List<HermesSessionSearchHit>> searchSessions(
    String query, {
    int limit = 20,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const <HermesSessionSearchHit>[];
    final Object? data;
    try {
      data = await _requestJson(
        'GET',
        '/api/sessions/search',
        query: {'q': trimmed, 'limit': limit.clamp(1, 100)},
      );
    } catch (error) {
      if (_hermesDesktopHttpStatus(error) == 404) {
        throw const HermesSessionSearchUnavailable();
      }
      rethrow;
    }
    final results = _object(data)['results'];
    if (results is! List) return const <HermesSessionSearchHit>[];
    final seen = <String>{};
    return [
      for (final row in results.take(100))
        if (HermesSessionSearchHit.fromJson(row) case final hit?
            when seen.add(hit.sessionId))
          hit,
    ];
  }

  /// Session [id] as a JSON file, as Hermes Desktop exports one
  /// (`lib/session-export.ts`): when it was exported, the session's row and
  /// every stored message, compacted ones included, oldest first.
  Future<String> exportSession(
    String id, {
    String? title,
    DateTime? now,
  }) async {
    final storedId = _bindings[id]?.storedId ?? id;
    final session = await _runtimeGetSession(storedId);
    var characters = 0;
    final messages = await loadHermesDesktopTranscriptPages(
      (offset, limit) async {
        final body = await _requestJson(
          'GET',
          '/api/sessions/${Uri.encodeComponent(storedId)}/messages',
          query: {
            'limit': limit,
            'offset': offset,
            'order': 'oldest',
            'include_compacted': true,
            ..._sessionScope(storedId),
          },
        );
        // A backup is only as good as its pages: one not shaped as a list
        // of messages fails the export rather than read as empty.
        final rows = body is Map ? body['messages'] : null;
        if (rows is! List || rows.any((row) => row is! Map)) {
          throw StateError(
            'Hermes sent a page of this chat that could not be read; '
            'nothing was exported.',
          );
        }
        final page = [
          for (final row in rows) Map<String, dynamic>.from(row as Map),
        ];
        characters += jsonEncode(page).length;
        if (characters > kHermesExportMaxJsonCharacters) {
          throw const HermesExportTooLarge();
        }
        return page;
      },
      maximum: 1000000,
      // A page of large tool outputs can pass the transport's limit when
      // the whole chat does not: a page shrinks to one message first.
      minimumPageSize: 1,
    );
    final named = title ?? session?['title'];
    return const JsonEncoder.withIndent('  ').convert({
      'exported_at': (now ?? DateTime.now()).toUtc().toIso8601String(),
      'session_id': storedId,
      'title': named is String && named.isNotEmpty ? named : null,
      'session': session,
      'message_count': messages.length,
      'messages': messages,
    });
  }

  /// Session [storedId]'s file-system checkpoints, newest first
  /// (`rollback.list`).
  Future<HermesCheckpoints> listCheckpoints(String storedId) async {
    final binding = await _resume(storedId);
    return HermesCheckpoints.fromJson(
      _checkpointAnswer(
        await _rpc.request<Object?>(
          'rollback.list',
          params: {
            'session_id': binding.runtimeId,
            ..._sessionScope(binding.storedId),
          },
        ),
      ),
    );
  }

  /// What restoring checkpoint [hash] would change in session
  /// [storedId]'s working directory (`rollback.diff`).
  Future<HermesCheckpointDiff> checkpointDiff(
    String storedId,
    String hash,
  ) async {
    final binding = await _resume(storedId);
    return HermesCheckpointDiff.fromJson(
      _checkpointAnswer(
        await _rpc.request<Object?>(
          'rollback.diff',
          params: {
            'session_id': binding.runtimeId,
            'hash': hash,
            ..._sessionScope(binding.storedId),
          },
        ),
      ),
    );
  }

  /// [result] of a checkpoint read, refused when it names an error (an
  /// expired checkpoint), rather than read as an empty list or diff.
  Object? _checkpointAnswer(Object? result) {
    if (result is Map && result['error'] != null) {
      throw HermesDesktopRpcException(
        validateHermesBoundedString(result['error'], maxCharacters: 200) ??
            'Hermes could not read the checkpoint.',
      );
    }
    return result;
  }

  /// Puts session [storedId]'s working directory back to checkpoint [hash]
  /// on the gateway's machine (`rollback.restore`), keeping files edited by
  /// hand since. Hermes also rewinds the turn that made the changes; when it
  /// did, the chat reads its transcript again.
  Future<HermesRestoreResult> restoreCheckpoint(
    String storedId,
    String hash,
  ) async {
    final binding = await _resume(storedId);
    final HermesRestoreResult result;
    try {
      result = HermesRestoreResult.fromJson(
        await _rpc.request<Object?>(
          'rollback.restore',
          params: {
            'session_id': binding.runtimeId,
            'hash': hash,
            ..._sessionScope(binding.storedId),
          },
        ),
      );
    } on HermesDesktopRpcException catch (error) {
      // Sent, with no answer back: it may have taken turns off. What was
      // read of the session, or is being read, is not kept.
      if (error.deliveryAmbiguous) _lastTranscripts.remove(binding.storedId);
      rethrow;
    }
    if (result.success && result.historyRemoved > 0) {
      _lastTranscripts.remove(binding.storedId);
      _emitTranscriptChange(binding.storedId);
    }
    return result;
  }
}
