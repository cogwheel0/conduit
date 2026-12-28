import 'package:riverpod/riverpod.dart';

/// Decides which of the things asked for from outside the app comes to the
/// front: the newest, whichever way it came.
final frontRequestsProvider = Provider<FrontRequests>((_) => FrontRequests());

final class FrontRequests {
  int _newest = 0;
  int _sharesComing = 0;

  /// Asks now. [choice] is what the user has chosen to see, as it changes when
  /// they choose another chat.
  FrontRequest ask([Object? Function()? choice]) =>
      FrontRequest._(this, ++_newest, choice);

  /// Whether something shared is on its way into its new chat. It is never
  /// dropped, so what was asked for after it waits and comes up over it.
  bool get sharesComing => _sharesComing > 0;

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

  bool get isNewest => _number == _all._newest;

  /// Whether it is still wanted: the newest, and the user has not chosen
  /// something else to see since.
  bool get stands => isNewest && _choice?.call() == _chosen;

  /// Forgets the choices so far: its own effect, say, is none of the user's.
  void choiceCountsFromHere() => _chosen = _choice?.call();
}
