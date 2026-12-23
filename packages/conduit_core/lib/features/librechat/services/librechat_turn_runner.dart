import 'dart:async';
import 'dart:io' show IOException;

import 'package:dio/dio.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/features/librechat/models/librechat_stream_event.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_stream_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_stream_reducer.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// What a LibreChat turn reports as it runs.
@immutable
sealed class LibreChatTurnUpdate {
  const LibreChatTurnUpdate();
}

/// The server accepted the turn.
final class LibreChatTurnStarted extends LibreChatTurnUpdate {
  const LibreChatTurnStarted(this.generation);

  final LibreChatGeneration generation;
}

/// The server saved the user's message, with the ids it gave it.
final class LibreChatTurnCreated extends LibreChatTurnUpdate {
  const LibreChatTurnCreated(this.userMessage);

  final Map<String, dynamic> userMessage;
}

/// The reply changed: [parts] is all of it so far.
final class LibreChatTurnProgress extends LibreChatTurnUpdate {
  const LibreChatTurnProgress({
    required this.responseMessageId,
    required this.parts,
    required this.attachments,
  });

  final String? responseMessageId;
  final List<Map<String, dynamic>> parts;
  final List<Map<String, dynamic>> attachments;
}

/// The run waits for the user to approve a tool or answer a question.
final class LibreChatTurnPaused extends LibreChatTurnUpdate {
  const LibreChatTurnPaused(this.action);

  final Map<String, dynamic> action;
}

/// The run waits on no one: a resume snapshot without a pause. One shown
/// before was answered elsewhere (in LibreChat's web app, say) while the
/// stream was away.
final class LibreChatTurnPauseCleared extends LibreChatTurnUpdate {
  const LibreChatTurnPauseCleared();
}

/// Whether the server can be [reached], told as it changes: not once the
/// tries ran out and it could not say whether it still writes the reply,
/// and again with the first thing it says after that.
final class LibreChatTurnReach extends LibreChatTurnUpdate {
  const LibreChatTurnReach({required this.reached});

  final bool reached;
}

/// The server titled the conversation.
final class LibreChatTurnTitled extends LibreChatTurnUpdate {
  const LibreChatTurnTitled(this.title);

  final String title;
}

/// The turn ended. [frame] is the final frame when it carried the result;
/// null when the result has to be fetched (the generation was gone,
/// replaced, or reconciled). Either way the conversation should be fetched
/// again so the local copy holds what the server saved.
final class LibreChatTurnFinished extends LibreChatTurnUpdate {
  const LibreChatTurnFinished({
    required this.conversationId,
    this.frame,
    this.aborted = false,
    this.lostTrack = false,
  });

  final String conversationId;
  final LibreChatStreamFinal? frame;
  final bool aborted;

  /// Following gave up after [LibreChatTurnRunner.maxReconnects] dropped
  /// connections, and the server says it no longer writes the reply: nothing
  /// says how the reply ended.
  final bool lostTrack;
}

/// The turn failed with what the server said.
final class LibreChatTurnFailed extends LibreChatTurnUpdate {
  const LibreChatTurnFailed(this.message, {this.illegalRequest = false});

  final String message;

  /// The server refused this client's User-Agent. A bug, and a ban risk.
  final bool illegalRequest;
}

/// Runs LibreChat turns from start to end, across dropped connections.
///
/// A generation runs on the server whether or not anyone listens, so a
/// subscription that drops is picked up again with `resume`, which starts
/// from the server's snapshot. Once [maxReconnects] tries in a row brought
/// nothing new, the server is asked before each further one whether it still
/// writes the reply. When it does not, the turn ends as
/// [LibreChatTurnFinished] without a frame: the server still saves the
/// reply, so fetching the conversation recovers it. When it cannot be asked
/// (offline, or the server is down), the reply is neither over nor failed,
/// and following goes on until it can, or the turn is cancelled.
final class LibreChatTurnRunner {
  LibreChatTurnRunner(
    this._streams, {
    this.maxReconnects = 5,
    Future<void> Function(Duration delay)? sleep,
    CancelToken? cancelToken,
  }) : assert(maxReconnects > 0),
       _sleep = sleep ?? Future<void>.delayed,
       _cancelToken = cancelToken {
    // Once here: a listener added by each wait would stay on the token.
    cancelToken?.whenCancel.then((_) => endWait());
  }

  final LibreChatStreamClient _streams;
  final int maxReconnects;
  final Future<void> Function(Duration delay) _sleep;

  /// Cancels the start and the stream in flight; a cancelled runner stops
  /// rather than reconnecting.
  final CancelToken? _cancelToken;

  bool get _cancelled => _cancelToken?.isCancelled ?? false;

  /// Ends the wait under way between two tries.
  Completer<void>? _waiting;

  /// Whether the next wait is passed over: it was ended before it began.
  bool _skipsWait = false;

  /// Tries the stream again without waiting, now or, while a request is
  /// still out, after it: the turn was stopped, say, and its end is there
  /// to read.
  void endWait() {
    final waiting = _waiting;
    if (waiting == null) {
      _skipsWait = true;
    } else if (!waiting.isCompleted) {
      waiting.complete();
    }
  }

  Future<void> _wait(Duration delay) async {
    if (_skipsWait) {
      _skipsWait = false;
      return;
    }
    final waiting = _waiting = Completer<void>();
    await Future.any<void>([_sleep(delay), waiting.future]);
    _waiting = null;
  }

  /// Starts [request] and follows it to the end. Throws what
  /// [LibreChatStreamClient.start] throws when the server will not take it.
  Stream<LibreChatTurnUpdate> run(LibreChatTurnRequest request) async* {
    final generation = await _streams.start(
      request,
      cancelToken: _cancelToken,
    );
    yield LibreChatTurnStarted(generation);
    if (!generation.isLive) {
      yield LibreChatTurnFinished(conversationId: generation.conversationId);
      return;
    }
    yield* follow(
      generation.conversationId,
      generationCreatedAt: generation.createdAt,
      resume: generation.outcome == LibreChatStartOutcome.resumed,
    );
  }

  /// Follows the generation running in [conversationId] to the end; with
  /// [resume], from the server's snapshot (after a restart, say). [status] is
  /// what the server just said of it, told first: the stream may never open.
  Stream<LibreChatTurnUpdate> follow(
    String conversationId, {
    int? generationCreatedAt,
    bool resume = false,
    Map<String, dynamic>? status,
  }) async* {
    final reducer = LibreChatStreamReducer();
    if (status != null) {
      yield* Stream.fromIterable(_snapshot(reducer, _syncOf(status)));
    }
    var resumeNext = resume;
    var failures = 0;
    var reached = true;
    while (true) {
      try {
        await for (final event in _streams.subscribe(
          conversationId,
          generationCreatedAt: generationCreatedAt,
          resume: resumeNext,
          cancelToken: _cancelToken,
        )) {
          if (!reached) {
            reached = true;
            yield const LibreChatTurnReach(reached: true);
          }
          if (event is LibreChatStreamSync) {
            yield* Stream.fromIterable(_snapshot(reducer, event));
            continue;
          }
          final changed = reducer.apply(event);
          // Only the reply moving on earns back the retry budget: a resume
          // snapshot comes first on every reconnect, so a stream that sends
          // one and drops would otherwise retry forever.
          if (changed) failures = 0;
          switch (event) {
            case LibreChatStreamCreated(:final userMessage):
              yield LibreChatTurnCreated(userMessage);
            case LibreChatStreamTitle(:final title):
              if (title.trim().isNotEmpty) yield LibreChatTurnTitled(title);
            case LibreChatStreamPendingAction(:final action):
              yield LibreChatTurnPaused(action);
            case LibreChatStreamFinal():
              if (!event.reconcile && reducer.parts.isNotEmpty) {
                yield _progress(reducer);
              }
              yield LibreChatTurnFinished(
                conversationId: conversationId,
                frame: event.reconcile ? null : event,
                aborted: event.aborted,
              );
              return;
            case LibreChatStreamFailed(:final message):
              yield LibreChatTurnFailed(
                message,
                illegalRequest: event.isIllegalRequest,
              );
              return;
            default:
              if (changed) yield _progress(reducer);
          }
        }
      } on LibreChatApiException catch (error) {
        if (_cancelled) return;
        DebugLogger.warning(
          'follow-failed',
          scope: 'librechat/turn',
          data: {'status': error.statusCode},
        );
        if (_refusal(error) case final refused?) {
          yield refused;
          return;
        }
      } on DioException catch (error) {
        // The body broke off after the stream opened.
        final cause = error.error;
        if (cause is LibreChatSessionExpiredException) throw cause;
        DebugLogger.warning(
          'follow-dropped',
          scope: 'librechat/turn',
          data: {'type': error.type.name},
        );
      } on IOException catch (error) {
        DebugLogger.warning(
          'follow-dropped',
          scope: 'librechat/turn',
          data: {'error': error.runtimeType.toString()},
        );
      }
      if (_cancelled) return;
      // The subscription ended without a final frame: the connection
      // dropped, or the server closed a paused stream. Pick it up again.
      if (failures < maxReconnects) {
        failures++;
      } else {
        // A long think or tool call sends nothing, and a proxy that drops
        // quiet connections can use up every try while the reply goes on.
        Map<String, dynamic>? status;
        try {
          status = await _streams.status(
            conversationId,
            cancelToken: _cancelToken,
          );
        } on LibreChatApiException catch (error) {
          if (_cancelled) return;
          DebugLogger.warning(
            'status-failed',
            scope: 'librechat/turn',
            data: {'status': error.statusCode},
          );
          if (_refusal(error) case final refused?) {
            yield refused;
            return;
          }
        }
        if (_cancelled) return;
        if (reached != (status != null)) {
          reached = !reached;
          yield LibreChatTurnReach(reached: reached);
        }
        // Active proves nothing unless both sides name the generation: it
        // may be a newer turn's.
        if (status != null &&
            (status['active'] != true ||
                generationCreatedAt == null ||
                status['createdAt'] != generationCreatedAt)) {
          yield LibreChatTurnFinished(
            conversationId: conversationId,
            lostTrack: true,
          );
          return;
        }
        // The stream may never get as far as its snapshot, and the run may
        // wait for the user: the status carries the same one.
        if (status != null) {
          yield* Stream.fromIterable(_snapshot(reducer, _syncOf(status)));
        }
      }
      await _wait(Duration(milliseconds: 500 * (1 << (failures - 1))));
      if (_cancelled) return;
      resumeNext = true;
    }
  }

  /// The snapshot [status] carries, as the stream sends it.
  static LibreChatStreamSync _syncOf(Map<String, dynamic> status) {
    final snapshot = status['resumeState'];
    return LibreChatStreamSync(
      resumeState: {
        if (snapshot is Map) ...Map<String, dynamic>.from(snapshot),
        'pendingAction': status['pendingAction'],
      },
      pendingEvents: const [],
    );
  }

  /// What [sync], from the stream or a status, tells anew. A pause, a title
  /// and the reply are passed on only when they changed: the same ones come
  /// with every try, and the user may have answered or renamed since.
  static Iterable<LibreChatTurnUpdate> _snapshot(
    LibreChatStreamReducer reducer,
    LibreChatStreamSync sync,
  ) sync* {
    final replyId = reducer.responseMessageId;
    final titled = reducer.title;
    final paused = reducer.pendingAction;
    final changed = reducer.apply(sync);
    final userMessage = reducer.userMessage;
    if (userMessage != null) yield LibreChatTurnCreated(userMessage);
    final action = reducer.pendingAction;
    final actionId = action?['actionId'];
    if (action != null &&
        (actionId == null || actionId != paused?['actionId'])) {
      yield LibreChatTurnPaused(action);
    } else if (action == null && paused != null) {
      yield const LibreChatTurnPauseCleared();
    }
    final title = reducer.title;
    if (title != null && title != titled) yield LibreChatTurnTitled(title);
    if (changed || reducer.responseMessageId != replyId) {
      yield _progress(reducer);
    }
  }

  /// How the turn ends when a request that follows it failed with [error],
  /// or null when asking again can still help. An ended session is thrown.
  ///
  /// A refusal (a ban, a permission taken away) is not a dropped connection:
  /// asking again only repeats it, and the reply cannot be shown as finished
  /// when it was never followed.
  static LibreChatTurnFailed? _refusal(LibreChatApiException error) {
    if (error is LibreChatSessionExpiredException) throw error;
    return _isRefusal(error.statusCode)
        ? LibreChatTurnFailed(error.message)
        : null;
  }

  /// A client error the server would give again: any 4xx but 408 (timed
  /// out) and 429 (asked to wait), which a retry can outlast.
  static bool _isRefusal(int? status) =>
      status != null &&
      status >= 400 &&
      status < 500 &&
      status != 408 &&
      status != 429;

  static LibreChatTurnProgress _progress(LibreChatStreamReducer reducer) =>
      LibreChatTurnProgress(
        responseMessageId: reducer.responseMessageId,
        parts: reducer.parts,
        attachments: List.unmodifiable(reducer.attachments),
      );
}
