part of 'hermes_desktop_api_service.dart';

/// The id of the newest of [rows], a session's as it was sent [question], 0 for none.
/// Read a moment late, the newest is that question itself: it was not there before.
int? hermesNewestRowBefore(List<Map<String, dynamic>> rows, Object? question) {
  final newest = rows.lastOrNull;
  final id = newest?['id'];
  if (newest == null) return 0;
  if (id is! int) return null;
  return hermesRowAsks(newest, question) ? id - 1 : id;
}

/// The most sessions whose queue is kept; the least recently listed go.
const int _kMaxHermesQueueListings = 64;

/// One session's queue as its gateway last listed it, on socket [socket].
final class _HermesQueueListing {
  const _HermesQueueListing({
    required this.socket,
    required this.epoch,
    required this.sequence,
    required this.turns,
    this.own,
    this.asked = const {},
    this.running,
  });

  final int socket;

  /// Where in the session's event stream the list was taken (its replay
  /// epoch and sequence): an older list never replaces a newer one.
  final String? epoch;
  final int? sequence;

  /// The turns still queued, in the order the gateway runs them.
  final List<HermesQueuedTurn> turns;

  /// The turn of this client's that the gateway is about to run, left out of
  /// [turns].
  final HermesQueuedTurn? own;

  /// Those of [turns] that a person asked, which a chat shows as a question: no
  /// automation's.
  final Set<String> asked;

  /// The turn that the gateway runs, whoever's it is. Without words where no client
  /// shows them as a question.
  final HermesQueuedTurn? running;

  _HermesQueueListing without(String turnId) => _HermesQueueListing(
    socket: socket,
    epoch: epoch,
    sequence: sequence,
    own: own,
    asked: asked,
    running: asked.contains(turnId)
        ? turns.where((turn) => turn.id == turnId).firstOrNull ?? running
        : HermesQueuedTurn(id: turnId, text: ''),
    turns: List.unmodifiable(turns.where((turn) => turn.id != turnId)),
  );

  bool newerThan(String? epoch, int? sequence) =>
      epoch != null &&
      sequence != null &&
      this.epoch == epoch &&
      this.sequence != null &&
      this.sequence! > sequence;
}

/// A message on its way into a queue. It is shown there from the press on, under
/// its submission id until the gateway has named it. It can't be edited before
/// that: an editor would lose its row to the gateway's.
final class _HermesSentTurn {
  _HermesSentTurn(String submissionId, String text, {this.editOf})
    : turn = HermesQueuedTurn(
        id: submissionId,
        text: text,
        submissionId: submissionId,
      );

  final HermesQueuedTurn turn;

  /// The queued turn that it is an edit of.
  final String? editOf;

  /// How its way ended: with the gateway's id for it, or none where it was not taken.
  /// Not [known] where the answer was lost, or named none.
  final Completer<({bool known, String? id})> admitted = Completer();

  /// Taken out of the queue before it went to the gateway.
  final Completer<void> takenBack = Completer<void>();

  /// Whether the gateway can have it: then only that takes it out.
  bool isOut = false;
}

/// Each session's listing, by runtime id.
final class _HermesQueueListings extends MapView<String, _HermesQueueListing> {
  _HermesQueueListings() : super({});

  /// How far each session's events have come: their epoch and the newest number.
  final Map<String, (String epoch, int sequence)> places = {};

  /// The submissions whose turns this client is telling in their chats. The
  /// gateway lists each as queued for the moment before it runs it.
  final Set<String> own = {};

  /// What waited, by stored session id, as the socket went that listed it. It waits at
  /// the gateway still, for all that is known, until that says otherwise.
  final Map<String, List<HermesQueuedTurn>> lastKnown = {};

  /// The messages on their way, by stored session id, until the gateway tells
  /// of them.
  final Map<String, List<_HermesSentTurn>> sent = {};

  /// The submissions queued from here, each until its turn begins or it is out of the
  /// queue: with its session, once Hermes has said that it took it.
  final Map<String, String?> queuedHere = {};

  /// The submissions sent from here as turns that wait after all: each has its question
  /// in its chat, with an answer that says so.
  final Set<String> inChat = {};

  /// The turns being taken out or edited, and those that were, by the gateway's id or
  /// the submission's: none shows, whatever an older list still has.
  final Set<String> leaving = {};

  void leaves(String turnId) {
    if (leaving.length >= _kMaxHermesQueueListings) leaving.remove(leaving.first);
    leaving.add(turnId);
  }

  /// Where the turn that ended last in each session is stored, by runtime id, until the
  /// next one begins.
  final Map<String, HermesTurnRows> ended = {};

  /// What comes of the turns that began by themselves, for who follows them.
  final List<HermesHeldEvents> held = [];

  /// The questions on their way ([HermesQuestionsAhead]), each with its session.
  final Map<Completer<void>, String> ahead = {};

  final started = StreamController<HermesStartedTurn>.broadcast();
  StreamSubscription<HermesDesktopEvent>? starts;

  void close(StreamController<String> changes) {
    unawaited(changes.close());
    unawaited(starts?.cancel());
    unawaited(started.close());
  }
}

/// Hermes runs nothing while a question is on its way to it, or while it cuts a session
/// for one that is asked again. A message for its queue would be asked at once then, and
/// the cut refused.
extension HermesQuestionsAhead on HermesDesktopApiService {
  /// A question for session [sessionId] is on its way: a message for that queue waits
  /// until what this gives is called, once Hermes has the question or won't get it.
  void Function() questionAhead(String sessionId) {
    final over = Completer<void>();
    _queues.ahead[over] = sessionId;
    return () {
      if (_queues.ahead.remove(over) != null) over.complete();
    };
  }

  Future<void> _behindQuestions(String sessionId) async {
    while (true) {
      final ahead = [
        for (final MapEntry(key: over, value: session) in _queues.ahead.entries)
          if (_queueOf(session) == _queueOf(sessionId)) over.future,
      ];
      if (ahead.isEmpty) return;
      await Future.wait(ahead);
    }
  }
}

extension _HermesDesktopQueueEvents on HermesDesktopApiService {
  String _queueOf(String sessionId) =>
      _bindings[sessionId]?.storedId ??
      _storedIdForRuntime(sessionId) ??
      sessionId;

  /// Shows [text] in [sessionId]'s queue, where that is listed, while [submit]
  /// takes it there under [submissionId], which gives the gateway's id for it. Before
  /// that it waits for [ready], and is taken there only if [submit]'s argument says so as
  /// it goes: it can be taken back until then. False where it was.
  Future<bool> _whileSent(
    String sessionId,
    String submissionId,
    String text, {
    required Future<void> Function() ready,
    required Future<String?> Function(bool Function() goesOut) submit,
    required bool Function() canHaveArrived,
  }) async {
    final queue = _queueOf(sessionId);
    if (!queueIsListed(queue)) {
      await ready();
      await submit(() => true);
      return true;
    }
    final sent = _HermesSentTurn(submissionId, text);
    (_queues.sent[queue] ??= []).add(sent);
    _queueChanges.add(queue);
    try {
      await Future.any([ready(), sent.takenBack.future]);
      final id = sent.takenBack.isCompleted
          ? null
          : await submit(() => sent.isOut = !sent.takenBack.isCompleted);
      if (sent.takenBack.isCompleted) return false;
      sent.admitted.complete((known: id != null, id: id));
      return true;
    } on Object {
      if (sent.takenBack.isCompleted) return false;
      sent.admitted.complete((known: !canHaveArrived(), id: null));
      _forgetSent(queue, (turn) => identical(turn, sent));
      if (!_queueChanges.isClosed) _queueChanges.add(queue);
      rethrow;
    }
  }

  Future<void> _runtimeQueue(String storedId, String text) async {
    // Sent again under the same submission id after a lost answer, the
    // prompt is still queued once.
    final submissionId = const Uuid().v4();
    var unsure = false;
    await _fromHere(storedId, submissionId, () => _whileSent(storedId, submissionId, text,
        canHaveArrived: () => unsure,
        ready: () => _behindQuestions(storedId), submit: (goesOut) async {
      final binding = await _resume(storedId);
      if (!goesOut()) return null;
      if (!_canonical) {
        await _queueByWords(storedId, binding, text);
        return null;
      }
      Future<String?> submit(HermesSessionBinding binding) async {
        final admitted = await _rpc.request<Object?>(
          'prompt.submit',
          params: {
            'session_id': binding.runtimeId,
            'text': text,
            'queued': true,
            'submission_id': submissionId,
            ..._sessionScope(binding.storedId),
          },
        );
        return admitted is Map
            ? validateHermesOpaqueIdentifier(admitted['admission_id'])
            : null;
      }

      try {
        return await submit(binding);
      } on HermesDesktopRpcException catch (error) {
        if (!error.deliveryAmbiguous) rethrow;
        unsure = true;
        final again = (await _resumeSnapshot(storedId, refresh: true)).binding;
        try {
          return await submit(again);
        } on HermesDesktopRpcException catch (error) {
          // Had it the first one, it would have answered with that.
          unsure = error.deliveryAmbiguous;
          rethrow;
        }
      }
    }), (went) => went);
  }

  /// Runs [queues], which queues submission [id] from here: until then no list has it.
  /// [took] tells of an answer whether Hermes has it, or may have.
  Future<T> _fromHere<T>(
    String storedId,
    String id,
    Future<T> Function() queues, [
    bool Function(T answer)? took,
  ]) async {
    final mine = _queues.queuedHere..[id] = null;
    var has = false;
    try {
      final answer = await queues();
      has = took?.call(answer) ?? true;
      return answer;
    } finally {
      // Its turn can have begun by now.
      if (!has) {
        mine.remove(id);
      } else if (mine.containsKey(id)) {
        mine[id] = _queueOf(storedId);
      }
    }
  }

  /// Queues [text] on a gateway without submission ids.
  Future<void> _queueByWords(
    String storedId,
    HermesSessionBinding binding,
    String text,
  ) async {
    final baseline = await _matchingPromptMarkers(storedId, text);
    try {
      await _rpc.request<Object?>(
        'prompt.submit',
        params: {
          'session_id': binding.runtimeId,
          'text': text,
          'queued': true,
          ..._sessionScope(binding.storedId),
        },
      );
    } on HermesDesktopRpcException catch (error) {
      if (!error.deliveryAmbiguous ||
          !await _ambiguousPromptWasAccepted(storedId, text, baseline)) {
        rethrow;
      }
    }
  }

  bool _forgetSent(String queue, bool Function(_HermesSentTurn sent) test) {
    final sent = _queues.sent[queue];
    if (sent == null) return false;
    final before = sent.length;
    sent.removeWhere(test);
    if (sent.isEmpty) _queues.sent.remove(queue);
    return sent.length != before;
  }

  /// Takes the shown turn [turnId] out again where it waits here still. False where the
  /// gateway can have it.
  bool _takeBack(String storedId, String turnId) {
    final queue = _queueOf(storedId);
    final sent = _queues.sent[queue]
        ?.where((sent) => sent.turn.id == turnId && !sent.isOut)
        .firstOrNull;
    if (sent == null) return false;
    sent.takenBack.complete();
    sent.admitted.complete((known: true, id: null));
    _forgetSent(queue, (turn) => identical(turn, sent));
    _queueChanges.add(queue);
    return true;
  }

  /// The message on its way that the queue shows as [turnId].
  _HermesSentTurn? _sentAs(String storedId, String turnId) =>
      _queues.sent[_queueOf(storedId)]
          ?.where((sent) => sent.turn.id == turnId)
          .firstOrNull;

  /// The gateway's id for what [sent] came to, once its way has ended: its own, or that
  /// of the turn it was to edit, where that stands as it was. Not [known] where the
  /// gateway couldn't be asked, or lists neither.
  Future<({bool known, String? id})> _wentAs(
    String storedId,
    _HermesSentTurn sent,
  ) async {
    final end = await sent.admitted.future;
    if (end.known) return (known: true, id: end.id ?? sent.editOf);
    try {
      await _resumeSnapshot(storedId, refresh: true);
    } on Object {
      return (known: false, id: null);
    }
    final listing = _listingFor(storedId);
    final turns = [...?listing?.turns, ?listing?.own];
    final turn =
        turns.where((turn) => turn.submissionId == sent.turn.id).firstOrNull ??
        turns.where((turn) => turn.id == sent.editOf).firstOrNull;
    return (known: turn != null, id: turn?.id);
  }

  /// How far session [runtimeId]'s events have come on this socket: their domain (the
  /// session and its epoch) and the newest number. What comes after belongs to a turn
  /// sent now.
  ((String, String?)?, int?) _knownPlace(String runtimeId) =>
      switch (_queues.places[runtimeId]) {
        (final epoch, final sequence) => ((runtimeId, epoch), sequence),
        null => (null, null),
      };

  void _notePlace(String? runtimeId, String? epoch, int? sequence) {
    if (runtimeId == null || epoch == null || sequence == null) return;
    final places = _queues.places;
    final known = places.remove(runtimeId);
    if (places.length >= _kMaxHermesQueueListings) {
      places.remove(places.keys.first);
    }
    places[runtimeId] = known != null && known.$1 == epoch && known.$2 > sequence
        ? known
        : (epoch, sequence);
  }

  /// Notes what a session authority's [event] tells of its session: how far that has
  /// come, and with every change its whole queue.
  void _noteSessionEvent(HermesDesktopEvent event) {
    if (!_rpc.sessionAuthority) return;
    _notePlace(event.sessionId, event.replayEpoch, event.seq);
    if (event.type != 'session.info') return;
    _adoptQueue(
      event.sessionId,
      event.payload['pending'],
      epoch: event.replayEpoch,
      sequence: event.seq,
    );
  }

  /// Takes the queue of a snapshot that [socket] answered. Before any wait: a
  /// list another socket answered is never stamped as the current one's.
  void _adoptSnapshotQueue(
    String runtimeId,
    Map<String, dynamic> snapshot, {
    required String storedId,
    required int socket,
    String from = 'resume',
  }) {
    if (!_canonical || socket != _rpc.socketGeneration) return;
    final epoch = snapshot['replay_epoch']?.toString();
    final sequence = switch (snapshot['last_sequence']) {
      final int sequence => sequence,
      _ => null,
    };
    _notePlace(runtimeId, epoch, sequence);
    _adoptQueue(
      runtimeId,
      snapshot['pending'],
      storedId: storedId,
      from: from,
      epoch: epoch,
      sequence: sequence,
    );
  }

  /// Takes a session's `pending` list (a resume's snapshot, a
  /// `session.info` event) as its queue. Rows the gateway already runs
  /// (`started`, a steer handed to the running turn, `unknown`) are not
  /// queued, nor is a turn of this client's that it is about to run: the first
  /// that waits, shown or not, with none `started` or `unknown`, which holds the
  /// queue. Behind another it waits as any does.
  void _adoptQueue(
    String? runtimeId,
    Object? pending, {
    String? storedId,
    String? epoch,
    int? sequence,
    String from = 'event',
  }) {
    final runtime = validateHermesOpaqueIdentifier(runtimeId);
    if (runtime == null || pending is! List) return;
    final socket = _rpc.socketGeneration;
    final known = _queues[runtime];
    if (known != null &&
        known.socket == socket &&
        known.newerThan(epoch, sequence)) {
      return;
    }
    final rows = pending.whereType<Map>().take(256).toList()
      ..sort((a, b) {
        final left = a['sequence'];
        final right = b['sequence'];
        return (left is int ? left : 0).compareTo(right is int ? right : 0);
      });
    final turns = <HermesQueuedTurn>[
      for (final row in rows)
        if (row['status'] == 'queued' &&
            row['steering'] != true &&
            // Model-facing input (a widget intent, a goal control) that no
            // client shows as a prompt.
            row['display_kind'] != 'hidden')
          if (validateHermesOpaqueIdentifier(row['admission_id'])
              case final id?)
            HermesQueuedTurn(
              id: id,
              text: row['text'] is String ? row['text'] as String : '',
              submissionId: validateHermesOpaqueIdentifier(row['input_id']),
              editable:
                  row['controls'] is List &&
                  (row['controls'] as List).contains('replace'),
            ),
    ];
    HermesQueuedTurn? own;
    if (!rows.any(
      (row) => const {'started', 'unknown'}.contains(row['status']),
    )) {
      final next = rows.where((row) => row['status'] == 'queued').firstOrNull;
      final id = next?['input_id'];
      if (_queues.own.contains(id)) {
        own = turns.where((turn) => turn.submissionId == id).firstOrNull;
        turns.remove(own);
      }
    }
    _queues.remove(runtime);
    if (_queues.length >= _kMaxHermesQueueListings) {
      _queues.remove(_queues.keys.first);
    }
    _queues[runtime] = _HermesQueueListing(
      socket: socket,
      epoch: epoch,
      sequence: sequence,
      turns: List.unmodifiable(turns),
      own: own,
      running: rows.reversed
          .where((row) => row['status'] == 'started' && row['steering'] != true)
          .map(
            (row) => switch (validateHermesOpaqueIdentifier(row['admission_id'])) {
              final id? => HermesQueuedTurn(
                id: id,
                text: switch (row['text']) {
                  final String text
                      when row['display_kind'] == null &&
                          row['automation'] != true =>
                    text,
                  _ => '',
                },
              ),
              null => null,
            },
          )
          .nonNulls
          .firstOrNull,
      asked: {
        for (final row in rows)
          if (row['automation'] != true &&
              row['display_kind'] == null &&
              !_queues.inChat.contains(row['input_id']))
            '${row['admission_id']}',
      },
    );
    // Told of here, whatever became of them, or taken before this list was made.
    final queue = storedId ?? _storedIdForRuntime(runtime) ?? runtime;
    _queues.lastKnown.remove(queue);
    _queues.queuedHere.removeWhere(
      (id, session) =>
          session == queue && !rows.any((row) => row['input_id'] == id),
    );
    final told = _forgetSent(
      queue,
      (sent) =>
          sent.admitted.isCompleted ||
          rows.any((row) => row['input_id'] == sent.turn.submissionId),
    );
    if (told ||
        known == null ||
        known.socket != socket ||
        !_sameTurns(known.turns, turns)) {
      // Names neither the session nor its words: enough to tell next time
      // whether a session's changes stopped reaching this client.
      DebugLogger.info(
        'queue-adopted',
        scope: 'hermes/queue',
        data: {
          'from': from,
          'turns': turns.length,
          'socket': socket,
          'sequence': ?sequence,
        },
      );
      _queueChanges.add(queue);
    }
  }

  /// A turn that waited runs now: it is out of the queue in the same step in which
  /// its chat hears of it. A turn sent from here has a run already.
  void _turnBegan(HermesDesktopEvent event) {
    _queues.held
      ..forEach((held) => held.add(event))
      ..removeWhere((held) => !held.open);
    final runtime = event.sessionId;
    if (event.type == 'message.complete' && runtime != null) {
      _queues.ended.remove(runtime);
      if (hermesTurnRows(event.payload['persisted_turn']) case final rows?) {
        _queues.ended[runtime] = rows;
      }
    }
    if (event.type != 'message.start' || !_rpc.sessionAuthority) return;
    final before = _queues.ended.remove(runtime);
    final listing = _queues[runtime];
    final turn = listing?.turns
        .where((turn) => turn.id == event.admissionId)
        .firstOrNull;
    if (runtime == null ||
        listing == null ||
        turn == null ||
        _queues.own.contains(turn.submissionId)) {
      return;
    }
    _queues[runtime] = listing.without(turn.id);
    final here = _queues.queuedHere.containsKey(turn.submissionId);
    _queues.queuedHere.remove(turn.submissionId);
    final queue = _storedIdForRuntime(runtime) ?? runtime;
    if (listing.asked.contains(turn.id) && _queues.started.hasListener) {
      final events = HermesHeldEvents(turn.id)..add(event);
      _queues.held.add(events);
      _queues.started.add(
        HermesStartedTurn(
          storedId: queue,
          turn: turn,
          socket: _rpc.socketGeneration,
          queuedHere: here,
          events: events,
          before: before,
        ),
      );
    }
    _queueChanges.add(queue);
  }

  /// Turn [submissionId] is told no more in its chat. Where [error] doesn't know
  /// what became of it, it may still wait, and is listed again.
  void _ownTurnEnded(String? submissionId, HermesRunError? error) {
    if (!_queues.own.remove(submissionId) ||
        error?.code != AnswerErrorCode.hermesUnsure ||
        identical(error, kHermesUnknownAdmission)) {
      return;
    }
    for (final MapEntry(key: runtime, value: listing)
        in _queues.entries.toList()) {
      final own = listing.own;
      if (own == null || own.submissionId != submissionId) continue;
      _queues.inChat.add(submissionId!);
      if (_queues.inChat.length > _kMaxHermesQueueListings) {
        _queues.inChat.remove(_queues.inChat.first);
      }
      _queues[runtime] = _HermesQueueListing(
        socket: listing.socket,
        epoch: listing.epoch,
        sequence: listing.sequence,
        turns: List.unmodifiable([own, ...listing.turns]),
        // Its own question is in its chat already.
        asked: listing.asked.difference({own.id}),
        running: listing.running,
      );
      _queueChanges.add(_storedIdForRuntime(runtime) ?? runtime);
    }
  }

  /// The socket went: what it listed may have changed unseen, so every queue is read
  /// again, and shown as it was until then. Every chat this client attached hears it, a
  /// read still out on that socket included.
  void _forgetQueuesOnDisconnect() {
    for (final MapEntry(key: runtime, value: listing) in _queues.entries) {
      _queues.lastKnown[_storedIdForRuntime(runtime) ?? runtime] = listing.turns;
    }
    while (_queues.lastKnown.length > _kMaxHermesQueueListings) {
      _queues.lastKnown.remove(_queues.lastKnown.keys.first);
    }
    _queues
      ..clear()
      ..places.clear();
    // A socket that never opened (the gateway is down) changes nothing: a
    // read again would only fail again. The next socket that opens says so.
    if (_queueReadySocket != _rpc.socketGeneration) return;
    _queueReadySocket = null;
    _queueChats().forEach(_queueChanges.add);
  }

  /// A new socket is ready: a chat whose queue could not be read before
  /// (no gateway then) is read on it.
  void _announceQueuesOnConnect() {
    _queueReadySocket = _rpc.socketGeneration;
    _queues.starts ??= _rpc.events.listen(_turnBegan);
    _queueChats().forEach(_queueChanges.add);
  }

  Set<String> _queueChats() => {
    for (final runtime in _queues.keys) _storedIdForRuntime(runtime) ?? runtime,
    for (final binding in _bindings.values) binding.storedId,
    ..._queueReads,
  };

  static bool _sameTurns(List<HermesQueuedTurn> a, List<HermesQueuedTurn> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// What the gateway says of a turn that is no longer queued: it started
  /// (or was handed to the running turn), or it is out of the queue.
  Future<HermesQueueOutcome> _notQueuedAs(
    HermesSessionBinding binding,
    String turnId,
  ) async {
    try {
      final receipt = await _rpc.request<Object?>(
        'prompt.receipt',
        params: {
          'session_id': binding.runtimeId,
          'admission_id': turnId,
          ..._sessionScope(binding.storedId),
        },
      );
      if (receipt is! Map) return HermesQueueOutcome.unknown;
      return switch ((receipt['status'], receipt['outcome'])) {
        ('started' || 'unknown', _) => HermesQueueOutcome.started,
        ('queued', _) => HermesQueueOutcome.unknown,
        _ => HermesQueueOutcome.gone,
      };
    } on HermesDesktopRpcException catch (error) {
      if (error.reason == 'not_found') return HermesQueueOutcome.gone;
      return HermesQueueOutcome.unknown;
    }
  }

  /// What `prompt.cancel`'s receipt says was done: taken out while queued,
  /// stopped once started, or nothing (it had already finished).
  static HermesQueueOutcome _removalOf(Object? receipt) {
    if (receipt is! Map) return HermesQueueOutcome.unknown;
    return switch ((receipt['status'], receipt['outcome'])) {
      ('terminal', 'cancelled') => HermesQueueOutcome.done,
      // `prompt.cancel` stops a turn that started, in the same call.
      ('terminal', 'interrupted') ||
      ('started', _) => HermesQueueOutcome.started,
      ('terminal', _) => HermesQueueOutcome.gone,
      _ => HermesQueueOutcome.unknown,
    };
  }
}

/// A Hermes chat's queue on a Desktop Gateway: the turns waiting behind
/// the running one, as the gateway lists them, and their edits and
/// removals. Only a session authority (the canonical wire) lists a queue;
/// on an older gateway [queuedTurnsFor] stays null and [readQueue] answers
/// null, and nothing is kept in its place.
extension HermesDesktopQueue on HermesDesktopApiService {
  /// [storedId]'s queued turns as the gateway last listed them, also while it is out of
  /// reach, and those on their way there, without those being taken out
  /// ([removeQueuedTurn]); null when it never did. Read it with [readQueue] unless
  /// [queueIsListed].
  List<HermesQueuedTurn>? queuedTurnsFor(String storedId) {
    final queue = _queueOf(storedId);
    final turns = _listingFor(storedId)?.turns ?? _queues.lastKnown[queue];
    final sent = _queues.sent[queue];
    final leaving = _queues.leaving;
    if (turns == null || sent == null && leaving.isEmpty) return turns;
    return List.unmodifiable(
      [...turns, for (final sent in sent ?? const <_HermesSentTurn>[]) sent.turn].where(
        (turn) => !leaving.contains(turn.id) && !leaving.contains(turn.submissionId),
      ),
    );
  }

  /// Whether the socket in use told [storedId]'s queue, and tells its changes.
  bool queueIsListed(String storedId) => _listingFor(storedId) != null;

  /// The turn that session [storedId] runs, as its gateway last listed it: its id, and
  /// the words of its question where that is one that is shown.
  HermesQueuedTurn? runningTurnFor(String storedId) =>
      _listingFor(storedId)?.running;

  _HermesQueueListing? _listingFor(String storedId) {
    final runtime = _bindings[storedId]?.runtimeId;
    final listing = runtime == null ? null : _queues[runtime];
    return _rpc.isReady && listing?.socket == _rpc.socketGeneration
        ? listing
        : null;
  }

  /// Ids of chats (stored or runtime) whose queue changed, or must be read
  /// again ([isSameChat] matches them).
  Stream<String> get queueChanges => _queueChanges.stream;

  /// The turns that begin and are followed by no run here yet ([followTurn]).
  /// Where nobody follows one, its chat is read again once it is over.
  Stream<HermesStartedTurn> get startedTurns => _queues.started.stream;

  /// The answer to [started], from its first event on, as a turn sent from here
  /// has it.
  Future<HermesResponseStream> followTurn(
    HermesStartedTurn started, {
    CancelToken? cancelToken,
  }) => _runtimeStreamDesktopResponse(
    HermesChatInput.text(started.turn.text),
    sessionId: started.storedId,
    options: const HermesDesktopSessionOptions(),
    cancelToken: cancelToken,
    follows: started,
  );

  /// Stops [started] at Hermes, followed or not, and says whether that did.
  Future<bool> stopTurn(HermesStartedTurn started) async {
    try {
      await _canonicalInterrupt(
        await _resume(started.storedId),
        admissionId: started.turn.id,
      );
      return true;
    } catch (error) {
      DebugLogger.warning(
        'started-turn-not-stopped',
        scope: 'hermes/queue',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
  }

  /// Reads [storedId]'s queue from the gateway, attaching the chat on this
  /// socket so later changes come as events. Null when the gateway lists
  /// no queues.
  Future<List<HermesQueuedTurn>?> readQueue(String storedId) async {
    _queueReads.remove(storedId);
    if (_queueReads.length >= _kMaxHermesQueueListings) {
      _queueReads.remove(_queueReads.first);
    }
    _queueReads.add(storedId);
    try {
      await _resumeSnapshot(storedId, refresh: true);
    } catch (error) {
      // Any other error says nothing of what waits there.
      if (isHermesDesktopSessionNotFound(error)) {
        _queues.lastKnown.remove(_queueOf(storedId));
      }
      rethrow;
    }
    if (!_canonical) {
      _queues.lastKnown.remove(_queueOf(storedId));
      return null;
    }
    return queuedTurnsFor(storedId) ?? const <HermesQueuedTurn>[];
  }

  /// New words for [storedId]'s queued turn [turnId]
  /// (`prompt.replace_queued`): the gateway takes the old turn out and
  /// queues [text] last, under a new id, in one write.
  ///
  /// [submissionId] names the edit: pass the one an earlier try answered
  /// with when its outcome was [HermesQueueOutcome.unknown], and the
  /// gateway answers with the edit it already made rather than making
  /// another. A try whose answer is lost is sent once more under it.
  ///
  /// Where the gateway is in reach, [queuedTurnsFor] has it so at once, as a message on
  /// its way, and as it was again where the gateway refused it or never said.
  Future<HermesQueueEditResult> editQueuedTurn(
    String storedId,
    String turnId,
    String text, {
    String? submissionId,
  }) async {
    final id = submissionId ?? const Uuid().v4();
    final sent = _HermesSentTurn(id, text, editOf: turnId)..isOut = true;
    // Deleted before, where nobody knew whether it was made.
    _queues.leaving.remove(id);
    final queue = _queueOf(storedId);
    final shows = queueIsListed(storedId);
    if (shows) {
      // An earlier try can have made it.
      if (!_listingFor(storedId)!.turns.any((turn) => turn.submissionId == id)) {
        (_queues.sent[queue] ??= []).add(sent);
      }
      _queues.leaves(turnId);
      _queueChanges.add(queue);
    }
    // Deleted meanwhile: what becomes of it is that one's to tell.
    HermesQueueEditResult? dropped() => _queues.leaving.contains(id)
        ? (outcome: HermesQueueOutcome.done, submissionId: id)
        : null;
    HermesQueueOutcome? outcome;
    String? admitted;
    try {
      final result = await _fromHere(
        storedId,
        id,
        () => _editQueued(storedId, turnId, text, id, (id) => admitted = id),
        (result) => const {
          HermesQueueOutcome.done,
          HermesQueueOutcome.unknown,
        }.contains(result.outcome),
      );
      outcome = result.outcome;
      return dropped() ?? result;
    } on Object {
      if (dropped() case final result?) return result;
      rethrow;
    } finally {
      final done = outcome == HermesQueueOutcome.done;
      sent.admitted.complete((
        known: done
            ? admitted != null
            : outcome != null && outcome != HermesQueueOutcome.unknown,
        id: admitted,
      ));
      if (shows && !done) {
        _forgetSent(queue, (turn) => identical(turn, sent));
        if (outcome != HermesQueueOutcome.started &&
            outcome != HermesQueueOutcome.gone &&
            !_queues.leaving.contains(id)) {
          _queues.leaving.remove(turnId);
        }
        if (!_queueChanges.isClosed) _queueChanges.add(queue);
      }
    }
  }

  Future<HermesQueueEditResult> _editQueued(
    String storedId,
    String turnId,
    String text,
    String id,
    void Function(String? id) admitted,
  ) async {
    var binding = await _resume(storedId);
    if (!_canonical) {
      return (outcome: HermesQueueOutcome.unsupported, submissionId: id);
    }
    for (var attempt = 0; ; attempt++) {
      try {
        final answer = await _rpc.request<Object?>(
          'prompt.replace_queued',
          params: {
            'session_id': binding.runtimeId,
            'admission_id': turnId,
            'submission_id': id,
            'text': text,
            ..._sessionScope(binding.storedId),
          },
        );
        if (answer is Map) {
          admitted(validateHermesOpaqueIdentifier(answer['admission_id']));
        }
        return (outcome: HermesQueueOutcome.done, submissionId: id);
      } on HermesDesktopRpcException catch (error) {
        if (error.deliveryAmbiguous) {
          if (attempt > 0) {
            return (outcome: HermesQueueOutcome.unknown, submissionId: id);
          }
          try {
            binding = await _resume(storedId, refresh: true);
          } on Object {
            return (outcome: HermesQueueOutcome.unknown, submissionId: id);
          }
          continue;
        }
        final outcome = switch (error.reason) {
          'not_found' => HermesQueueOutcome.gone,
          'unsupported_control' => HermesQueueOutcome.unsupported,
          'admission_started' => await _notQueuedAs(binding, turnId),
          _ => null,
        };
        if (outcome == null) rethrow;
        return (outcome: outcome, submissionId: id);
      }
    }
  }

  /// Takes [storedId]'s queued turn [turnId] out of the queue
  /// (`prompt.cancel`). The gateway stops it instead if it started
  /// meanwhile ([HermesQueueOutcome.started]). A try whose answer is lost
  /// is sent once more: the gateway answers a turn it already took out
  /// with the same receipt.
  ///
  /// Where the gateway is in reach, it is out of [queuedTurnsFor] at once, and there
  /// again, if it is listed still, where the gateway refused it or never said.
  Future<HermesQueueOutcome> removeQueuedTurn(
    String storedId,
    String turnId,
  ) async {
    if (_takeBack(storedId, turnId)) return HermesQueueOutcome.done;
    final sent = _sentAs(storedId, turnId);
    if (!queueIsListed(storedId)) return _removeAtGateway(storedId, turnId, sent);
    _queues.leaves(turnId);
    _queueChanges.add(_queueOf(storedId));
    var out = false;
    try {
      final outcome = await _removeAtGateway(storedId, turnId, sent);
      out = const {
        HermesQueueOutcome.done,
        HermesQueueOutcome.started,
        HermesQueueOutcome.gone,
      }.contains(outcome);
      return outcome;
    } finally {
      if (!out) {
        _queues.leaving
          ..remove(turnId)
          ..remove(sent?.editOf);
        if (!_queueChanges.isClosed) _queueChanges.add(_queueOf(storedId));
      }
    }
  }

  Future<HermesQueueOutcome> _removeAtGateway(
    String storedId,
    String turnId,
    _HermesSentTurn? sent,
  ) async {
    if (sent != null) {
      final (:known, :id) = await _wentAs(storedId, sent);
      if (!known) return HermesQueueOutcome.unknown;
      if (id == null) return HermesQueueOutcome.gone;
      turnId = id;
    }
    var binding = await _resume(storedId);
    if (!_canonical) return HermesQueueOutcome.unsupported;
    for (var attempt = 0; ; attempt++) {
      try {
        return _HermesDesktopQueueEvents._removalOf(
          await _rpc.request<Object?>(
            'prompt.cancel',
            params: {
              'session_id': binding.runtimeId,
              'admission_id': turnId,
              ..._sessionScope(binding.storedId),
            },
          ),
        );
      } on HermesDesktopRpcException catch (error) {
        if (error.reason == 'not_found') return HermesQueueOutcome.gone;
        if (!error.deliveryAmbiguous) rethrow;
        if (attempt > 0) return HermesQueueOutcome.unknown;
        try {
          binding = await _resume(storedId, refresh: true);
        } on Object {
          return HermesQueueOutcome.unknown;
        }
      }
    }
  }
}
