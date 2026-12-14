import 'dart:async';

/// The saved recordings a draft held when the native chat page sent it,
/// per send: the page's send goes through the protocol, so the composer
/// discards them the way its own send does, once the send was taken, and
/// keeps them when it was refused.
final class NativeSendRecordings {
  final _noted =
      <
        int,
        ({Future<List<String>> ids, Future<void> Function(String) discard})
      >{};

  /// Sends whose number was noted twice while pending: which answer is
  /// whose cannot be told, so none of them discards anything.
  final _clashed = <int>{};

  /// Send [send] starts with the draft's recordings [ids], which [discard]
  /// removes from the draft's own store.
  void note(
    int send,
    Future<List<String>> ids,
    Future<void> Function(String id) discard,
  ) {
    // A refused send never reads them: its failure must not go unheard.
    ids.ignore();
    if (_noted.remove(send) != null || _clashed.contains(send)) {
      _clashed.add(send);
      return;
    }
    _noted[send] = (ids: ids, discard: discard);
  }

  /// Send [send] was taken ([accepted]) or refused. False when a recording
  /// could not be read or discarded.
  Future<bool> settle(int send, {required bool accepted}) async {
    final noted = _noted.remove(send);
    if (noted == null) {
      _clashed.remove(send);
      return true;
    }
    if (!accepted) return true;
    try {
      for (final id in await noted.ids) {
        await noted.discard(id);
      }
      return true;
    } on Object {
      return false;
    }
  }
}
