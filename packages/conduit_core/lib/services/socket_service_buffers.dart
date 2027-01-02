part of 'socket_service.dart';

final class _BufferedChatEventScope {
  _BufferedChatEventScope({required this.createdAt});

  final DateTime createdAt;
  final aliases = <String>{};
  final events = <(Map<String, dynamic>, void Function(dynamic)?)>[];
  int estimatedBytes = 0;
}

final class _SocketReplayGapTombstone {
  const _SocketReplayGapTombstone({
    required this.aliases,
    required this.reason,
  });

  final Set<String> aliases;
  final SocketReplayGapReason reason;
}

final class _BufferedChatReplay {
  const _BufferedChatReplay({this.events = const [], this.gapReason});

  final List<(Map<String, dynamic>, void Function(dynamic)?)> events;
  final SocketReplayGapReason? gapReason;
}
