import 'package:meta/meta.dart';

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:conduit_core/conduit_core.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;

import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/features/integrations/personal_tool_admissions.dart';
import 'package:conduit_core/features/integrations/personal_tool_execution.dart';
import 'package:conduit_core/models/backend_config.dart'
    show codeRunsInBrowserMessage;
import 'package:conduit_core/models/chat_handoff.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/socket_health.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../network/conduit_user_agent.dart';
import 'connectivity_service.dart';
import 'server_tls_http_client_factory.dart';
import 'socket_tls_override.dart';

part 'socket_service_buffers.dart';
part 'socket_service_forms.dart';
part 'socket_service_reconnect.dart';

typedef SocketChatEventHandler = void Function(
  Map<String, dynamic> event,
  void Function(dynamic response)? ack,
);

typedef SocketChannelEventHandler = void Function(
  Map<String, dynamic> event,
  void Function(dynamic response)? ack,
);

/// Receives an `events:app` payload: an app reply that only the signed-in
/// user may see (Open WebUI 0.12.1).
typedef SocketAppEventHandler = void Function(Map<String, dynamic> event);

enum SocketReplayGapReason {
  eventLimit,
  byteLimit,
  eventTooLarge,
  expired,
  scopeEvicted,
}

typedef SocketReplayGapCallback = void Function(SocketReplayGapReason reason);

/// Performs one `execute:tool` call, given the event data plus the `chat_id`
/// it arrived with, and returns the reply to acknowledge it with.
///
/// [admitted] is what the chat request this call belongs to handed to the
/// server, and [isActive] turns false once the call timed out or its connection
/// ended; the handler must not start a request for a call that is no longer
/// active.
typedef SocketToolExecutionHandler = Future<Object?> Function(
  Map<String, dynamic> call, {
  required List<PersonalToolAdmission> admitted,
  required bool Function() isActive,
});

/// Decides a `chat:handoff` event that arrived for [chatId] and [messageId]
/// carrying [data], and returns the reply to acknowledge it with.
typedef SocketChatHandoffHandler = Future<Map<String, dynamic>> Function({
  required String? chatId,
  required String? messageId,
  required Object? data,
});

typedef SocketFactory = io.Socket Function(
  String base,
  io.OptionBuilder builder,
  ServerConfig serverConfig,
);

class SocketService {
  final ServerConfig serverConfig;
  final bool websocketOnly;
  final bool allowWebsocketUpgrade;

  /// Whether the server serves Engine.IO long-polling. Open WebUI with its
  /// WebSocket support on, its default, serves a WebSocket alone and answers
  /// every polling handshake 400, so there a connection never falls back to
  /// polling.
  ///
  /// The server's config can arrive after the service is made (a first
  /// sign-in has none stored). The connection that is up is kept; the answer
  /// applies from the next attempt, and a polling fallback that is running
  /// goes back to a WebSocket.
  bool get allowPolling => _allowPolling;
  bool _allowPolling;
  set allowPolling(bool value) {
    if (_allowPolling == value) return;
    _allowPolling = value;
    if (value || !_forcePollingFallback) return;
    _forcePollingFallback = false;
    if (_mayMaintainTransport && !isConnected) {
      connectBestEffort(force: true, reason: 'server-serves-no-polling');
    }
  }
  final SocketFactory _socketFactory;
  final Duration _resumeReconnectWatchdogTimeout;
  final DateTime Function() _now;
  io.Socket? _socket;
  String? _authToken;
  Map<String, String>? _handshakeHeaders;
  bool _isConnecting = false;
  Completer<void>? _pendingForcedConnect;
  bool _disposed = false;
  bool _isAppForeground = true;
  bool _wasBackgrounded = false;
  bool _resumeReconnectInFlight = false;
  bool _signalReconnectOnConnect = false;
  bool _hasConnected = false;

  /// Whether a try has failed for good, with no other transport left to try.
  bool _hasFailed = false;
  bool _hasNetwork = true;
  int _backgroundActivityLeases = 0;
  final Set<String> _backgroundLeaseHandlerIds = <String>{};
  Timer? _heartbeatTimer;
  Timer? _resumeReconnectWatchdogTimer;
  bool _forcePollingFallback = false;

  /// Heartbeat interval matching OpenWebUI's 30-second interval.
  static const Duration _heartbeatInterval = Duration(seconds: 30);
  static const Duration _defaultResumeReconnectWatchdogTimeout = Duration(
    seconds: 30,
  );

  /// Tracks the last heartbeat round-trip latency in milliseconds.
  int _lastHeartbeatLatencyMs = -1;

  /// Timestamp of the last successful heartbeat response.
  DateTime? _lastSuccessfulHeartbeat;

  /// Count of reconnection attempts since service creation.
  int _reconnectCount = 0;

  /// Completer for event-based connection waiting.
  Completer<void>? _connectionCompleter;

  /// Stream controller for socket health updates.
  final _healthController = StreamController<SocketHealth>.broadcast();

  /// Stream that emits socket health updates.
  Stream<SocketHealth> get healthStream => _healthController.stream;

  /// Current heartbeat latency in milliseconds (-1 if unknown).
  int get lastHeartbeatLatencyMs => _lastHeartbeatLatencyMs;

  /// Last successful heartbeat timestamp.
  DateTime? get lastSuccessfulHeartbeat => _lastSuccessfulHeartbeat;

  /// Number of reconnections since service creation.
  int get reconnectCount => _reconnectCount;

  /// Current transport type ('websocket', 'polling', or 'unknown').
  String get currentTransport {
    final engine = _socket?.io.engine;
    if (engine == null) return 'unknown';
    // socket_io_client exposes transport name via engine
    try {
      final transport = engine.transport;
      if (transport != null) {
        // On native platforms polling runs inside the library's WebSocket
        // transport, which is named for that; the address says which it is.
        final requested = transport.query?['transport'];
        if (requested is String && requested.isNotEmpty) return requested;
        return transport.name ?? 'unknown';
      }
    } catch (_) {}
    return 'unknown';
  }

  /// Returns current socket health snapshot.
  SocketHealth get currentHealth => SocketHealth(
    latencyMs: _lastHeartbeatLatencyMs,
    isConnected: isConnected,
    transport: currentTransport,
    reconnectCount: _reconnectCount,
    lastHeartbeat: _lastSuccessfulHeartbeat,
    tried: _hasConnected || _hasFailed || !_hasNetwork,
  );

  final Map<String, _ChatEventRegistration> _chatEventHandlers = {};
  final Map<String, _ChannelEventRegistration> _channelEventHandlers = {};
  final Map<String, SocketAppEventHandler> _appEventHandlers = {};
  final Map<String, List<void Function(dynamic)>> _dynamicEventHandlers = {};
  int _handlerSeed = 0;

  // ---------------------------------------------------------------------------
  // Event buffering for timing races
  // ---------------------------------------------------------------------------
  // The backend may emit socket events before the streaming handler registers.
  // This buffer captures events for a specific conversation/session/message
  // scope and replays them when a matching handler is added. This is
  // especially important for early `request:chat:completion` events that may
  // target a session before the handler attaches.

  static const int maxBufferedEventsPerScope = 256;
  static const int maxBufferedBytesPerScope = 2 * 1024 * 1024;
  static const int maxBufferedEventBytes = 512 * 1024;
  static const int maxBufferedScopes = 8;
  static const int maxReplayGapTombstones = 16;
  static const Duration bufferedEventExpiry = Duration(seconds: 30);

  final Map<String, _BufferedChatEventScope> _eventBuffer = {};
  final LinkedHashSet<_BufferedChatEventScope> _bufferScopes =
      LinkedHashSet<_BufferedChatEventScope>.identity();
  final Map<String, _SocketReplayGapTombstone> _replayGapByAlias = {};
  final LinkedHashSet<_SocketReplayGapTombstone> _replayGapTombstones =
      LinkedHashSet<_SocketReplayGapTombstone>.identity();

  String _conversationBufferAlias(String conversationId) =>
      'chat:$conversationId';

  String _sessionBufferAlias(String sessionId) => 'session:$sessionId';

  String _messageBufferAlias(String messageId) => 'message:$messageId';

  /// What names one send's scope. Every chat shares the session: it names one
  /// only where neither a chat nor a message does.
  Set<String> _bufferAliases({
    String? conversationId,
    String? sessionId,
    String? messageId,
  }) {
    final own = <String>{
      if (conversationId != null && conversationId.isNotEmpty)
        _conversationBufferAlias(conversationId),
      if (messageId != null && messageId.isNotEmpty)
        _messageBufferAlias(messageId),
    };
    return own.isEmpty && sessionId != null && sessionId.isNotEmpty
        ? <String>{_sessionBufferAlias(sessionId)}
        : own;
  }

  _BufferedChatEventScope? _findBufferScope({
    String? conversationId,
    String? sessionId,
    String? messageId,
  }) {
    _expireBufferScopes();
    for (final alias in _bufferAliases(
      conversationId: conversationId,
      sessionId: sessionId,
      messageId: messageId,
    )) {
      final scope = _eventBuffer[alias];
      if (scope != null) {
        return scope;
      }
    }
    return null;
  }

  void _removeBufferScope(_BufferedChatEventScope scope) {
    _bufferScopes.remove(scope);
    for (final alias in scope.aliases) {
      if (identical(_eventBuffer[alias], scope)) {
        _eventBuffer.remove(alias);
      }
    }
  }

  void _removeBufferScopesForAliases(Set<String> aliases) {
    final scopes = <_BufferedChatEventScope>{};
    for (final alias in aliases) {
      final scope = _eventBuffer[alias];
      if (scope != null) {
        scopes.add(scope);
      }
    }
    for (final scope in scopes) {
      _removeBufferScope(scope);
      _cancelUnownedForms(scope.events);
      scope.events.clear();
      scope.estimatedBytes = 0;
    }
  }

  void _removeReplayGap(_SocketReplayGapTombstone tombstone) {
    _replayGapTombstones.remove(tombstone);
    for (final alias in tombstone.aliases) {
      if (identical(_replayGapByAlias[alias], tombstone)) {
        _replayGapByAlias.remove(alias);
      }
    }
  }

  void _removeReplayGapsForAliases(Set<String> aliases) {
    final tombstones = <_SocketReplayGapTombstone>{};
    for (final alias in aliases) {
      final tombstone = _replayGapByAlias[alias];
      if (tombstone != null) tombstones.add(tombstone);
    }
    for (final tombstone in tombstones) {
      _removeReplayGap(tombstone);
    }
  }

  _SocketReplayGapTombstone? _takeReplayGap(Set<String> aliases) {
    for (final alias in aliases) {
      final tombstone = _replayGapByAlias[alias];
      if (tombstone != null) {
        _removeReplayGap(tombstone);
        return tombstone;
      }
    }
    return null;
  }

  void _recordReplayGap(
    _BufferedChatEventScope scope,
    SocketReplayGapReason reason, {
    required int eventCount,
    required int estimatedBytes,
  }) {
    final tombstone = _SocketReplayGapTombstone(
      aliases: Set<String>.unmodifiable(scope.aliases),
      reason: reason,
    );
    _removeReplayGapsForAliases({
      for (final alias in scope.aliases)
        if (!alias.startsWith('session:')) alias,
    });
    _replayGapTombstones.add(tombstone);
    for (final alias in tombstone.aliases) {
      _replayGapByAlias[alias] = tombstone;
    }
    while (_replayGapTombstones.length > maxReplayGapTombstones) {
      _removeReplayGap(_replayGapTombstones.first);
    }
    DebugLogger.log(
      'pre-handler replay gap',
      scope: 'socket/buffer',
      data: {
        'scopeIds': scope.aliases.join(','),
        'events': eventCount,
        'estimatedBytes': estimatedBytes,
        'reason': reason.name,
      },
    );
  }

  void _dropBufferScope(
    _BufferedChatEventScope scope,
    SocketReplayGapReason reason, {
    int? eventCount,
    int? estimatedBytes,
  }) {
    final retainedEventCount = eventCount ?? scope.events.length;
    final retainedBytes = estimatedBytes ?? scope.estimatedBytes;
    _removeBufferScope(scope);
    _cancelUnownedForms(scope.events);
    scope.events.clear();
    scope.estimatedBytes = 0;
    _recordReplayGap(
      scope,
      reason,
      eventCount: retainedEventCount,
      estimatedBytes: retainedBytes,
    );
  }

  void _expireBufferScopes() {
    if (_bufferScopes.isEmpty) return;
    final now = _now();
    for (final scope in _bufferScopes.toList(growable: false)) {
      if (now.difference(scope.createdAt) >= bufferedEventExpiry) {
        _dropBufferScope(scope, SocketReplayGapReason.expired);
      }
    }
  }

  void _clearBufferedReplayState() {
    for (final scope in _bufferScopes) {
      scope.events.clear();
      scope.estimatedBytes = 0;
    }
    _bufferScopes.clear();
    _eventBuffer.clear();
    _replayGapTombstones.clear();
    _replayGapByAlias.clear();
  }

  void _dropBufferedScopesForReplayGap(SocketReplayGapReason reason) {
    for (final scope in _bufferScopes.toList(growable: false)) {
      _dropBufferScope(scope, reason);
    }
  }

  /// Start buffering events for a pending send before the streaming handler
  /// is attached.
  void startBuffering(String chatId, {String? sessionId, String? messageId}) {
    _expireBufferScopes();
    final aliases = _bufferAliases(
      conversationId: chatId,
      sessionId: sessionId,
      messageId: messageId,
    );
    if (aliases.isEmpty) return;
    _removeBufferScopesForAliases(aliases);
    _removeReplayGapsForAliases(aliases);

    while (_bufferScopes.length >= maxBufferedScopes) {
      _dropBufferScope(_bufferScopes.first, SocketReplayGapReason.scopeEvicted);
    }

    final scope = _BufferedChatEventScope(createdAt: _now());
    _bufferScopes.add(scope);
    for (final alias in {
      ...aliases,
      if (sessionId != null && sessionId.isNotEmpty)
        _sessionBufferAlias(sessionId),
    }) {
      scope.aliases.add(alias);
      _eventBuffer[alias] = scope;
    }
  }

  /// Stop buffering and discard any remaining buffered events for a pending
  /// send scope.
  void stopBuffering(String chatId, {String? sessionId, String? messageId}) {
    _expireBufferScopes();
    _removeBufferScopesForAliases(
      _bufferAliases(
        conversationId: chatId,
        sessionId: sessionId,
        messageId: messageId,
      ),
    );
  }

  /// Remove and return all buffered events for a pending send scope.
  List<(Map<String, dynamic>, void Function(dynamic)?)>? drainBuffer({
    String? conversationId,
    String? sessionId,
    String? messageId,
  }) {
    final scope = _findBufferScope(
      conversationId: conversationId,
      sessionId: sessionId,
      messageId: messageId,
    );
    if (scope == null) {
      return null;
    }
    _removeBufferScope(scope);
    final events = List<(Map<String, dynamic>, void Function(dynamic)?)>.from(
      scope.events,
    );
    scope.events.clear();
    scope.estimatedBytes = 0;
    return events;
  }

  _BufferedChatReplay _takeBufferedReplay({
    String? conversationId,
    String? sessionId,
    String? messageId,
    required bool consumeReplayGap,
  }) {
    _expireBufferScopes();
    final aliases = _bufferAliases(
      conversationId: conversationId,
      sessionId: sessionId,
      messageId: messageId,
    );
    final scope = _findBufferScope(
      conversationId: conversationId,
      sessionId: sessionId,
      messageId: messageId,
    );
    if (scope != null) {
      _removeBufferScope(scope);
      final events = List<(Map<String, dynamic>, void Function(dynamic)?)>.from(
        scope.events,
      );
      scope.events.clear();
      scope.estimatedBytes = 0;
      return _BufferedChatReplay(events: events);
    }
    final tombstone = consumeReplayGap
        ? _takeReplayGap(aliases)
        : _findReplayGap(aliases);
    return _BufferedChatReplay(gapReason: tombstone?.reason);
  }

  _SocketReplayGapTombstone? _findReplayGap(Set<String> aliases) {
    for (final alias in aliases) {
      final tombstone = _replayGapByAlias[alias];
      if (tombstone != null) return tombstone;
    }
    return null;
  }

  /// Stream controller that emits when a socket reconnection occurs.
  /// Listeners can use this to sync state after a reconnect.
  final _reconnectController = StreamController<void>.broadcast();

  /// Stream that emits when a socket reconnection occurs.
  Stream<void> get onReconnect => _reconnectController.stream;

  SocketService({
    AppLifecyclePort lifecycle = const StaticAppLifecycle(),
    required this.serverConfig,
    String? authToken,
    this.websocketOnly = false,
    this.allowWebsocketUpgrade = true,
    bool allowPolling = true,
    SocketFactory? socketFactory,
    DateTime Function()? now,
    Duration resumeReconnectWatchdogTimeout =
        _defaultResumeReconnectWatchdogTimeout,
  }) : _allowPolling = allowPolling,
       _authToken = authToken,
       _now = now ?? DateTime.now,
       _resumeReconnectWatchdogTimeout = resumeReconnectWatchdogTimeout,
       _socketFactory =
           socketFactory ?? createSocketWithOptionalBadCertOverride {
    // `current` is still nullable: a real host may not have observed a phase
    // yet (Flutter's binding reports null before the first frame). Treat that
    // the same as foreground, which is what it meant before the port existed.
    final phase = lifecycle.current;
    _isAppForeground = phase == null || phase.isForeground;
    _wasBackgrounded = phase != null && phase.isBackground;
    _publishedForeground = _isAppForeground;
    _publishedMayMaintainTransport = _mayMaintainTransport;
    _lifecycleSubscription = lifecycle.changes.listen(_onLifecyclePhase);
  }

  StreamSubscription<AppLifecyclePhase>? _lifecycleSubscription;

  // The server ended the connection ([_reconnectAfterServerClose]).
  Timer? _serverCloseTimer;
  int _serverCloses = 0;
  DateTime? _connectedAt;

  void _onLifecyclePhase(AppLifecyclePhase phase) {
    switch (phase) {
      case AppLifecyclePhase.paused:
      case AppLifecyclePhase.hidden:
      case AppLifecyclePhase.detached:
        _isAppForeground = false;
        _wasBackgrounded = true;
        _applyTransportActivityPolicy();
      case AppLifecyclePhase.inactive:
        _isAppForeground = true;
      case AppLifecyclePhase.resumed:
        _isAppForeground = true;
        final resumedFromBackground = _wasBackgrounded;
        if (resumedFromBackground) {
          _wasBackgrounded = false;
          // Arm reconciliation even when reachability is currently false.
          // The next successful foreground connection must still prompt
          // consumers to refresh state missed while backgrounded.
          _signalReconnectOnConnect = true;
        }
        _applyTransportActivityPolicy();
        if (resumedFromBackground) {
          if (_mayMaintainTransport) {
            unawaited(_reconnectAfterResume());
          }
        }
    }
    _publishTransportPolicy();
  }

  void _publishPendingResumeReconciliation() {
    final shouldSignalReconnect = _signalReconnectOnConnect;
    _releaseResumeReconnectAttempt();
    if (!shouldSignalReconnect) return;

    _signalReconnectOnConnect = false;
    _announceReconnect();
  }

  /// Tells listeners a connection came back so they refresh what it may have
  /// missed. That includes the user's devices: one that joined or left
  /// meanwhile sent its `terminals:changed` to a socket that wasn't there.
  void _announceReconnect() {
    if (!_reconnectController.isClosed) {
      _reconnectController.add(null);
    }
    tetherDevicesChangedHandler?.call();
  }

  void _clearPendingResumeReconnect() {
    _releaseResumeReconnectAttempt();
    _signalReconnectOnConnect = false;
  }

  void _deferOrClearPendingResumeReconnect() {
    _releaseResumeReconnectAttempt();
    if (!_isAppForeground || _disposed) {
      _signalReconnectOnConnect = false;
    }
  }

  String? get sessionId => _socket?.id;

  /// Whether a connection starts on a WebSocket, falling back to polling when
  /// that fails and the server serves polling ([allowPolling]). In WebSocket
  /// mode it does, and on a server that serves no polling; in polling mode, a
  /// session that cannot upgrade (native platforms, see
  /// [socketPollingCanUpgrade]) does too when the server allows WebSockets,
  /// which keeps that mode's promise of a WebSocket when possible and polling
  /// when it is blocked.
  bool get _triesWebsocketFirst =>
      websocketOnly ||
      !allowPolling ||
      (allowWebsocketUpgrade && !socketPollingCanUpgrade);

  /// How long the server's `execute:tool` call may wait for this client.
  static const Duration toolExecutionTimeout = Duration(seconds: 120);

  /// Performed calls remembered to answer a redelivery, oldest dropped first.
  static const int maxCompletedToolCalls = 32;

  /// Largest reply (as JSON characters) that is remembered; a call with a
  /// larger one is remembered only as having run.
  static const int maxCompletedToolReplyChars = 32 * 1024;

  SocketToolExecutionHandler? _toolExecutionHandler;
  final Map<String, _ToolCallScope> _toolCallsInFlight =
      <String, _ToolCallScope>{};
  // What the calls this connection already performed answered, small and
  // bounded in both count and size, so a redelivery is answered, not rerun.
  final LinkedHashMap<String, Object?> _completedToolCalls =
      LinkedHashMap<String, Object?>();
  final PersonalToolAdmissions _toolAdmissions = PersonalToolAdmissions();

  /// Who performs direct tool calls for this service, or null for nobody; a
  /// call then gets an error reply. Set by the owner that ties the service to
  /// an account, and cleared with it.
  set toolExecutionHandler(SocketToolExecutionHandler? handler) =>
      _toolExecutionHandler = handler;

  SocketChatHandoffHandler? _chatHandoffHandler;

  static const String _takenKey = 'conduit:interaction_taken';

  /// The signed-in person, as Open WebUI's answer to `user-join` names them;
  /// null until this connection's sign-in is answered.
  String? signedInUserId;

  /// Who waits for the server's end of an interactive request, by its id
  /// ([SocketInteractionDone.onInteractionDone]).
  final Map<String, Set<void Function(SocketInteractionEnd)>> _interactionEnds =
      <String, Set<void Function(SocketInteractionEnd)>>{};

  /// The chats joined while a form waits in them ([SocketChatJoins]).
  final Set<String> _joinedChats = <String>{};

  /// Told when Open WebUI answers a join: whether it took it.
  void Function(String chatId, bool joined)? chatJoinedHandler;

  /// Told when the sign-in is answered: the server then has this connection
  /// in its channels' rooms.
  void Function()? roomsJoinedHandler;

  /// Told when the connection goes: its joins went with it, and the next
  /// connection makes them again once signed in.
  void Function()? chatJoinsLostHandler;

  /// Offered a form or question no stream takes, an MCP form before it is
  /// cancelled; true when it took it.
  bool Function(Map<String, dynamic> event, void Function(dynamic) ack)?
  unownedFormHandler;

  /// Called by the handler that answers an interactive request [event]
  /// handed to it: the stream of the answer whose tool asked, by its own
  /// reading of the event's ids (a server id it has bound included). A
  /// request no handler takes is cancelled at once.
  static void markInteractionTaken(Map<String, dynamic> event) =>
      event[_takenKey] = true;

  /// Whether a handler took the interactive request [event].
  static bool interactionTaken(Map<String, dynamic> event) =>
      event[_takenKey] == true;

  /// Told when the user's Tether devices change what they offer (Open
  /// WebUI's `terminals:changed`, sent to the account rather than a chat).
  /// Set by the owner that ties the service to an account, and cleared
  /// with it.
  void Function()? tetherDevicesChangedHandler;

  /// Who answers `chat:handoff` events for this service, or null for nobody;
  /// a call then gets an `unsupported` reply. Set by the owner that ties the
  /// service to an account, and cleared with it.
  set chatHandoffHandler(SocketChatHandoffHandler? handler) =>
      _chatHandoffHandler = handler;

  /// Records the personal connections the chat request for [messageId] in
  /// [chatId] sent over [sessionId], which is what lets Open WebUI's
  /// `execute:tool` callbacks for that completion reach them. Called where the
  /// request leaves, so a callback never outruns its admission.
  void admitPersonalToolServers({
    required String? chatId,
    required String messageId,
    required String? sessionId,
    required Iterable<PersonalToolAdmission> connections,
  }) {
    if (_disposed || sessionId == null || sessionId.isEmpty) return;
    _toolAdmissions.admit(
      chatId: chatId,
      messageId: messageId,
      sessionId: sessionId,
      connections: connections,
    );
  }

  /// Drops every admission and remembered call this connection holds. A call
  /// still running is not touched here: it asks [_handleExecuteTool]'s
  /// `isActive`, which is false as soon as the session it was received on has
  /// gone, so it cannot start anything new.
  void _retireToolCalls() {
    _toolCallsInFlight.clear();
    _completedToolCalls.clear();
    _toolAdmissions.clear();
  }

  io.Socket? get socket => _socket;
  String? get authToken => _authToken;

  bool get isConnected => _socket?.connected == true;
  bool get isAppForeground => _isAppForeground;
  int get backgroundActivityLeaseCount => _backgroundActivityLeases;

  /// Keeps an already-owned Socket.IO transport alive while one admitted unit
  /// of work still needs it in the background. Session-level listeners must
  /// not hold this lease permanently; acquire it only for the active operation
  /// and dispose it on every terminal path.
  SocketBackgroundActivityLease acquireBackgroundActivityLease() {
    if (_disposed) return SocketBackgroundActivityLease._(() {});
    _acquireBackgroundActivityLease();
    return SocketBackgroundActivityLease._(_releaseBackgroundActivityLease);
  }

  bool get _mayMaintainTransport =>
      _hasNetwork && (_isAppForeground || _backgroundActivityLeases > 0);

  /// Whether the transport is kept up now: the network is reachable, and the
  /// app is in the foreground or a background activity lease holds it.
  bool get mayMaintainTransport => _mayMaintainTransport;

  final _transportPolicyController = StreamController<void>.broadcast();
  bool _publishedForeground = true;
  bool _publishedMayMaintainTransport = true;

  /// Emits when [isAppForeground] or [mayMaintainTransport] changes. A return
  /// to the foreground while offline, for one, connects nothing, so neither
  /// [healthStream] nor [onReconnect] says it happened.
  Stream<void> get transportPolicyChanges => _transportPolicyController.stream;

  void _publishTransportPolicy() {
    final foreground = _isAppForeground;
    final mayMaintain = _mayMaintainTransport;
    if (foreground == _publishedForeground &&
        mayMaintain == _publishedMayMaintainTransport) {
      return;
    }
    _publishedForeground = foreground;
    _publishedMayMaintainTransport = mayMaintain;
    if (!_transportPolicyController.isClosed) {
      _transportPolicyController.add(null);
    }
  }

  /// Starts a connection that has no caller awaiting its result while still
  /// observing every asynchronous failure. Lifecycle/provider kicks are
  /// intentionally best-effort, but an ignored error Future would otherwise
  /// escape to the root zone.
  void connectBestEffort({bool force = false, required String reason}) {
    _runBestEffort(() => connect(force: force), reason: reason);
  }

  void _runBestEffort(
    Future<void> Function() operation, {
    required String reason,
  }) {
    unawaited(
      Future<void>.sync(operation).then<void>(
        (_) {},
        onError: (Object error, StackTrace _) {
          DebugLogger.warning(
            'Best-effort socket operation failed',
            scope: 'socket/connect',
            data: {'reason': reason, 'errorType': error.runtimeType.toString()},
          );
        },
      ),
    );
  }

  void _runPendingForcedConnectBestEffort({
    bool forceEvenWithoutWaiter = false,
    required String reason,
  }) {
    _runBestEffort(
      () => _runPendingForcedConnect(
        forceEvenWithoutWaiter: forceEvenWithoutWaiter,
      ),
      reason: reason,
    );
  }

  /// Applies interface reachability to Socket.IO itself, preventing its
  /// internal unlimited reconnect loop from waking the radio while the device
  /// is known to be offline.
  void updateNetworkAvailability(bool available) {
    if (_hasNetwork == available) return;
    _hasNetwork = available;
    // A polling fallback chosen while the way to the server was failing
    // says nothing about it once the network is back.
    if (!available) _forcePollingFallback = false;
    _applyTransportActivityPolicy();
    if (!isConnected) _emitHealthUpdate();
    if (_mayMaintainTransport && !isConnected) {
      connectBestEffort(force: true, reason: 'network-available');
    }
  }

  void _acquireBackgroundActivityLease() {
    _backgroundActivityLeases++;
    _applyTransportActivityPolicy();
    // The manager owns initial transport creation. A handler lease may revive
    // a transport that this service already owns, but registering a handler on
    // a detached/test service must not start an unsolicited network request.
    if (_mayMaintainTransport && _socket != null && !isConnected) {
      connectBestEffort(reason: 'background-activity-lease');
    }
  }

  void _releaseBackgroundActivityLease() {
    if (_backgroundActivityLeases > 0) _backgroundActivityLeases--;
    _applyTransportActivityPolicy();
  }

  void _applyTransportActivityPolicy() {
    _publishTransportPolicy();
    if (_mayMaintainTransport) {
      _setAutomaticReconnection(true);
      if (isConnected) _startHeartbeat();
      return;
    }
    _stopHeartbeat();
    _setAutomaticReconnection(false);
    final interruptedConnect = _isConnecting;
    if (interruptedConnect) {
      // Socket.IO does not consistently emit `disconnect` when disconnecting
      // an as-yet-unconnected socket. Retire our negotiation state explicitly
      // so foreground/network recovery can create a fresh transport.
      _isConnecting = false;
      _deferOrClearPendingResumeReconnect();
    }
    final socket = _socket;
    try {
      socket?.disconnect();
    } catch (_) {
      // A late Socket.IO `connect` callback can arrive after the manager was
      // already destroyed while negotiating. In that state Socket.disconnect
      // may throw while trying to write its namespace DISCONNECT packet. Close
      // the manager transport directly, then retire the public session state so
      // no caller can observe the stale connection as usable.
      try {
        socket?.io.disconnect();
      } catch (_) {}
      socket?.connected = false;
      socket?.id = null;
    }
    if (socket?.connected == true) {
      // Defensive fallback for platform/client implementations whose
      // disconnect call returns without synchronously retiring session state.
      try {
        socket?.io.disconnect();
      } catch (_) {}
      socket?.connected = false;
      socket?.id = null;
    }
    if (interruptedConnect) {
      _runPendingForcedConnectBestEffort(reason: 'transport-interrupted');
    }
  }

  void _setAutomaticReconnection(bool enabled) {
    try {
      _socket?.io.reconnection = enabled;
    } catch (_) {}
  }

  Future<void> connect({bool force = false}) async {
    if (_disposed) return;
    if (!_mayMaintainTransport) return;
    if (_socket != null && _socket!.connected && !force) return;
    if (_isConnecting) {
      if (!force) return;
      // A forced lifecycle/network refresh must not dispose an attempt that is
      // still negotiating. Coalesce all force requests and start exactly one
      // fresh attempt after the current socket reports a terminal event.
      return (_pendingForcedConnect ??= Completer<void>()).future;
    }

    _isConnecting = true;

    DebugLogger.log(
      'Connecting to socket',
      scope: 'socket',
      data: {'force': force, 'serverUrl': serverConfig.url},
    );

    // Stop any existing heartbeat before disposing old socket
    _stopHeartbeat();

    try {
      final existing = _socket;
      if (existing != null) {
        _unbindCoreSocketHandlers(existing);
        existing.dispose();
      }
    } catch (e, st) {
      DebugLogger.error(
        'failed disposing previous socket on reconnect',
        error: e,
        stackTrace: st,
        scope: 'socket',
      );
    }

    String base = serverConfig.url.replaceFirst(RegExp(r'/+$'), '');
    // Normalize accidental ":0" ports or invalid port values in stored URL
    try {
      final u = Uri.parse(base);
      if (u.hasPort && u.port == 0) {
        // Drop the explicit :0 to fall back to scheme default (80/443)
        base = '${u.scheme}://${u.host}${u.path.isEmpty ? '' : u.path}';
      }
    } catch (_) {}
    final (:address, :path) = openWebUiSocketAddress(base);

    final usePollingFallback = _forcePollingFallback;
    final effectiveWebsocketOnly = _triesWebsocketFirst && !usePollingFallback;
    // On native platforms a polling session cannot move to a WebSocket (see
    // socketPollingCanUpgrade), so there polling means polling alone.
    final upgradeFromPolling =
        !effectiveWebsocketOnly &&
        allowWebsocketUpgrade &&
        socketPollingCanUpgrade;
    final transports = effectiveWebsocketOnly
        ? const ['websocket']
        : upgradeFromPolling
        ? const ['polling', 'websocket']
        : const ['polling'];

    final builder = io.OptionBuilder()
        // socket_io_client keeps one Manager per host and hands it to the next
        // socket for that host with the options it was first made with. Each
        // connection here gets its own, or a change of transports (the polling
        // fallback, or the server's policy arriving) would reuse the old ones.
        .enableForceNew()
        // Transport selection switches between WebSocket-only and polling fallback
        .setTransports(transports)
        .setRememberUpgrade(upgradeFromPolling)
        .setUpgrade(upgradeFromPolling)
        // Tune reconnect/backoff and timeouts
        // Keep eventual recovery, but let a persistently unavailable Socket.IO
        // endpoint cool down. Foreground and connectivity transitions still
        // force an immediate reconnect through the lifecycle policy above.
        .setReconnectionAttempts(double.maxFinite.toInt())
        .setReconnectionDelay(1000)
        .setReconnectionDelayMax(60000)
        .setRandomizationFactor(0.5)
        .setTimeout(20000)
        .setPath(path);

    final extraHeaders = openWebUiWebSocketHeaders(
      serverConfig,
      authToken: _authToken,
    );
    if (_authToken != null && _authToken!.isNotEmpty) {
      // Read at each handshake: a reconnect after a renewal signs in with
      // the renewed token.
      builder.setAuthFn((send) => send({'token': _authToken}));
    }
    if (extraHeaders.isNotEmpty) {
      builder.setExtraHeaders(extraHeaders);
      // Kept to renew its bearer: each reconnect's handshake reads it again.
      _handshakeHeaders = extraHeaders;
    }

    try {
      _socket = _socketFactory(address, builder, serverConfig);
      _bindCoreSocketHandlers();
      _bindDynamicSocketHandlers(_socket);
      _setAutomaticReconnection(_mayMaintainTransport);
    } catch (_) {
      _isConnecting = false;
      _noteFailed();
      _runPendingForcedConnectBestEffort(reason: 'socket-factory-failure');
      rethrow;
    }
  }

  Future<void> _runPendingForcedConnect({
    bool forceEvenWithoutWaiter = false,
  }) async {
    final pending = _pendingForcedConnect;
    if (pending == null && !forceEvenWithoutWaiter) return;
    _pendingForcedConnect = null;

    if (_disposed || !_mayMaintainTransport) {
      if (pending != null && !pending.isCompleted) pending.complete();
      return;
    }

    try {
      await connect(force: true);
      if (pending != null && !pending.isCompleted) pending.complete();
    } catch (error, stackTrace) {
      if (pending != null && !pending.isCompleted) {
        pending.completeError(error, stackTrace);
      } else {
        // The best-effort wrapper observes this future. Without a waiter there
        // is no completer to carry the failure, so swallowing here would make
        // a failed forced fallback invisible even to structured diagnostics.
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
  }

  /// Update the auth token used by the socket service.
  /// If connected, emits a best-effort rejoin with the new token.
  void updateAuthToken(String? token) {
    // One issued before the token in use is not a renewal: it is dropped.
    if (!openWebUiTokenReplaces(_authToken, token)) return;
    if (!sameOpenWebUiSession(_authToken, token)) {
      // Another session's token can arrive while a send is between dispatch
      // and handler attachment. The old buffered deltas cannot be trusted
      // under it, but silently clearing them would leave the eventual
      // handler unaware that it needs an authoritative snapshot. A token
      // renewed for the same session keeps them.
      _dropBufferedScopesForReplayGap(SocketReplayGapReason.scopeEvicted);
    }
    _authToken = token;
    final headers = _handshakeHeaders;
    if (headers != null &&
        headers.containsKey('Authorization') &&
        token != null &&
        token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    if (_socket?.connected == true &&
        _authToken != null &&
        _authToken!.isNotEmpty) {
      try {
        _signIn();
      } catch (_) {}
    }
  }

  /// Whether something follows chat [id] itself, as its page does.
  bool followsChat(String id) =>
      _chatEventHandlers.values.any((h) => h.conversationId == id);

  SocketEventSubscription addChatEventHandler({
    String? conversationId,
    String? sessionId,
    String? messageId,
    bool requireFocus = true,
    bool keepsAliveInBackground = false,
    SocketReplayGapCallback? onReplayGap,
    required SocketChatEventHandler handler,
  }) {
    if (keepsAliveInBackground) _acquireBackgroundActivityLease();
    final id = _nextHandlerId();
    if (keepsAliveInBackground) _backgroundLeaseHandlerIds.add(id);
    _chatEventHandlers[id] = _ChatEventRegistration(
      id: id,
      conversationId: conversationId,
      sessionId: sessionId,
      messageId: messageId,
      requireFocus: requireFocus,
      handler: handler,
    );

    // Replay buffered events for this scope. This handles the timing race
    // where the backend emits events before the handler is registered.
    final replay = _takeBufferedReplay(
      conversationId: conversationId,
      sessionId: sessionId,
      messageId: messageId,
      consumeReplayGap: onReplayGap != null,
    );
    final gapReason = replay.gapReason;
    if (gapReason != null) {
      try {
        onReplayGap?.call(gapReason);
      } catch (error, stackTrace) {
        DebugLogger.error(
          'socket replay gap callback threw',
          error: error,
          stackTrace: stackTrace,
          scope: 'socket/dispatch',
        );
      }
    } else {
      final buffered = replay.events;
      if (buffered.isNotEmpty) {
        DebugLogger.log(
          'Replaying ${buffered.length} buffered events '
          '(chat=${conversationId ?? "<none>"}, '
          'session=${sessionId ?? "<none>"}, '
          'message=${messageId ?? "<none>"})',
          scope: 'socket/dispatch',
        );
        for (final (map, ackFn) in buffered) {
          try {
            handler(map, ackFn);
          } catch (e, st) {
            DebugLogger.error(
              'buffered socket event handler threw during replay',
              error: e,
              stackTrace: st,
              scope: 'socket/dispatch',
            );
          }
          _cancelUnownedForm(map, ackFn);
        }
      }
    }

    return SocketEventSubscription(() {
      _chatEventHandlers.remove(id);
      if (_backgroundLeaseHandlerIds.remove(id)) {
        _releaseBackgroundActivityLease();
      }
    }, handlerId: id);
  }

  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChannelEventHandler handler,
  }) {
    final id = _nextHandlerId();
    _channelEventHandlers[id] = _ChannelEventRegistration(
      id: id,
      conversationId: conversationId,
      sessionId: sessionId,
      requireFocus: requireFocus,
      handler: handler,
    );
    return SocketEventSubscription(
      () => _channelEventHandlers.remove(id),
      handlerId: id,
    );
  }

  /// Registers [handler] for `events:app`. Open WebUI sends that event to the
  /// asking user's sessions alone, never to a channel room, with an app reply
  /// that is not stored: the private error of a failed app mention.
  SocketEventSubscription addAppEventHandler(SocketAppEventHandler handler) {
    final id = _nextHandlerId();
    _appEventHandlers[id] = handler;
    return SocketEventSubscription(
      () => _appEventHandlers.remove(id),
      handlerId: id,
    );
  }

  void clearChatEventHandlers() {
    _chatEventHandlers.clear();
    if (_backgroundLeaseHandlerIds.isNotEmpty) {
      _backgroundActivityLeases -= _backgroundLeaseHandlerIds.length;
      if (_backgroundActivityLeases < 0) _backgroundActivityLeases = 0;
      _backgroundLeaseHandlerIds.clear();
      _applyTransportActivityPolicy();
    }
  }

  void clearChannelEventHandlers() {
    _channelEventHandlers.clear();
  }

  /// Update the session ID for a chat event handler registration.
  /// Used when socket reconnects and gets a new session ID.
  void updateChatHandlerSessionId(String handlerId, String newSessionId) {
    final existing = _chatEventHandlers[handlerId];
    if (existing != null) {
      _chatEventHandlers[handlerId] = _ChatEventRegistration(
        id: existing.id,
        conversationId: existing.conversationId,
        sessionId: newSessionId,
        messageId: existing.messageId,
        requireFocus: existing.requireFocus,
        handler: existing.handler,
      );
    }
  }

  /// Update the session ID for a channel event handler registration.
  /// Used when socket reconnects and gets a new session ID.
  void updateChannelHandlerSessionId(String handlerId, String newSessionId) {
    final existing = _channelEventHandlers[handlerId];
    if (existing != null) {
      _channelEventHandlers[handlerId] = _ChannelEventRegistration(
        id: existing.id,
        conversationId: existing.conversationId,
        sessionId: newSessionId,
        requireFocus: existing.requireFocus,
        handler: existing.handler,
      );
    }
  }

  /// Update session IDs for all handlers matching a conversation ID.
  /// Called after socket reconnection to update handlers with the new session.
  void updateSessionIdForConversation(
    String conversationId,
    String newSessionId,
  ) {
    for (final entry in _chatEventHandlers.entries.toList()) {
      if (entry.value.conversationId == conversationId) {
        _chatEventHandlers[entry.key] = _ChatEventRegistration(
          id: entry.value.id,
          conversationId: entry.value.conversationId,
          sessionId: newSessionId,
          messageId: entry.value.messageId,
          requireFocus: entry.value.requireFocus,
          handler: entry.value.handler,
        );
      }
    }
    for (final entry in _channelEventHandlers.entries.toList()) {
      if (entry.value.conversationId == conversationId) {
        _channelEventHandlers[entry.key] = _ChannelEventRegistration(
          id: entry.value.id,
          conversationId: entry.value.conversationId,
          sessionId: newSessionId,
          requireFocus: entry.value.requireFocus,
          handler: entry.value.handler,
        );
      }
    }
  }

  /// Emits an event with the given [data] to the server.
  void emit(String event, dynamic data) {
    _socket?.emit(event, data);
  }

  /// Emits only through the exact connected Socket.IO session that authorized
  /// a session-scoped RPC.
  ///
  /// Socket IDs change on reconnect. Checking and emitting synchronously keeps
  /// an in-flight direct-provider relay from leaking data into a replacement
  /// account/server session.
  bool emitForSession(String expectedSessionId, String event, dynamic data) {
    final socket = _socket;
    if (expectedSessionId.isEmpty ||
        event.isEmpty ||
        socket == null ||
        socket.connected != true ||
        socket.id != expectedSessionId) {
      return false;
    }
    socket.emit(event, data);
    return true;
  }

  // Subscribe to an arbitrary socket.io event (used for dynamic tool channels)
  void onEvent(String eventName, void Function(dynamic data) handler) {
    _dynamicEventHandlers
        .putIfAbsent(eventName, () => <void Function(dynamic)>[])
        .add(handler);
    _socket?.on(eventName, handler);
  }

  void offEvent(String eventName) {
    final handlers = _dynamicEventHandlers.remove(eventName);
    if (handlers == null) {
      return;
    }
    final socket = _socket;
    if (socket == null) {
      return;
    }
    for (final handler in handlers) {
      socket.off(eventName, handler);
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _endAllInteractions();
    _retireToolCalls();
    _stopHeartbeat();
    _serverCloseTimer?.cancel();
    _clearPendingResumeReconnect();
    try {
      final existing = _socket;
      if (existing != null) {
        _unbindCoreSocketHandlers(existing);
        _unbindDynamicSocketHandlers(existing);
        existing.dispose();
      }
    } catch (_) {}
    _socket = null;
    unawaited(_lifecycleSubscription?.cancel());
    _lifecycleSubscription = null;
    _clearBufferedReplayState();
    _chatEventHandlers.clear();
    _channelEventHandlers.clear();
    _appEventHandlers.clear();
    _dynamicEventHandlers.clear();
    _backgroundActivityLeases = 0;
    _backgroundLeaseHandlerIds.clear();
    _reconnectController.close();
    _healthController.close();
    _transportPolicyController.close();
    _connectionCompleter?.completeError(StateError('Service disposed'));
    _connectionCompleter = null;
    final pendingForcedConnect = _pendingForcedConnect;
    _pendingForcedConnect = null;
    if (pendingForcedConnect != null && !pendingForcedConnect.isCompleted) {
      // Forced reconnects are best-effort lifecycle work. Complete queued
      // callers normally during teardown to avoid an unhandled async error.
      pendingForcedConnect.complete();
    }
    _isConnecting = false;
  }

  /// Ensures there is an active connection and waits for it.
  ///
  /// Uses event-based waiting instead of polling for efficiency.
  /// Returns true if connected by the end of the timeout.
  Future<bool> ensureConnected({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (isConnected) return true;

    // Create a completer for event-based waiting if not already waiting
    _connectionCompleter ??= Completer<void>();

    try {
      await connect();
    } catch (_) {}

    // If already connected after connect() call, return immediately
    if (isConnected) {
      _connectionCompleter = null;
      return true;
    }

    // Wait for connection event or timeout
    try {
      await _connectionCompleter!.future.timeout(timeout);
      return isConnected;
    } on TimeoutException {
      _connectionCompleter = null;
      return isConnected;
    } catch (_) {
      _connectionCompleter = null;
      return isConnected;
    }
  }

  /// Whether the server waits for this device on the connection: for a tool's answer,
  /// or a form's.
  bool get isAtWorkForServer =>
      _toolCallsInFlight.isNotEmpty || _interactionEnds.isNotEmpty;

  /// Signs the connection in once more, which also gives its session back to a server
  /// that has lost it: whether that took it, or null where no answer comes, as from a
  /// connection that is gone.
  Future<bool?> confirmSignIn({
    Duration timeout = const Duration(seconds: 3),
  }) {
    final answered = Completer<bool?>();
    if (isConnected) _signIn(answered: answered.complete);
    return answered.future.timeout(timeout, onTimeout: () => null);
  }

  void _bindCoreSocketHandlers() {
    final socket = _socket;
    if (socket == null) return;

    _unbindCoreSocketHandlers(socket);

    socket
      ..on('events', _handleChatEvent)
      ..on('chat-events', _handleChatEvent)
      ..on('events:channel', _handleChannelEvent)
      ..on('channel-events', _handleChannelEvent)
      ..on('events:app', _handleAppEvent)
      ..on('connect', _handleConnect)
      ..on('connect_error', _handleConnectError)
      ..on('reconnect_attempt', _handleReconnectAttempt)
      ..on('reconnect', _handleReconnect)
      ..on('reconnect_failed', _handleReconnectFailed)
      ..on('disconnect', _handleDisconnect);
  }

  void _unbindCoreSocketHandlers(io.Socket socket) {
    socket
      ..off('events', _handleChatEvent)
      ..off('chat-events', _handleChatEvent)
      ..off('events:channel', _handleChannelEvent)
      ..off('channel-events', _handleChannelEvent)
      ..off('events:app', _handleAppEvent)
      ..off('connect', _handleConnect)
      ..off('connect_error', _handleConnectError)
      ..off('reconnect_attempt', _handleReconnectAttempt)
      ..off('reconnect', _handleReconnect)
      ..off('reconnect_failed', _handleReconnectFailed)
      ..off('disconnect', _handleDisconnect);
  }

  void _bindDynamicSocketHandlers(io.Socket? socket) {
    if (socket == null) return;
    for (final entry in _dynamicEventHandlers.entries) {
      for (final handler in entry.value) {
        socket.on(entry.key, handler);
      }
    }
  }

  void _unbindDynamicSocketHandlers(io.Socket socket) {
    for (final entry in _dynamicEventHandlers.entries) {
      for (final handler in entry.value) {
        socket.off(entry.key, handler);
      }
    }
  }

  void _handleConnect(dynamic _) {
    _isConnecting = false;

    // Reset polling fallback on successful connection - allows retrying
    // WebSocket-only mode after conditions improve (fixes permanent fallback)
    _forcePollingFallback = false;

    // The handshake can report success after a lifecycle or reachability gate
    // retired it. Re-check policy before authenticating, completing waiters, or
    // publishing the resume-reconnect signal; none of those consumers may
    // observe a transport that is no longer allowed to remain active.
    if (!_mayMaintainTransport) {
      _applyTransportActivityPolicy();
      _connectionCompleter?.complete();
      _connectionCompleter = null;
      _deferOrClearPendingResumeReconnect();
      _emitHealthUpdate();
      _runPendingForcedConnectBestEffort(reason: 'late-connect-policy-gate');
      return;
    }

    // A force request queued during this handshake owns the next observable
    // session. Replace the transient socket before authenticating it,
    // completing waiters, or publishing reconciliation/health to consumers.
    if (_pendingForcedConnect != null) {
      _runPendingForcedConnectBestEffort(
        reason: 'connect-superseded-before-publish',
      );
      return;
    }

    _connectedAt = _now();
    DebugLogger.log(
      'Socket connected',
      scope: 'socket',
      data: {'sessionId': _socket?.id, 'transport': currentTransport},
    );

    _signIn();

    // Start the required OpenWebUI heartbeat only while this transport has a
    // foreground or active-stream reason to stay alive.
    if (_mayMaintainTransport) {
      _startHeartbeat();
    } else {
      _applyTransportActivityPolicy();
    }

    // Complete any pending connection waiters
    _connectionCompleter?.complete();
    _connectionCompleter = null;

    // Any connection after the first is a reconnect, however it came back:
    // Socket.IO reconnecting this socket (socket_io_client 3 sends
    // `reconnect` to the manager alone, so only `connect` arrives here), or a
    // new socket after the network gate, a resume or a chat's lease.
    final reconnected = _hasConnected;
    _hasConnected = true;

    // Emit health update
    _emitHealthUpdate();
    if (reconnected) {
      _clearPendingResumeReconnect();
      _announceReconnect();
    } else {
      _publishPendingResumeReconciliation();
    }
  }

  void _handleReconnectAttempt(dynamic attempt) {
    if (!_mayMaintainTransport) {
      _applyTransportActivityPolicy();
      return;
    }
    _isConnecting = true;
    DebugLogger.log(
      'Socket reconnection attempt',
      scope: 'socket',
      data: {'attempt': attempt},
    );
  }

  void _handleReconnect(dynamic attempt) {
    _isConnecting = false;
    _reconnectCount++;

    // Reset polling fallback on successful reconnection
    _forcePollingFallback = false;

    DebugLogger.log(
      'Socket reconnected',
      scope: 'socket',
      data: {
        'attempt': attempt,
        'sessionId': _socket?.id,
        'transport': currentTransport,
        'totalReconnects': _reconnectCount,
      },
    );

    // Socket.IO can report a successful reconnect after the app moved to the
    // background or the network gate closed. Re-apply the current policy before
    // joining/authenticating or publishing a reconnect that consumers could
    // mistake for a usable transport.
    if (!_mayMaintainTransport) {
      _applyTransportActivityPolicy();
      _connectionCompleter?.complete();
      _connectionCompleter = null;
      _deferOrClearPendingResumeReconnect();
      _emitHealthUpdate();
      _runPendingForcedConnectBestEffort(reason: 'late-reconnect-policy-gate');
      return;
    }

    if (_pendingForcedConnect != null) {
      _runPendingForcedConnectBestEffort(
        reason: 'reconnect-superseded-before-publish',
      );
      return;
    }

    _signIn();

    _startHeartbeat();

    // Complete any pending connection waiters
    _connectionCompleter?.complete();
    _connectionCompleter = null;

    // Notify listeners that a reconnection occurred so they can refresh state
    _announceReconnect();
    _clearPendingResumeReconnect();

    // Emit health update
    _emitHealthUpdate();
  }

  void _handleConnectError(dynamic err) {
    _isConnecting = false;
    DebugLogger.error(
      'Socket connection error',
      scope: 'socket',
      error: err,
      data: {'serverUrl': serverConfig.url},
    );

    // If WebSocket-only handshake fails, retry once with polling+websocket
    // transports to avoid endless spinners (issue #172). Not on a server that
    // serves no polling: it answers every polling handshake 400, and the
    // fallback, cleared only by a successful connection, would keep it out of
    // reach for good. Nor when the server could not be reached at all
    // (refused, no route, no such host): polling would fail the same way.
    if (_triesWebsocketFirst &&
        allowPolling &&
        !_forcePollingFallback &&
        !_serverUnreachable(err)) {
      _forcePollingFallback = true;
      DebugLogger.warning(
        'WebSocket connect failed; retrying with polling fallback',
        scope: 'socket',
        data: {'reason': err?.toString()},
      );
      _runPendingForcedConnectBestEffort(
        forceEvenWithoutWaiter: true,
        reason: 'websocket-polling-fallback',
      );
      return;
    }
    _noteFailed();
    _runPendingForcedConnectBestEffort(reason: 'connect-error');
  }

  void _noteFailed() {
    if (_hasFailed) return;
    _hasFailed = true;
    _emitHealthUpdate();
  }

  /// Whether a connect error says the server could not be reached at all:
  /// a platform socket error from before any connection existed (refused, no
  /// route, network down, a failed host lookup). A connection that was made
  /// and then reset or timed out, or a WebSocket that was refused, may be a
  /// proxy that blocks WebSockets, so those still fall back to polling.
  static bool _serverUnreachable(Object? err) {
    final text = '$err';
    if (!text.startsWith('SocketException')) return false;
    final lower = text.toLowerCase();
    return _unreachableReasons.any(lower.contains);
  }

  static const _unreachableReasons = <String>[
    'connection refused',
    'failed host lookup',
    'no route to host',
    'network is unreachable',
    'network is down',
    'host is down',
  ];

  void _handleReconnectFailed(dynamic _) {
    _isConnecting = false;
    _deferOrClearPendingResumeReconnect();
    DebugLogger.error(
      'Socket reconnection failed after all attempts',
      scope: 'socket/reconnect',
      data: {'serverUrl': serverConfig.url},
    );
    _runPendingForcedConnectBestEffort(reason: 'reconnect-failed');
  }

  void _handleDisconnect(dynamic reason) {
    _isConnecting = false;
    DebugLogger.warning(
      'Socket disconnected',
      scope: 'socket',
      data: {'reason': reason?.toString()},
    );

    // Stop heartbeat when disconnected
    _stopHeartbeat();

    // Reset latency info on disconnect
    _lastHeartbeatLatencyMs = -1;

    // A call still running belongs to the connection that just ended, and
    // so does a request the server waits on.
    _retireToolCalls();
    _endAllInteractions();

    // Fail any pending connection waiters
    _connectionCompleter?.completeError(
      StateError('Socket disconnected: $reason'),
    );
    _connectionCompleter = null;

    // Emit health update
    _emitHealthUpdate();
    _runPendingForcedConnectBestEffort(reason: 'disconnected');
    _endedWith(reason);
  }

  /// Starts the heartbeat timer to keep the connection alive.
  /// Sends a heartbeat event every 30 seconds matching OpenWebUI's behavior.
  void _startHeartbeat() {
    _stopHeartbeat();
    if (!_mayMaintainTransport || _socket?.connected != true) return;
    _heartbeatTimer = Timer.periodic(_heartbeatInterval, (_) {
      if (!_mayMaintainTransport || _socket?.connected != true) return;

      // Upstream intentionally does not acknowledge this event. Keep latency
      // unknown rather than reporting a local delayed callback as network RTT.
      _socket?.emit('heartbeat', <String, dynamic>{});
      _lastHeartbeatLatencyMs = -1;
      _emitHealthUpdate();
    });
  }

  /// Stops the heartbeat timer.
  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  /// Emits a health update to listeners.
  void _emitHealthUpdate() {
    if (!_healthController.isClosed) {
      _healthController.add(currentHealth);
    }
  }

  void _handleChatEvent(dynamic data, [dynamic ack]) {
    // For sio.call() events, the Dart socket.io client may deliver the
    // payload as a List with the ack callback as the last element.
    // Extract both the map and the ack from the list.
    dynamic effectiveAck = ack;
    dynamic effectiveData = data;
    if (data is List && data.isNotEmpty) {
      if (data.last is Function) {
        effectiveAck ??= data.last;
        effectiveData = data.length == 2
            ? data.first
            : data.sublist(0, data.length - 1);
      }
    }

    final map = _coerceToMap(effectiveData);
    if (map == null || _isOwnSharedCopy(map)) return;

    final ackFn = _wrapAck(effectiveAck);
    final sessionId = _extractSessionId(map);
    final chatId = _extractConversationId(map);
    final channelId = _extractChannelId(map);
    final messageId = _extractMessageId(map);

    // These RPCs otherwise block the server while waiting for a browser runtime.
    // Reply even when no chat is open, and consume them once before fan-out or
    // replay can acknowledge the same call again.
    final event = map['data'];
    final type = event is Map ? event['type'] : null;
    final unsupported = switch (type) {
      // Names Conduit and what it does instead, so a function can stop
      // waiting on a browser (docs/open-webui-functions.md).
      'execute' => const <String, dynamic>{
        'error':
            'Conduit does not support client-side JavaScript execution. '
            'Use a server-side tool or the Open WebUI browser client.',
        'client': conduitClientName,
        'capabilities': conduitEventCapabilities,
      },
      'execute:python' => const <String, dynamic>{
        'stdout': '',
        'stderr': codeRunsInBrowserMessage,
        'result': null,
      },
      // Conduit runs no terminal of its own, so there is no AGENTS.md to
      // read, and no user terminal open for the shell tools.
      'request:terminal' => const <String, dynamic>{},
      'request:terminal:state' => const <String, dynamic>{'connected': false},
      // Open WebUI 0.14.1 waits for a canvas's picture with no limit. Any
      // answer but one has the server draw the canvas itself.
      'canvas:screenshot' => const <String, dynamic>{},
      // Conduit shows no voice avatar, so a gesture has nothing to play.
      'voice:play_animation' => const <String, dynamic>{
        'status': 'unavailable',
      },
      _ => null,
    };
    if (unsupported != null &&
        ackFn != null &&
        (sessionId == null || sessionId == this.sessionId)) {
      ackFn(unsupported);
      return;
    }
    if (type == 'request:interaction:done') _endInteraction(event);

    // Open WebUI 0.13.5 names it `machines:changed`.
    if (type == 'terminals:changed' || type == 'machines:changed') {
      tetherDevicesChangedHandler?.call();
      return;
    }

    // Open WebUI 0.13.4 sends what older servers sent as `events:app` here.
    if (type == 'channel:app') {
      _handleAppEvent((event as Map)['data']);
      return;
    }

    // A direct tool call is consumed here for the same reason: the server
    // blocks until this session answers, whichever chat is open.
    if (type == 'execute:tool') {
      _handleExecuteTool(event as Map, chatId, messageId, ackFn);
      return;
    }

    // So is a handoff, so that a replay cannot ask the user twice.
    if (type == chatHandoffEventType) {
      if (sessionId == null || sessionId == this.sessionId) {
        _handleChatHandoff(chatId, messageId, (event as Map)['data'], ackFn);
      }
      return;
    }

    // A finished completion has no more tool calls to make.
    final session = this.sessionId;
    if (type == 'chat:completion' &&
        event is Map &&
        event['data'] is Map &&
        (event['data'] as Map)['done'] == true &&
        messageId != null &&
        session != null) {
      _toolAdmissions.retire(
        chatId: chatId,
        messageId: messageId,
        sessionId: session,
      );
    }

    for (final registration in List<_ChatEventRegistration>.from(
      _chatEventHandlers.values,
    )) {
      if (!_shouldDeliver(
        registration.conversationId,
        registration.sessionId,
        registration.messageId,
        chatId,
        sessionId,
        messageId,
        registration.requireFocus,
        incomingChannelId: channelId,
      )) {
        continue;
      }

      try {
        registration.handler(map, ackFn);
      } catch (_) {}
    }
    // Retain early events for any active pre-buffer scope even if another
    // handler already matched them. This allows passive listeners to coexist
    // with the later-attaching streaming helper without losing task bootstrap
    // events like `request:chat:completion`.
    final bufferScope = _findBufferScope(
      conversationId: chatId,
      sessionId: sessionId,
      messageId: messageId,
    );
    // An MCP form neither an answer's stream nor a pending send here takes:
    // cancelled at once, as the web client cancels one for a chat that is
    // not open, rather than left for the server's timeout.
    // A pending send holds a form only for its own chat or answer: one
    // buffering another chat's answer on this session owns nothing of it.
    final holdsForm =
        bufferScope != null &&
        ((chatId != null &&
                bufferScope.aliases.contains(
                  _conversationBufferAlias(chatId),
                )) ||
            (messageId != null &&
                bufferScope.aliases.contains(_messageBufferAlias(messageId))));
    if (!holdsForm && _cancelUnownedForm(map, ackFn)) return;
    if (bufferScope != null) {
      _bufferChatEvent(bufferScope, map, ackFn);
    }
  }

  /// Passes a `chat:handoff` event to [chatHandoffHandler] and answers a call
  /// with its reply: always exactly once, and as unsupported or failed when
  /// there is no handler or it throws.
  void _handleChatHandoff(
    String? chatId,
    String? messageId,
    Object? data,
    void Function(dynamic response)? ack,
  ) {
    final handler = _chatHandoffHandler;
    Future<Map<String, dynamic>> run() async {
      if (handler == null) return ChatHandoffRefusal.unsupported.reply;
      try {
        return await handler(chatId: chatId, messageId: messageId, data: data);
      } catch (_) {
        return ChatHandoffRefusal.failed.reply;
      }
    }

    unawaited(run().then((reply) => ack?.call(reply)));
  }

  /// Answers an `execute:tool` call for a direct tool server.
  ///
  /// Only the session the server addressed may run it, as in the reference
  /// client, and only for a chat completion this session sent with that server
  /// in it: a call for any other chat, message or server is refused rather than
  /// trusted because the connection happens to be configured. A call id that is
  /// already running is ignored and one that already ran is answered again as
  /// before, so a redelivery cannot run it twice. Every call this session does
  /// take is
  /// answered exactly once and in bounded time, on the connection that received
  /// it: an executor that is missing, throws or hangs becomes an error reply
  /// instead of a server left waiting, and a call that timed out can no longer
  /// start work.
  void _handleExecuteTool(
    Map event,
    String? chatId,
    String? messageId,
    void Function(dynamic response)? ack,
  ) {
    final data = event['data'];
    if (data is! Map) return;
    final call = Map<String, dynamic>.from(data);
    final session = sessionId;
    if (session == null || call['session_id']?.toString() != session) return;
    if (ack == null) return;

    // The reference client sends the `[data, headers]` pair as one wire
    // argument. The socket's ack callback spreads a list into separate
    // arguments, so the pair needs one level around it.
    void answer(Object? reply) => ack(reply is List ? <Object?>[reply] : reply);

    final callId = call['id']?.toString();
    final callKey = callId == null ? null : '$session\u0000$callId';
    if (callKey != null) {
      // A call that already ran is answered again, never run again: a
      // redelivery with a fresh ack id is still one side effect.
      if (_completedToolCalls.containsKey(callKey)) {
        answer(_completedToolCalls[callKey]);
        return;
      }
      if (_toolCallsInFlight.containsKey(callKey)) return;
    }

    final admitted = _toolAdmissions.admittedFor(
      chatId: chatId,
      messageId: messageId,
      sessionId: session,
    );
    if (admitted.isEmpty) {
      answer(const <String, dynamic>{'error': 'Tool Server Not Found'});
      return;
    }

    // What the executor may still do for this call. Ended when the call is
    // answered, times out or loses its connection: `Future.timeout` gives up
    // on the executor without stopping it, so it has to ask before it starts
    // anything that cannot be taken back.
    final scope = _ToolCallScope();
    bool isActive() => scope.active && !_disposed && sessionId == session;
    if (callKey != null) _toolCallsInFlight[callKey] = scope;

    final handler = _toolExecutionHandler;
    Future<Object?> run() async {
      if (handler == null) {
        return const <String, dynamic>{
          'error': 'Tool execution is not available in this session.',
        };
      }
      try {
        return await handler(
          <String, dynamic>{
            ...call,
            'chat_id': chatId,
            'message_id': messageId,
          },
          admitted: admitted,
          isActive: isActive,
        ).timeout(toolExecutionTimeout);
      } catch (_) {
        return const <String, dynamic>{'error': 'The tool call failed.'};
      }
    }

    unawaited(
      run().then((reply) {
        scope.active = false;
        if (callKey != null) {
          _toolCallsInFlight.remove(callKey);
          _rememberCompletedToolCall(callKey, reply);
        }
        // A reply for a connection that has since gone belongs to nobody: its
        // ack id means something else on the new one.
        if (_disposed || sessionId != session) return;
        answer(reply);
      }),
    );
  }

  /// Keeps what a finished call answered, within a small bound, so the same
  /// call arriving again is answered the same way without running again. A
  /// reply too large to keep is answered with an error instead.
  void _rememberCompletedToolCall(String callKey, Object? reply) {
    Object? kept;
    try {
      kept = jsonEncode(reply).length <= maxCompletedToolReplyChars
          ? reply
          : const <String, dynamic>{
              'error':
                  'The tool call already ran; its result is too large to '
                  'send again.',
            };
    } catch (_) {
      kept = const <String, dynamic>{'error': 'The tool call already ran.'};
    }
    _completedToolCalls[callKey] = kept;
    while (_completedToolCalls.length > maxCompletedToolCalls) {
      _completedToolCalls.remove(_completedToolCalls.keys.first);
    }
  }

  void _bufferChatEvent(
    _BufferedChatEventScope scope,
    Map<String, dynamic> event,
    void Function(dynamic)? ack,
  ) {
    final remainingScopeBytes = math.max(
      0,
      maxBufferedBytesPerScope - scope.estimatedBytes,
    );
    final estimatedBytes = _estimateRetainedPayloadBytes(
      event,
      // Measure far enough to classify the independent per-event and
      // per-scope bounds correctly even if their constants change relative to
      // one another.
      stopAfter: math.max(maxBufferedEventBytes, remainingScopeBytes),
    );
    if (estimatedBytes > maxBufferedEventBytes) {
      _dropBufferScope(
        scope,
        SocketReplayGapReason.eventTooLarge,
        eventCount: scope.events.length + 1,
        estimatedBytes: scope.estimatedBytes + estimatedBytes,
      );
      _cancelUnownedForm(event, ack);
      return;
    }
    if (scope.events.length >= maxBufferedEventsPerScope) {
      _dropBufferScope(
        scope,
        SocketReplayGapReason.eventLimit,
        eventCount: scope.events.length + 1,
        estimatedBytes: scope.estimatedBytes + estimatedBytes,
      );
      _cancelUnownedForm(event, ack);
      return;
    }
    if (scope.estimatedBytes + estimatedBytes > maxBufferedBytesPerScope) {
      _dropBufferScope(
        scope,
        SocketReplayGapReason.byteLimit,
        eventCount: scope.events.length + 1,
        estimatedBytes: scope.estimatedBytes + estimatedBytes,
      );
      _cancelUnownedForm(event, ack);
      return;
    }
    scope.events.add((Map<String, dynamic>.from(event), ack));
    scope.estimatedBytes += estimatedBytes;
  }

  int _estimateRetainedPayloadBytes(Object? value, {required int stopAfter}) {
    var total = 0;
    var visitedNodes = 0;
    final visited = HashSet<Object>.identity();

    void add(int bytes) {
      if (total > stopAfter) return;
      total += bytes;
    }

    void visit(Object? current, int depth) {
      if (total > stopAfter) return;
      visitedNodes += 1;
      if (visitedNodes > 100000 || depth > 64) {
        total = stopAfter + 1;
        return;
      }
      if (current == null) {
        add(4);
        return;
      }
      if (current is bool || current is num) {
        add(8);
        return;
      }
      if (current is String) {
        add(16 + current.length * 2);
        return;
      }
      if (current is Uint8List) {
        add(24 + current.lengthInBytes);
        return;
      }
      if (current is ByteBuffer) {
        add(24 + current.lengthInBytes);
        return;
      }
      if (current is Map) {
        if (!visited.add(current)) return;
        add(48 + current.length * 16);
        for (final entry in current.entries) {
          visit(entry.key, depth + 1);
          visit(entry.value, depth + 1);
          if (total > stopAfter) return;
        }
        return;
      }
      if (current is Iterable) {
        if (!visited.add(current)) return;
        add(32);
        for (final item in current) {
          add(8);
          visit(item, depth + 1);
          if (total > stopAfter) return;
        }
        return;
      }
      add(64);
    }

    visit(value, 0);
    return total;
  }

  @visibleForTesting
  void debugHandleChatEvent(dynamic data, [dynamic ack]) {
    _handleChatEvent(data, ack);
  }

  @visibleForTesting
  int get debugBufferedScopeCount => _bufferScopes.length;

  @visibleForTesting
  int get debugReplayGapCount => _replayGapTombstones.length;

  void _handleChannelEvent(dynamic data, [dynamic ack]) {
    // Same List/ack extraction as _handleChatEvent
    dynamic effectiveAck = ack;
    dynamic effectiveData = data;
    if (data is List && data.isNotEmpty) {
      if (data.last is Function) {
        effectiveAck ??= data.last;
        effectiveData = data.length == 2
            ? data.first
            : data.sublist(0, data.length - 1);
      }
    }

    final map = _coerceToMap(effectiveData);
    if (map == null) return;

    final ackFn = _wrapAck(effectiveAck);
    final sessionId = _extractSessionId(map);
    final chatId = _extractConversationId(map);
    final channelId = _extractChannelId(map);

    for (final registration in List<_ChannelEventRegistration>.from(
      _channelEventHandlers.values,
    )) {
      if (!_shouldDeliver(
        registration.conversationId,
        registration.sessionId,
        null,
        chatId,
        sessionId,
        null,
        registration.requireFocus,
        incomingChannelId: channelId,
      )) {
        continue;
      }

      try {
        registration.handler(map, ackFn);
      } catch (_) {}
    }
  }

  void _handleAppEvent(dynamic data, [dynamic ack]) {
    final payload = data is List && data.isNotEmpty ? data.first : data;
    final map = _coerceToMap(payload);
    if (map == null) return;
    for (final handler in List<SocketAppEventHandler>.from(
      _appEventHandlers.values,
    )) {
      try {
        handler(map);
      } catch (error, stackTrace) {
        DebugLogger.error(
          'app-event-handler-failed',
          scope: 'socket/app',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }

  @visibleForTesting
  void debugHandleAppEvent(dynamic data) => _handleAppEvent(data);

  bool _shouldDeliver(
    String? registeredConversationId,
    String? registeredSessionId,
    String? registeredMessageId,
    String? incomingConversationId,
    String? incomingSessionId,
    String? incomingMessageId,
    bool requireFocus, {
    String? incomingChannelId,
  }) {
    final matchesConversation =
        registeredConversationId == null ||
        (incomingConversationId != null &&
            registeredConversationId == incomingConversationId) ||
        (incomingChannelId != null &&
            registeredConversationId == incomingChannelId);
    final matchesSession =
        registeredSessionId != null &&
        incomingSessionId != null &&
        registeredSessionId == incomingSessionId;
    final matchesMessage =
        registeredMessageId != null &&
        incomingMessageId != null &&
        registeredMessageId == incomingMessageId;

    // Must match either conversation, session, or message to be considered.
    if (!matchesConversation && !matchesSession && !matchesMessage) {
      return false;
    }

    // If no focus requirement, always deliver
    if (!requireFocus) {
      return true;
    }

    // Session-targeted messages always bypass focus check (critical for
    // background streaming - done/delta events must arrive even when backgrounded)
    if (matchesSession) {
      return true;
    }

    if (matchesMessage) {
      return true;
    }

    // FIX for issue #172: If conversation matches (even without session match),
    // still deliver when app is in foreground. This handles socket reconnection
    // where session_id changes but chat_id stays the same.
    if (matchesConversation && registeredConversationId != null) {
      return _isAppForeground;
    }

    return _isAppForeground;
  }

  Map<String, dynamic>? _coerceToMap(dynamic data) {
    if (data is Map<String, dynamic>) {
      return data;
    }
    if (data is Map) {
      return Map<String, dynamic>.from(data);
    }
    // socket.io may wrap event data in a List (e.g. from sio.call() or
    // when the server emits multiple arguments). Extract the first Map.
    if (data is List && data.isNotEmpty) {
      final first = data.first;
      if (first is Map<String, dynamic>) return first;
      if (first is Map) return Map<String, dynamic>.from(first);
    }
    return null;
  }

  void Function(dynamic response)? _wrapAck(dynamic ack) {
    if (ack is! Function) return null;
    return (dynamic payload) {
      try {
        // The library's takes one argument, whatever there is to say: null goes
        // out as no argument, a list as its elements.
        ack(payload);
      } catch (error) {
        // Unsaid, the server would wait for ever, and nobody would know why.
        // The error's text can hold the answer.
        DebugLogger.error(
          'ack-failed',
          scope: 'socket/ack',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
    };
  }

  String? _extractSessionId(Map<String, dynamic> event) {
    String? candidate;

    if (event['session_id'] != null) {
      candidate = event['session_id'].toString();
    }

    final data = event['data'];
    if (data is Map) {
      if (candidate == null && data['session_id'] != null) {
        candidate = data['session_id'].toString();
      }
      if (candidate == null && data['sessionId'] != null) {
        candidate = data['sessionId'].toString();
      }
      final inner = data['data'];
      if (inner is Map) {
        if (candidate == null && inner['session_id'] != null) {
          candidate = inner['session_id'].toString();
        }
        if (candidate == null && inner['sessionId'] != null) {
          candidate = inner['sessionId'].toString();
        }
      }
    }

    return candidate;
  }

  String? _extractChannelId(Map<String, dynamic> event) {
    String? candidate;

    if (event['channel_id'] != null) {
      candidate = event['channel_id'].toString();
    }
    if (candidate == null && event['channelId'] != null) {
      candidate = event['channelId'].toString();
    }

    final data = event['data'];
    if (data is Map) {
      if (candidate == null && data['channel_id'] != null) {
        candidate = data['channel_id'].toString();
      }
      if (candidate == null && data['channelId'] != null) {
        candidate = data['channelId'].toString();
      }
      final inner = data['data'];
      if (inner is Map) {
        if (candidate == null && inner['channel_id'] != null) {
          candidate = inner['channel_id'].toString();
        }
        if (candidate == null && inner['channelId'] != null) {
          candidate = inner['channelId'].toString();
        }
      }
    }

    return candidate;
  }

  String? _extractMessageId(Map<String, dynamic> event) {
    String? candidate;

    if (event['message_id'] != null) {
      candidate = event['message_id'].toString();
    }
    if (candidate == null && event['messageId'] != null) {
      candidate = event['messageId'].toString();
    }

    final data = event['data'];
    if (data is Map) {
      if (candidate == null && data['message_id'] != null) {
        candidate = data['message_id'].toString();
      }
      if (candidate == null && data['messageId'] != null) {
        candidate = data['messageId'].toString();
      }
      final inner = data['data'];
      if (inner is Map) {
        if (candidate == null && inner['message_id'] != null) {
          candidate = inner['message_id'].toString();
        }
        if (candidate == null && inner['messageId'] != null) {
          candidate = inner['messageId'].toString();
        }
      }
    }

    return candidate;
  }

  String? _extractConversationId(Map<String, dynamic> event) {
    String? candidate;

    if (event['chat_id'] != null) {
      candidate = event['chat_id'].toString();
    }
    if (candidate == null && event['chatId'] != null) {
      candidate = event['chatId'].toString();
    }

    final data = event['data'];
    if (data is Map) {
      if (candidate == null && data['chat_id'] != null) {
        candidate = data['chat_id'].toString();
      }
      if (candidate == null && data['chatId'] != null) {
        candidate = data['chatId'].toString();
      }
      final inner = data['data'];
      if (inner is Map) {
        if (candidate == null && inner['chat_id'] != null) {
          candidate = inner['chat_id'].toString();
        }
        if (candidate == null && inner['chatId'] != null) {
          candidate = inner['chatId'].toString();
        }
      }
    }

    return candidate;
  }

  String _nextHandlerId() {
    _handlerSeed += 1;
    return _handlerSeed.toString();
  }
}

class SocketEventSubscription {
  SocketEventSubscription(this._dispose, {this.handlerId});

  final void Function() _dispose;
  final String? handlerId;
  bool _isDisposed = false;

  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _dispose();
  }
}

class SocketBackgroundActivityLease {
  SocketBackgroundActivityLease._(this._release);
  SocketBackgroundActivityLease.forTesting(this._release);

  final void Function() _release;
  bool _isReleased = false;

  void dispose() {
    if (_isReleased) return;
    _isReleased = true;
    _release();
  }
}

class _ChatEventRegistration {
  _ChatEventRegistration({
    required this.id,
    required this.handler,
    this.conversationId,
    this.sessionId,
    this.messageId,
    this.requireFocus = true,
  });

  final String id;
  final String? conversationId;
  final String? sessionId;
  final String? messageId;
  final bool requireFocus;
  final SocketChatEventHandler handler;
}

class _ChannelEventRegistration {
  _ChannelEventRegistration({
    required this.id,
    required this.handler,
    this.conversationId,
    this.sessionId,
    this.requireFocus = true,
  });

  final String id;
  final String? conversationId;
  final String? sessionId;
  final bool requireFocus;
  final SocketChannelEventHandler handler;
}

/// Whether one `execute:tool` call may still start work. Ended when the call is
/// answered, times out or loses its connection.
class _ToolCallScope {
  bool active = true;
}

/// The headers of a WebSocket handshake with an Open WebUI server: the
/// session's bearer token, if any, and the server's custom headers, except
/// those the handshake or the runtime owns.
Map<String, String> openWebUiWebSocketHeaders(
  ServerConfig serverConfig, {
  String? authToken,
}) {
  final headers = <String, String>{
    ConduitUserAgent.headerName: ConduitUserAgent.value,
  };
  if (authToken != null && authToken.isNotEmpty) {
    headers['Authorization'] = 'Bearer $authToken';
  }
  const reserved = {
    'authorization',
    'content-type',
    'accept',
    // Socket/WebSocket reserved or managed by client/runtime
    'host',
    'origin',
    'connection',
    'upgrade',
    'sec-websocket-key',
    'sec-websocket-version',
    'sec-websocket-extensions',
    'sec-websocket-protocol',
    'user-agent',
  };
  serverConfig.customHeaders.forEach((key, value) {
    if (!reserved.contains(key.toLowerCase()) && value.isNotEmpty) {
      headers[key] = value;
    }
  });
  return headers;
}
