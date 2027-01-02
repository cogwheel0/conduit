import 'dart:async';

import 'package:conduit_core/providers/app_providers.dart'
    show socketServiceProvider;
import 'package:conduit_core/services/socket_service.dart' show SocketService;
import 'package:riverpod/riverpod.dart';

extension Connected on ProviderContainer {
  /// Completes once the app is connected to the server in use. What a server says
  /// on the socket it says only once, to whoever is connected by then.
  Future<void> connected() async {
    final done = Completer<void>();
    StreamSubscription<void>? health;
    void look(SocketService? socket) {
      if (socket != null && socket.isConnected && !done.isCompleted) {
        done.complete();
      }
    }

    final watch = listen(socketServiceProvider, (_, socket) {
      health?.cancel();
      health = socket?.healthStream.listen((_) => look(socket));
      look(socket);
    }, fireImmediately: true);
    await done.future;
    watch.close();
    await health?.cancel();
  }
}
