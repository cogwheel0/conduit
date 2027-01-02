import 'dart:async';

import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/features/chat/composer/composer_availability.dart';
import 'package:conduit_core/features/hermes/models/hermes_queued_turn.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// The Hermes session whose gateway queue the open chat shows: a Hermes
/// chat sent to a Desktop Gateway, the chats whose busy messages Send Next
/// queues there. Null for every other chat.
final hermesOpenChatQueueIdProvider = Provider.autoDispose<String?>(
  hermesOpenChatQueueId,
);

String? hermesOpenChatQueueId(Ref ref) {
  if (!isHermesDesktopComposer(ref.watch, ref.watch(selectedModelProvider))) {
    return null;
  }
  return ref.watch(
    activeConversationProvider.select((conversation) {
      if (!isNativeHermesConversation(conversation)) return null;
      final id = conversation?.metadata['hermesSessionId'];
      return id is String && id.isNotEmpty ? id : null;
    }),
  );
}

/// A Hermes chat's turns queued on its Desktop Gateway, by stored session
/// id, as the gateway lists them ([HermesDesktopQueue]); nothing is kept
/// here in their place. Null when there is no list to show: not a Desktop
/// Gateway, a gateway that lists no queues, or a read that failed before the
/// first list. While the gateway is out of reach, as it was listed last.
///
/// Read when watched unless this socket listed it already (the read
/// attaches the chat, so later changes come as events), and again whenever
/// the gateway's socket changes. Another Hermes connection rebuilds it, and
/// an edit or a removal still out on the old one answers null.
final hermesChatQueueProvider = NotifierProvider.autoDispose
    .family<HermesChatQueueController, List<HermesQueuedTurn>?, String>(
      HermesChatQueueController.new,
    );

class HermesChatQueueController extends Notifier<List<HermesQueuedTurn>?> {
  HermesChatQueueController(this.storedId);

  final String storedId;
  HermesDesktopApiService? _service;
  int _generation = 0;
  bool _reading = false;
  bool _readAgain = false;

  @override
  List<HermesQueuedTurn>? build() {
    final service = ref.watch(hermesApiServiceProvider);
    final generation = ++_generation;
    _reading = false;
    _readAgain = false;
    if (service is! HermesDesktopApiService) {
      _service = null;
      return null;
    }
    _service = service;
    final changes = service.queueChanges.listen((changed) {
      if (generation != _generation || !service.isSameChat(storedId, changed)) {
        return;
      }
      state = service.queuedTurnsFor(storedId);
      // The socket went, and what it listed may have changed unseen.
      if (!service.queueIsListed(storedId)) unawaited(_read(generation));
    });
    ref.onDispose(changes.cancel);
    // Listed already when the chat's own resume took it on this socket.
    if (!service.queueIsListed(storedId)) unawaited(_read(generation));
    return service.queuedTurnsFor(storedId);
  }

  /// Reads the queue, once at a time. A change heard meanwhile (the socket
  /// went or came) reads it again only if the read left nothing listed on
  /// the socket now in use; a gateway that lists no queues is not asked
  /// again until the next change.
  Future<void> _read(int generation) async {
    final service = _service;
    if (service == null) return;
    if (_reading) {
      _readAgain = true;
      return;
    }
    _reading = true;
    var unlisted = false;
    bool stale() => generation != _generation || !ref.mounted;
    try {
      final turns = await service.readQueue(storedId);
      unlisted = turns == null;
      if (!stale()) state = turns;
    } on Object {
      DebugLogger.warning('queue-read-failed', scope: 'hermes/queue');
      // An event may have listed it on this socket while the read was out.
      if (!stale()) state = service.queuedTurnsFor(storedId);
    } finally {
      if (!stale()) {
        _reading = false;
        final again =
            _readAgain && !unlisted && !service.queueIsListed(storedId);
        _readAgain = false;
        if (again) unawaited(_read(generation));
      }
    }
  }

  /// Another Hermes connection is in use, or this chat is no longer
  /// watched: what [service] answered is not this chat's any more.
  bool _stale(HermesDesktopApiService service, int generation) =>
      generation != _generation ||
      !ref.mounted ||
      !identical(ref.read(hermesApiServiceProvider), service);

  /// Whether an edit shows in the list at once: not while Hermes is out of reach.
  bool get showsEditsAtOnce => _service?.queueIsListed(storedId) ?? false;

  /// Saves [text] as queued turn [turnId]'s words; the gateway queues the
  /// edit last, under a new id. Pass the [submissionId] an
  /// [HermesQueueOutcome.unknown] answered with to save the same edit
  /// again: the gateway makes it once. A failure that says nothing is
  /// [HermesQueueOutcome.unknown] too. Null when another Hermes connection
  /// is in use by the time it answers.
  Future<HermesQueueEditResult?> edit(
    String turnId,
    String text, {
    String? submissionId,
  }) async {
    final service = _service;
    final generation = _generation;
    final id = submissionId ?? const Uuid().v4();
    if (service == null) return null;
    HermesQueueEditResult result;
    try {
      result = await service.editQueuedTurn(
        storedId,
        turnId,
        text.trim(),
        submissionId: id,
      );
    } on Object {
      DebugLogger.warning('queue-edit-failed', scope: 'hermes/queue');
      result = (outcome: HermesQueueOutcome.unknown, submissionId: id);
    }
    if (_stale(service, generation)) return null;
    return result;
  }

  /// What queues [turn] again once [remove] took it out, and answers whether Hermes has
  /// it: the gateway can't put one back, so it comes last, as an edited one does. Null
  /// where it may be more than its words, which are all that is known of it. It stays
  /// with the gateway it was queued at, whatever is in use or shown by then.
  Future<bool> Function()? undoOf(HermesQueuedTurn turn) {
    final service = _service;
    if (service == null || !turn.editable) return null;
    return () async {
      try {
        await service.queue(storedId, turn.text);
        return true;
      } on Object {
        DebugLogger.warning('queue-undo-failed', scope: 'hermes/queue');
        return false;
      }
    };
  }

  /// Takes queued turn [turnId] out; the gateway stops it instead if it
  /// started meanwhile. Null as for [edit].
  Future<HermesQueueOutcome?> remove(String turnId) async {
    final service = _service;
    final generation = _generation;
    if (service == null) return null;
    HermesQueueOutcome outcome;
    try {
      outcome = await service.removeQueuedTurn(storedId, turnId);
    } on Object {
      DebugLogger.warning('queue-remove-failed', scope: 'hermes/queue');
      outcome = HermesQueueOutcome.unknown;
    }
    if (_stale(service, generation)) return null;
    return outcome;
  }
}
