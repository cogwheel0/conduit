import 'dart:async';

import 'package:conduit_core/auth/sign_in_failure.dart';

/// Whether Open WebUI still takes the session of one client.
///
/// A refused request can't tell: some of its routes word a missing right as
/// they word a dead token. So it only raises the question who is signed in,
/// which that client puts; the server's refusal there is the session's end, and
/// is reported by the client's interceptor as any is.
final class OpenWebUiSessionCheck {
  OpenWebUiSessionCheck(this._whoIsSignedIn);

  final Future<Object?> Function() _whoIsSignedIn;

  /// A server can refuse one address for good.
  static const _pauseAfterQuestion = Duration(seconds: 30);

  /// Whether the session is over; null without an answer.
  Future<bool?>? _question;
  Timer? _pause;
  bool _refusedSince = false;
  bool _closed = false;

  /// Asks because a request was refused: at once, or, refused while a question
  /// is out or in the pause after it, when that is over. The answer may be from
  /// before.
  void ask() {
    if (_question != null || _pause != null) {
      _refusedSince = true;
    } else {
      _put().ignore();
    }
  }

  /// Whether the server refuses the session itself, by a question put after
  /// this call. It waits for no pause: what was refused is told by the answer.
  /// All that ask while a question is out share the next one. False without an
  /// answer.
  Future<bool> isOver() async => await _askAnew() == true;

  /// Whether the server takes the session, asked as [isOver] is: what it
  /// refused then is a right the account lacks. False without an answer, too.
  Future<bool> isTaken() async => await _askAnew() == false;

  Future<bool?> _askAnew() async {
    await _question;
    return _put();
  }

  void close() {
    _closed = true;
    _pause?.cancel();
  }

  Future<bool?> _put() {
    if (_question case final question?) return question;
    if (_closed) return Future.value();
    _refusedSince = false;
    _pause?.cancel();
    _pause = Timer(_pauseAfterQuestion, () {
      _pause = null;
      if (_refusedSince) _put().ignore();
    });
    return _question = _answer().whenComplete(() {
      _question = null;
      // The pause ended before the answer came.
      if (_refusedSince && _pause == null) _put().ignore();
    });
  }

  Future<bool?> _answer() async {
    try {
      await _whoIsSignedIn();
      return false;
    } catch (error) {
      return isConfirmedAuthFailure(error) ? true : null;
    }
  }
}
