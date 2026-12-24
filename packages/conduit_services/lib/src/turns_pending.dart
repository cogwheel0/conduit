part of 'turns_service.dart';

final class _PendingTurn {
  _PendingTurn({
    required this.model,
    required this.userMessageId,
    required this.baseline,
    this.compare = false,
  });

  final String model;
  String? userMessageId;

  /// The answer's id, once the core's send has made its placeholder.
  String? assistantMessageId;

  /// The core's send's placeholder, once made.
  ChatSendPlaceholderHandle? handle;

  /// The answers in the transcript before this turn, as they were; the turn
  /// is the answer that starts streaming, or that changed, since.
  final Map<String, ChatMessage> baseline;

  Future<void>? sending;
  bool sendSettled = false;
  Object? sendError;
  final Completer<_Turn> started = Completer<_Turn>();

  /// Dropped by a Stop or an address change before it started
  /// ([TurnsService._dropSend]): a send still waiting to go does not.
  bool get dropped => drop.isCompleted;
  final Completer<void> drop = Completer<void>();

  /// Continue Response: a Stop while it prepares drops it, as one whose
  /// answer comes through the address is, so its request never goes out.
  bool continues = false;

  /// A batch of queued messages the core has committed: the outbox owns
  /// its turn, which starts now rather than once the request has gone out.
  /// No window is waiting on it, and its chat has its server id; the
  /// windows show the chat answering from here on, as the phone does once
  /// the batch's answer appears, instead of offering Send.
  bool committed = false;

  /// An edit, whose words are its window's until the chat has taken it
  /// ([taken]): its turn starts then, not once its answer shows.
  bool startsOnceTaken = false;
  bool taken = false;

  /// A comparison's answers, as they showed before its turn started.
  final Set<String> columns = <String>{};

  /// A Compare Models turn: its other answers are the turn's companions.
  final bool compare;
}

/// Another column's answer of a Compare Models turn, streamed beside the
/// turn's own.
final class _Companion {
  _Companion({required this.streamId});

  final int streamId;
  String text = '';
  bool dirty = false;
  int? blockInputs;
  bool blocksDirty = false;
  bool blocksInFlight = false;
  bool blocksReschedule = false;
  int blocksEpoch = 0;
  bool hasParsedBlocks = false;
  String? parsedText;
  int? parsedBlockInputs;
  bool parsedFinished = false;
  StreamingContentPrefix? closedPrefix;
  List<MessageBlockDto> lastBlocks = const <MessageBlockDto>[];
  List<ArtifactDto> lastArtifacts = const <ArtifactDto>[];
  bool finished = false;

  /// How it ended, once [finished], for a window that subscribes while the
  /// turn runs on.
  _Ended? end;
}

extension _FailedSend on TurnsService {
  /// What a send that failed with [error] tells the window.
  String _describe(Object error) => switch (error) {
    ChatCompletionHttpException() => chatErrorContentForException(error),
    _ when tailscaleAlwaysRefusalMessage(error) != null =>
      tailscaleAlwaysRefusalMessage(error)!,
    LibreChatApiException() => libreChatRefusalText(error),
    RpcError(:final debugMessage?) => debugMessage,
    StateError(:final message) => message,
    _ => '$error',
  };
}

/// Save Chat for an account that may only have temporary chats: its server
/// would refuse the chat ([temporaryChatEnforcedProvider]).
const _keptTemporary = RpcError(
  code: ConduitErrorCodes.unsupported,
  args: <String, String>{'reason': 'temporaryChatsOnly'},
  debugMessage: 'the account may only have temporary chats',
);
