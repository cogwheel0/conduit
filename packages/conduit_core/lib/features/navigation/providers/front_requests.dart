import 'package:riverpod/riverpod.dart';

/// Decides which of the things asked for from outside the app comes to the
/// front: the newest, whichever way it came.
final frontRequestsProvider = Provider<FrontRequests>((_) => FrontRequests());

final class FrontRequests {
  int _sharesComing = 0;
  int _asked = 0;
  FrontRequest? _newest;

  /// Asks now. [choice] is what the user has chosen to see, as it changes when
  /// they choose another chat.
  FrontRequest ask([Object? Function()? choice]) =>
      _newest = FrontRequest._(this, ++_asked, choice);

  /// Whether something shared is on its way into its new chat. It is never
  /// dropped, so what was asked for after it waits and comes up over it.
  bool get sharesComing => _sharesComing > 0;

  /// Before the app itself opens a chat, for a share or another request; to be
  /// called once it has. What waits meanwhile takes that for no choice of the
  /// user's, and one made before still counts.
  void Function() moving() {
    final waiting = _newest;
    final stood = waiting?.stands ?? false;
    return () {
      if (stood || !identical(waiting, _newest)) {
        _newest?.choiceCountsFromHere();
      }
    };
  }

  /// Something shared sets out for its new chat; to be called once it is there.
  void Function() shareComes() {
    _sharesComing++;
    return () => _sharesComing--;
  }
}

/// One thing asked for. Whoever acts on it asks again right before each effect:
/// anything waited for can bring a newer one.
final class FrontRequest {
  FrontRequest._(this._all, this._number, this._choice)
    : _chosen = _choice?.call();

  final FrontRequests _all;
  final int _number;
  final Object? Function()? _choice;
  Object? _chosen;

  bool get isNewest => _number == _all._asked;

  /// Whether it is still wanted: the newest, and the user has not chosen
  /// something else to see since.
  bool get stands => isNewest && _choice?.call() == _chosen;

  /// Forgets the choices so far: its own effect, say, is none of the user's.
  void choiceCountsFromHere() => _chosen = _choice?.call();
}
