part of 'socket_service.dart';

// An MCP server's forms on the socket: one no handler takes, and the
// server's end of one a held form waits for.
extension _SocketForms on SocketService {
  /// Signs this connection in (`user-join`), when it has a token, and keeps
  /// who Open WebUI says that is. Its answer may come after other events.
  void _signIn() {
    final token = _authToken;
    final socket = _socket;
    if (socket == null || token == null || token.isEmpty) return;
    socket.emitWithAck(
      'user-join',
      <String, dynamic>{
        'auth': <String, dynamic>{'token': token},
      },
      ack: ([dynamic reply]) {
        if (!identical(socket, _socket)) return;
        final user = reply is List && reply.isNotEmpty ? reply.first : reply;
        final id = user is Map ? user['id'] : null;
        if (id is String && id.isNotEmpty) _signedInUserId = id;
      },
    );
  }

  /// A copy Open WebUI sends a chat's room (`shared: true`) of an event of
  /// the signed-in person's own, which already came in their own room. The
  /// web client drops these too, all but `chat:messages`.
  bool _isOwnSharedCopy(Map<String, dynamic> map) {
    final me = _signedInUserId;
    if (me == null || map['shared'] != true || map['user_id'] != me) {
      return false;
    }
    final data = map['data'];
    return !(data is Map && data['type'] == 'chat:messages');
  }

  /// Answers `cancel` to an MCP form for this session that no handler has
  /// taken, and marks it taken so that it is answered once. Whether it was.
  bool _cancelUnownedForm(
    Map<String, dynamic> event,
    void Function(dynamic)? ack,
  ) {
    final data = event['data'];
    if (ack == null ||
        data is! Map ||
        data['type'] != 'request:elicitation' ||
        SocketService.interactionTaken(event)) {
      return false;
    }
    final session = _extractSessionId(event);
    if (session != null && session != sessionId) return false;
    SocketService.markInteractionTaken(event);
    ack(const <String, dynamic>{'action': 'cancel'});
    return true;
  }

  void _cancelUnownedForms(
    Iterable<(Map<String, dynamic>, void Function(dynamic)?)> events,
  ) {
    for (final (event, ack) in events) {
      _cancelUnownedForm(event, ack);
    }
  }

  /// Tells whoever waits for it that the server ended the interactive
  /// request [event] (`request:interaction:done`) names.
  void _endInteraction(Object? event) {
    final done = event is Map ? event['data'] : null;
    final id = done is Map ? done['interaction_id'] : null;
    if (id is! String) return;
    for (final ended in [...?_interactionEnds.remove(id)]) {
      ended();
    }
  }

  /// The connection went (it dropped, or this service was replaced): every
  /// request the server waits on here has ended. Open WebUI waits for this
  /// session only, and gives up once it goes; an answer sent later, over a
  /// new connection, reaches nothing. That includes a request a send still
  /// buffers for its stream (one asked with an acknowledgement), which is
  /// dropped; the rest of the buffer stays for the stream to replay.
  void _endAllInteractions() {
    for (final scope in _bufferScopes) {
      scope.events.removeWhere((event) {
        if (event.$2 == null) return false;
        // Its room back: an event admitted is within the per-event bound,
        // so this is what it was counted as.
        scope.estimatedBytes = math.max(
          0,
          scope.estimatedBytes -
              _estimateRetainedPayloadBytes(
                event.$1,
                stopAfter: SocketService.maxBufferedEventBytes,
              ),
        );
        return true;
      });
    }
    final waiting = [for (final ends in _interactionEnds.values) ...ends];
    _interactionEnds.clear();
    for (final ended in waiting) {
      ended();
    }
  }
}

/// The server's end of an interactive request, heard on the socket.
extension SocketInteractionDone on SocketService {
  /// Calls [ended] once the server says its interactive request
  /// [interactionId] is over (`request:interaction:done`), whichever chat is
  /// open and whether or not a stream follows it: an MCP form kept while
  /// the person is in another chat. Also once this connection drops or the
  /// service is disposed, which ends the request for the server too. The
  /// returned function stops listening.
  void Function() onInteractionDone(
    String interactionId,
    void Function() ended,
  ) {
    final listeners = _interactionEnds.putIfAbsent(
      interactionId,
      () => <void Function()>{},
    );
    listeners.add(ended);
    return () {
      listeners.remove(ended);
      if (listeners.isEmpty &&
          identical(_interactionEnds[interactionId], listeners)) {
        _interactionEnds.remove(interactionId);
      }
    };
  }
}
