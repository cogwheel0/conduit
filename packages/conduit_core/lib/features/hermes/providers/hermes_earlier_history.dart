/// A long Hermes chat opens on its newest page
/// ([HermesDesktopApiService.getNewestSessionMessages]) and its earlier
/// messages are read after. Until they are in, the chat must not cut its
/// session by what it shows: a turn counted in the newest page is not the
/// same turn counted from the session's first.
library;

import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/utils/debug_logger.dart';

/// Set on the first message of a chat that shows only its newest page.
const String kHermesEarlierHistoryPendingMeta = 'hermesEarlierHistoryPending';

/// Whether [messages] are a chat's newest page, its earlier messages not
/// read yet.
bool hermesEarlierHistoryPending(List<ChatMessage> messages) =>
    messages.isNotEmpty &&
    messages.first.metadata?[kHermesEarlierHistoryPendingMeta] == true;

/// [messages], a chat's newest page, marked as one
/// ([hermesEarlierHistoryPending]).
List<ChatMessage> markHermesEarlierHistoryPending(List<ChatMessage> messages) {
  if (messages.isEmpty) return messages;
  final first = messages.first;
  return [
    first.copyWith(
      metadata: {...?first.metadata, kHermesEarlierHistoryPendingMeta: true},
    ),
    ...messages.skip(1),
  ];
}

/// A change to a Hermes chat's history (an edit, a retry, an undo, a branch)
/// asked of a chat that shows only its newest page.
final class HermesHistoryIncomplete extends StateError {
  HermesHistoryIncomplete()
    : super(
        "This Hermes chat's earlier messages are not loaded yet; it can't be "
        'changed until they are.',
      );
}

/// Throws [HermesHistoryIncomplete] when [messages] are only a newest page.
void throwIfHermesHistoryIncomplete(List<ChatMessage> messages) {
  if (hermesEarlierHistoryPending(messages)) throw HermesHistoryIncomplete();
}

/// [shown], a chat's newest page and whatever came after it, with the
/// earlier rows of [whole] (the session's whole history) put before it,
/// mapped by [map]. [shown] stays as it is, its messages' ids too, so
/// nothing keyed on them moves. Null when [whole] does not hold [shown]'s
/// first row: the history changed since, or is longer than a read holds.
///
/// The page starts at a question, so the earlier rows end a turn: no tool
/// call is split between them.
List<ChatMessage>? prependHermesEarlierHistory({
  required List<ChatMessage> shown,
  required List<Map<String, dynamic>> whole,
  required List<ChatMessage> Function(List<Map<String, dynamic>> rows) map,
}) {
  if (shown.isEmpty) return null;
  final first = shown.first;
  final rowId = first.metadata?[kHermesRowIdMeta];
  if (rowId is! int) return null;
  final at = whole.indexWhere((row) => hermesTranscriptRowId(row) == rowId);
  if (at < 0) return null;
  return [
    ...map(whole.sublist(0, at)),
    first.copyWith(
      metadata: {...?first.metadata}..remove(kHermesEarlierHistoryPendingMeta),
    ),
    ...shown.skip(1),
  ];
}

/// Where reading the open chat's earlier messages is.
enum HermesEarlierHistoryStatus { loading, failed }

/// The open chat's earlier messages, while they are being read or after
/// that failed; null once the chat holds its whole history.
typedef HermesEarlierHistory = ({
  String conversationId,
  HermesEarlierHistoryStatus status,
});

final hermesEarlierHistoryProvider =
    NotifierProvider<HermesEarlierHistoryController, HermesEarlierHistory?>(
      HermesEarlierHistoryController.new,
    );

/// Reads the open chat's earlier messages and puts them before the ones it
/// shows.
final class HermesEarlierHistoryController
    extends Notifier<HermesEarlierHistory?> {
  Future<bool>? _filling;
  String? _fillingFor;

  @override
  HermesEarlierHistory? build() => null;

  /// Waits until the open chat holds its whole history, reading it first
  /// when it shows only its newest page. False when that read failed or
  /// the chat changed meanwhile.
  Future<bool> ensureComplete() {
    if (!hermesEarlierHistoryPending(ref.read(chatMessagesProvider))) {
      return Future<bool>.value(true);
    }
    return fill();
  }

  /// Reads the open chat's whole history and puts its earlier messages
  /// before the ones shown; one read at a time per chat.
  Future<bool> fill() {
    final active = ref.read(activeConversationProvider);
    if (active == null ||
        !hermesEarlierHistoryPending(ref.read(chatMessagesProvider))) {
      return Future<bool>.value(true);
    }
    final running = _filling;
    if (running != null && _fillingFor == active.id) return running;
    _fillingFor = active.id;
    state = (
      conversationId: active.id,
      status: HermesEarlierHistoryStatus.loading,
    );
    late final Future<bool> filling;
    filling = _fill(active).whenComplete(() {
      if (identical(_filling, filling)) _filling = null;
    });
    _filling = filling;
    return filling;
  }

  Future<bool> _fill(Conversation active) async {
    final service = ref.read(hermesApiServiceProvider);
    final sessionId = active.metadata['hermesSessionId'];
    if (service == null || sessionId is! String) return _failed(active);
    final List<Map<String, dynamic>> whole;
    try {
      whole = await service.getSessionMessages(sessionId);
    } catch (error) {
      DebugLogger.warning(
        'earlier-history-read-failed',
        scope: 'hermes/sessions',
        data: {'errorType': error.runtimeType.toString()},
      );
      return _failed(active);
    }
    if (!ref.mounted) return false;
    final now = ref.read(activeConversationProvider);
    // Another chat, or this one through another connection: nothing here
    // to fill.
    if (now == null ||
        now.id != active.id ||
        !identical(ref.read(hermesApiServiceProvider), service)) {
      return false;
    }
    // Read and replaced with nothing awaited between: a reply streaming in
    // the meantime is never set back.
    final shown = ref.read(chatMessagesProvider);
    if (!hermesEarlierHistoryPending(shown)) {
      _settle(now);
      return true;
    }
    final connectionIdentity =
        now.metadata[kHermesConnectionIdentityMetadataKey];
    final trusted = connectionIdentity is String
        ? HermesLocalDocumentTrustStore.trustedDocumentKeys(
            connectionIdentity: connectionIdentity,
            sessionId: sessionId,
          )
        : const <String>{};
    final messages = prependHermesEarlierHistory(
      shown: shown,
      whole: whole,
      map: (rows) => hermesMessagesToChatMessages(
        rows,
        modelId: now.model,
        trustedLocalDocumentKeys: trusted,
        sensitiveValues: service.config.sensitiveValues,
      ),
    );
    if (messages == null) {
      DebugLogger.warning(
        'earlier-history-not-joined',
        scope: 'hermes/sessions',
        data: {'rows': whole.length},
      );
      return _failed(active);
    }
    ref.read(chatMessagesProvider.notifier).setMessages(messages);
    ref
        .read(activeConversationProvider.notifier)
        .set(
          inheritNativeHermesConversationProvenance(
            now,
            now.copyWith(messages: messages),
          ),
        );
    _settle(now);
    return true;
  }

  void _settle(Conversation conversation) {
    if (state?.conversationId == conversation.id) state = null;
  }

  bool _failed(Conversation conversation) {
    if (ref.mounted && _fillingFor == conversation.id) {
      state = (
        conversationId: conversation.id,
        status: HermesEarlierHistoryStatus.failed,
      );
    }
    return false;
  }
}

/// Waits until the open Hermes chat holds its whole history; throws
/// [HermesHistoryIncomplete] when it can't be read. [ref] reads providers
/// (a `Ref`, a `WidgetRef` or a container).
Future<void> awaitHermesWholeHistory(dynamic ref) async {
  final controller = ref.read(
    hermesEarlierHistoryProvider.notifier,
  ) as HermesEarlierHistoryController;
  if (!await controller.ensureComplete()) throw HermesHistoryIncomplete();
}
