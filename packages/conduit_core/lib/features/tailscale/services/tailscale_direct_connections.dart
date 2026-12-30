import 'dart:async';
import 'dart:io';

/// The connections this process has open, or is making, straight to a host
/// rather than through the node: whatever runs over one, an answer, a socket
/// or a transfer, goes on when a setting changes unless it is ended here.
final class TailscaleDirectConnections {
  final Set<TailscaleDirectConnection> _open = {};

  /// Those still open that [test] picks by the address they were made for.
  List<TailscaleDirectConnection> where(bool Function(Uri uri) test) {
    _open.removeWhere((connection) => connection._isOver);
    return [
      for (final connection in _open)
        if (test(connection.uri)) connection,
    ];
  }

  void endAll() {
    for (final connection in where((_) => true)) {
      connection.end();
    }
  }

  /// Makes one to [uri] with [connect], as an [HttpClient.connectionFactory]
  /// does.
  Future<ConnectionTask<Socket>> open(
    Uri uri,
    Future<ConnectionTask<Socket>> Function() connect,
  ) async {
    _open.removeWhere((connection) => connection._isOver);
    final connection = TailscaleDirectConnection._(uri);
    _open.add(connection);
    try {
      return connection._follow(await connect());
    } catch (_) {
      _open.remove(connection);
      rethrow;
    }
  }
}

final class TailscaleDirectConnection {
  TailscaleDirectConnection._(this.uri);

  final Uri uri;
  final Completer<Socket> _made = Completer<Socket>();
  ConnectionTask<Socket>? _task;
  Socket? _socket;
  bool _ended = false;

  /// A socket's `done` does not complete each time it closes. Its own address
  /// is kept until it does, and is not asked of the system, which answers
  /// differently on each. No error may reach the connection that is opened.
  bool get _isOver {
    if (_ended) return true;
    try {
      _socket?.address;
      return false;
    } catch (_) {
      return true;
    }
  }

  ConnectionTask<Socket> _follow(ConnectionTask<Socket> task) {
    _task = task;
    task.socket.then(
      (socket) {
        // A handshake that ends after [end] leaves a socket nobody takes.
        if (_ended) return socket.destroy();
        _socket = socket;
        _made.complete(socket);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (_ended) return;
        _ended = true;
        _made.completeError(error, stackTrace);
      },
    );
    if (_ended) task.cancel();
    return ConnectionTask.fromSocket(_made.future, end);
  }

  /// Breaks it off at once, whatever runs over it.
  void end() {
    if (_ended) return;
    _ended = true;
    _task?.cancel();
    _socket?.destroy();
    if (!_made.isCompleted) {
      _made
        ..future.ignore()
        ..completeError(const SocketException('Connection ended'));
    }
  }
}
