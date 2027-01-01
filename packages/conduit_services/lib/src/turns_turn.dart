part of 'turns_service.dart';

/// One answer being streamed.
final class _Turn {
  _Turn({
    required this.streamId,
    required this.chatId,
    required this.messageId,
    required this.model,
    required this.userMessageId,
    required this.clientOwned,
    this.transport,
  });

  final int streamId;

  /// Not final: a chat's `local:` id can be replaced by the server's while
  /// the answer streams.
  String chatId;
  final String messageId;
  final String model;
  final String? userMessageId;

  /// Whether this process talks to the provider itself (direct, Hermes), so
  /// the send that started the turn lasts as long as the answer.
  final bool clientOwned;

  /// Its answer's transport, which says which backend writes it; null for
  /// an Open WebUI answer followed from the queued-answer outbox.
  final Object? transport;

  /// Another device asked for it ([_AnswersElsewhere]).
  bool elsewhere = false;
  bool get runsElsewhere => elsewhere && !finished;

  /// The send that started this turn; null for one followed from the
  /// queued-answer outbox. [session.pending] may already be the next send.
  _PendingTurn? pending;

  /// Completes once the turn has finished (stopped, failed or done): what
  /// it put to the windows goes with it.
  final Completer<void> ended = Completer<void>();

  String text = '';
  bool dirty = false;

  /// What the core had written of it as last read, and that as [text] shows
  /// it.
  String? written, live;

  /// The answer's metadata, which holds what a Hermes agent thought, and that
  /// part of it as [live] has it.
  Map<String, dynamic>? metadata;
  Object? liveThoughts;

  /// [messageBlockInputsHash] of the answer as last seen.
  int? blockInputs;

  /// The follow-up questions that came after the turn, as the windows were told.
  List<String> lateFollowUps = const <String>[];

  /// The blocks need publishing though the text may not have changed.
  bool blocksDirty = false;

  /// Whether a background block parse is currently running for this turn.
  bool blocksInFlight = false;

  /// Whether another snapshot arrived while [blocksInFlight] was true.
  bool blocksReschedule = false;

  /// Invalidates in-flight intermediate parses when superseded or finished.
  int blocksEpoch = 0;

  /// Whether at least one parse has populated [lastBlocks] and [lastArtifacts].
  bool hasParsedBlocks = false;

  /// The text and block-input hash that [lastBlocks] were built for.
  String? parsedText;
  int? parsedBlockInputs;

  /// Closed prefix checkpoint from the background worker, reused on finish.
  StreamingContentPrefix? closedPrefix;

  /// The blocks last built, for a frame where the answer is gone from the
  /// transcript or a catch-up snapshot.
  List<MessageBlockDto> lastBlocks = const <MessageBlockDto>[];
  List<ArtifactDto> lastArtifacts = const <ArtifactDto>[];

  /// [TurnsService._citations].
  ConversationCitations? citations;
  bool announced = false;
  bool finished = false;
  bool stopped = false;

  /// The task of its own answer that was stopped by itself, the others
  /// running on. The answer goes on under another once its tool is approved.
  String? stoppedTask;

  /// What the windows were told last of its own answer's end, with the turn
  /// or before it ([_TurnColumns]). Never what decides that it is over.
  _Told? told;

  /// Its own answer's end is told: no more of its words are sent.
  bool get quiet => finished || told != null;

  /// Its answers, the comparison's others included.
  Iterable<String> get answers => <String>[messageId, ...companions.keys];

  /// Those of [answers] seen not streaming since the turn finished: one
  /// streaming after that is written again, a turn of its own.
  final Set<String> settled = <String>{};

  /// An account change closed its chat: it ends as session expired once its
  /// run has stored the words that came ([TurnsService._closeAfterStop]),
  /// never as completed by the answer it stores meanwhile.
  bool expiring = false;
  Timer? ticker;

  /// A comparison's other answers, by id.
  final Map<String, _Companion> companions = <String, _Companion>{};
}

/// A merge (Merge Responses) running in a chat.
final class _Merge {
  _Merge({
    required this.chatId,
    required this.messageId,
    required this.targetId,
  });

  final String chatId;
  final String messageId;
  final String targetId;
  String text = '';
  bool published = false;
  Timer? ticker;
}

/// How a turn ended, kept for a window that subscribes afterwards.
final class _Ended {
  _Ended({required TurnBlocks blocks, this.completed, this.failed})
    : blocks = blocks.copyWith(tasks: null),
      hadTasks = blocks.tasks != null,
      held = const <TurnFinished>[];

  /// A turn whose question the server holds ([TurnsService._endHeld]): its
  /// answers are gone, so a window is told only that each ended held.
  _Ended.held(this.held)
    : blocks = null,
      hadTasks = false,
      completed = null,
      failed = null;

  /// Without the chat's task list, which is read as a window is told
  /// ([_TurnColumns._blocksOf]).
  final TurnBlocks? blocks;

  /// Whether the chat had a task list then.
  final bool hadTasks;
  final TurnCompleted? completed;
  final TurnFailed? failed;
  final List<TurnFinished> held;
}
