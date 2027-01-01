import 'dart:async';

import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/features/tether/tether_relay_failure.dart';
import 'package:conduit_core/models/chat_message.dart';

/// The transport mode chosen by the server for a chat completion request.
enum ChatCompletionTransport { httpStream, taskSocket, jsonCompletion }

/// A completion request Open WebUI refused with an HTTP error status.
final class ChatCompletionHttpException implements Exception {
  const ChatCompletionHttpException(
    this.statusCode,
    this.detail, {
    this.viaTether = false,
    this.failure,
    this.words,
  });

  final int statusCode;
  final String detail;

  /// [detail] as it may be stored and shown: without what the app sent.
  final String? words;

  /// Why, read from the whole answer for the server that gave it.
  final AnswerFailure? failure;

  /// Whether the request went to a model one of the user's devices offers,
  /// as it recorded when it was sent.
  final bool viaTether;

  /// The failed relay to one of the user's devices this refusal reports, or
  /// null for any other refusal. The answer keeps it with its error.
  TetherRelayFailure? get relay =>
      tetherRelayFailureOf(detail, viaTether: viaTether);

  /// Whether the refusal could mean the session ended. Open WebUI refuses an
  /// ended session with 401 or 403, but also passes a model provider's own
  /// 401 or 403 through, so only the session endpoint can tell them apart.
  bool get mayRejectSession => statusCode == 401 || statusCode == 403;

  /// Whether a later attempt may well be answered: a timeout, a rate limit,
  /// or a gateway in front of the server that could not reach it. A queued
  /// completion is sent again for these rather than settled as refused.
  ///
  /// Not a failed relay to one of the user's devices, whose statuses look
  /// the same: the turn may have run there.
  bool get mayPassLater =>
      httpsOnly ||
      (statusCode == 408 ||
              statusCode == 429 ||
              statusCode == 502 ||
              statusCode == 503 ||
              statusCode == 504) &&
          relay == null;

  /// Whether the server took no request at the address it is saved with, and
  /// will at its https one.
  bool get httpsOnly => failure?.known == AnswerErrorCode.httpsOnly;

  @override
  String toString() => 'Chat completion failed ($statusCode): $detail';
}

/// One answer a single completion request asks the server to generate: the
/// model, the assistant message that will hold it, and the column (`modelIdx`)
/// it occupies. Equal model ids in different columns are different answers.
final class ChatCompletionTarget {
  const ChatCompletionTarget({
    required this.modelId,
    required this.messageId,
    required this.modelIdx,
  });

  final String modelId;
  final String messageId;
  final int modelIdx;

  /// The `message_ids` entry Open WebUI's backend reads.
  Map<String, dynamic> toJson() => <String, dynamic>{
    'model_id': modelId,
    'message_id': messageId,
    'modelIdx': modelIdx,
  };
}

/// A typed session describing how the server resolved a chat completion
/// request.
///
/// Constructed by [ApiService.sendMessageSession] after inspecting the real
/// HTTP response. The orchestrator layer uses this to bind the correct
/// streaming transport.
final class ChatCompletionSession {
  const ChatCompletionSession._({
    required this.transport,
    required this.messageId,
    this.sessionId,
    this.conversationId,
    this.taskId,
    this.taskIds = const <String>[],
    this.byteStream,
    this.jsonPayload,
    this.abort,
    this.refusal,
    this.unconnected = false,
  });

  /// Direct HTTP streamed completion.
  factory ChatCompletionSession.httpStream({
    required String messageId,
    String? sessionId,
    String? conversationId,
    required Stream<List<int>> byteStream,
    required Future<void> Function() abort,
    ChatMessageError? refusal,
  }) => ChatCompletionSession._(
    transport: ChatCompletionTransport.httpStream,
    messageId: messageId,
    sessionId: sessionId,
    conversationId: conversationId,
    byteStream: byteStream,
    abort: abort,
    refusal: refusal,
  );

  /// Task/socket-based completion where content arrives via WebSocket events.
  factory ChatCompletionSession.taskSocket({
    required String messageId,
    String? sessionId,
    String? conversationId,
    required String taskId,

    /// Every task the server created for this one request, in the order of the
    /// request's `message_ids`. Defaults to just [taskId].
    List<String>? taskIds,
    Future<void> Function()? abort,
    bool unconnected = false,
  }) => ChatCompletionSession._(
    transport: ChatCompletionTransport.taskSocket,
    messageId: messageId,
    sessionId: sessionId,
    conversationId: conversationId,
    taskId: taskId,
    taskIds: List<String>.unmodifiable(taskIds ?? <String>[taskId]),
    abort: abort,
    unconnected: unconnected,
  );

  /// Socket-only resume of an in-flight chat that is still generating on the
  /// server (mirrors Open WebUI reopening a streaming chat).
  ///
  /// A named, intent-revealing alias for the socket-only [taskSocket] shape:
  /// [byteStream] is `null` (no HTTP body to forward — the existing taskSocket
  /// dispatch closes the HTTP side immediately and waits for the socket `done`)
  /// and [abort] is `null` (resume does not own an HTTP request to cancel;
  /// cancellation goes through the task registry via `taskId`).
  ///
  /// [sessionId] is intentionally `null` so the streaming helper's session
  /// matching stays permissive and binds the server's (possibly foreign)
  /// `message_id` to the local [messageId] on the first `chat:completion`.
  factory ChatCompletionSession.resumeSocket({
    required String messageId,
    String? conversationId,
    String? taskId,
  }) => ChatCompletionSession._(
    transport: ChatCompletionTransport.taskSocket,
    messageId: messageId,
    // Always null: resume must keep session matching permissive so a foreign
    // server-assigned message_id can still bind. No caller may override it.
    sessionId: null,
    conversationId: conversationId,
    taskId: taskId,
    taskIds: taskId == null ? const <String>[] : <String>[taskId],
  );

  /// Direct JSON completion (non-streamed).
  factory ChatCompletionSession.jsonCompletion({
    required String messageId,
    String? sessionId,
    String? conversationId,
    required Map<String, dynamic> jsonPayload,
  }) => ChatCompletionSession._(
    transport: ChatCompletionTransport.jsonCompletion,
    messageId: messageId,
    sessionId: sessionId,
    conversationId: conversationId,
    jsonPayload: jsonPayload,
  );

  /// Which transport mode the server chose.
  final ChatCompletionTransport transport;

  /// Whether no socket was connected as the request went out: [sessionId] is
  /// then the app's own, and the reply is read as the server stores it until a
  /// socket connects.
  final bool unconnected;

  /// What the server refused the request with, whose saved answer this session
  /// reads instead: an error saved with it often has the words alone.
  final ChatMessageError? refusal;

  /// The assistant message ID for this completion.
  final String messageId;

  /// The socket session ID used for this request, the app's own when
  /// [unconnected], or `null` when the socket was not connected at request
  /// time (httpStream fallback).
  final String? sessionId;

  /// The conversation (chat) ID, if available.
  final String? conversationId;

  /// Task ID returned by the server for task/socket mode. For a multi-answer
  /// request this is the first of [taskIds].
  final String? taskId;

  /// Every task ID the server returned, in request order. One per answer of a
  /// multi-model request; empty outside task/socket mode.
  final List<String> taskIds;

  /// The raw byte stream for direct HTTP streaming.
  final Stream<List<int>>? byteStream;

  /// The parsed JSON payload for direct JSON completions.
  final Map<String, dynamic>? jsonPayload;

  /// Abort handle to cancel the active HTTP request.
  final Future<void> Function()? abort;
}

/// The server kept the message instead of answering it: Open WebUI 0.13.4
/// answers `{queued: true}`, with no task, to a message sent while a reply in
/// its chat is still running, and answers it under new ids once that reply
/// ends. No answer comes for this request, and it must not be sent again.
final class ChatCompletionHeld implements Exception {
  const ChatCompletionHeld();

  @override
  String toString() =>
      'The server holds this message until its chat\'s '
      'running reply ends';
}

/// Continue Response asked of a server, or in a chat, that does not store
/// the answer it would append to: an Open WebUI older than 0.9 (which takes
/// only the older request shape), or an answer with no id. Nothing was sent.
final class ContinueAnswerUnsupported implements Exception {
  const ContinueAnswerUnsupported();

  @override
  String toString() => 'This server cannot continue a stored answer';
}

/// Continue Response with no live connection to the server: Open WebUI
/// streams a continuation to the socket session that asked for it. Nothing
/// was sent.
final class ContinueAnswerNeedsConnection implements Exception {
  const ContinueAnswerNeedsConnection({this.httpsOnly = false});

  /// As [TemporaryChatNeedsConnectionException.httpsOnly].
  final bool httpsOnly;

  @override
  String toString() => 'Continuing an answer needs a live connection';
}

/// Continue Response stopped while it prepared: its request never went out
/// and the answer is as it was.
final class ContinueAnswerStopped implements Exception {
  const ContinueAnswerStopped();

  @override
  String toString() => 'The continuation was stopped before it was sent';
}

/// Stored as the error of a regeneration the server held
/// ([ChatCompletionHeld]) whose question already has an answer: Open WebUI
/// 0.13.4 answers a held message only while nothing answers it, so it never
/// would. The app shows it in the user's language.
const String kReplyStillRunningMessage =
    'A reply is still running. Stop it, then try again.';

/// Whether a stored reply error is [kReplyStillRunningMessage].
bool isReplyStillRunningError(String? message) =>
    message?.trim() == kReplyStillRunningMessage;

/// The error of a message a send refused while it prepared it, before
/// anything went to a server: the question stays in the chat for Try Again.
/// The apps show it in the user's language.
const String kMessageNotSentMessage = "Your message wasn't sent. Try again.";

/// Whether a stored reply error is [kMessageNotSentMessage].
bool isMessageNotSentError(String? message) =>
    message?.trim() == kMessageNotSentMessage;

/// The error of a turn that needs the account's Open WebUI settings, for a
/// tool server or terminal of its own picked there, and could not read them:
/// no answer was asked for. In a saved chat the message itself is on the
/// server by then. The apps show it in the user's language.
const String kSettingsUnreadMessage =
    "Couldn't read your settings on the server, so no answer was requested. "
    'Try again.';

/// Whether a stored reply error is [kSettingsUnreadMessage].
bool isSettingsUnreadError(String? message) =>
    message?.trim() == kSettingsUnreadMessage;

/// The error of a reply its server's Always Tailscale routing refused while
/// inbuilt Tailscale was not connected: nothing went to the server. The apps
/// show it in the user's language.
const String kTailscaleNotConnectedMessage =
    "This server is set to always use Tailscale, and Tailscale isn't "
    'connected.';

/// [kTailscaleNotConnectedMessage] for a build without the Tailscale library.
const String kTailscaleNotInBuildMessage =
    'This server is set to always use Tailscale, which isn\'t included in '
    'this build.';

/// [kTailscaleNotConnectedMessage] while Tailscale is connected and has no
/// route to the server's address.
const String kTailscaleNoRouteMessage =
    'This server is set to always use Tailscale, but Tailscale has no route '
    'to its address.';

/// The error of a reply whose server's device turned this one away on the
/// tailnet: nothing went to the server. The apps show it in the user's
/// language.
const String kTailscaleNotAllowedMessage =
    "Conduit isn't allowed to reach this server over your tailnet. Check the "
    "tailnet's access rules.";

/// The error of a reply refused because a list of saved servers could not be
/// read, so its server may be one set to Always: nothing went to it. The apps
/// show it in the user's language.
const String kSavedServersUnreadMessage =
    "Conduit can't connect because it couldn't read your list of saved "
    "servers: restart Conduit, or set this server's Tailscale routing to "
    'Direct only.';

/// What a reply says when [error] was a request refused because its server
/// is set to Always use Tailscale and Tailscale can't reach it, or because
/// the saved servers could not be read: null for anything else, a tailnet
/// address set to Automatic or a refusal that may still go through included,
/// which keep the usual connection wording.
String? tailscaleAlwaysRefusalMessage(Object? error) => whenAlwaysRefused(
  error,
  notConnected: kTailscaleNotConnectedMessage,
  notInBuild: kTailscaleNotInBuildMessage,
  noRoute: kTailscaleNoRouteMessage,
  notAllowed: kTailscaleNotAllowedMessage,
  listUnread: kSavedServersUnreadMessage,
);

/// Whether a stored reply error is [kTailscaleNotConnectedMessage].
bool isTailscaleNotConnectedError(String? message) =>
    message?.trim() == kTailscaleNotConnectedMessage;

/// Whether a stored reply error is [kTailscaleNotInBuildMessage].
bool isTailscaleNotInBuildError(String? message) =>
    message?.trim() == kTailscaleNotInBuildMessage;

/// Whether a stored reply error is [kTailscaleNoRouteMessage].
bool isTailscaleNoRouteError(String? message) =>
    message?.trim() == kTailscaleNoRouteMessage;

/// Whether a stored reply error is [kTailscaleNotAllowedMessage].
bool isTailscaleNotAllowedError(String? message) =>
    message?.trim() == kTailscaleNotAllowedMessage;

/// Whether a stored reply error is [kSavedServersUnreadMessage].
bool isSavedServersUnreadError(String? message) =>
    message?.trim() == kSavedServersUnreadMessage;

/// Whether a stored error is one [tailscaleAlwaysRefusalMessage] writes.
bool isTailscaleAlwaysRefusal(String? message) =>
    isTailscaleNotConnectedError(message) ||
    isTailscaleNotInBuildError(message) ||
    isTailscaleNoRouteError(message) ||
    isTailscaleNotAllowedError(message) ||
    isSavedServersUnreadError(message);

/// Ends the byte stream of a held completion whose saved reply was still not
/// finished when Conduit stopped waiting for it: the server may still be
/// writing it. The turn shows [kHeldReplyUnresolvedMessage] instead of closing
/// as an empty answer, and is not sent again.
final class HeldReplyUnresolved implements Exception {
  const HeldReplyUnresolved();

  @override
  String toString() => kHeldReplyUnresolvedMessage;
}

/// Ends the byte stream of a held completion whose wait for its saved reply
/// was cut off because its client was closed (the host shutting down). The
/// reply may still finish on the server; the turn stays queued for a later
/// read of it, not settled as failed.
final class HeldReplyAbandoned implements Exception {
  const HeldReplyAbandoned();

  @override
  String toString() =>
      'The wait for a held reply ended because its client was closed.';
}

/// Stored as the reply's error for [HeldReplyUnresolved]; the app shows it in
/// the user's language.
const String kHeldReplyUnresolvedMessage =
    'The server is still working on this reply. Open this chat again later '
    'to see it.';

/// Whether a stored reply error is [kHeldReplyUnresolvedMessage].
bool isHeldReplyUnresolvedError(String? message) =>
    message?.trim() == kHeldReplyUnresolvedMessage;
