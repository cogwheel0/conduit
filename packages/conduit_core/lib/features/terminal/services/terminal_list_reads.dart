import 'package:dio/dio.dart';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/services/api_service.dart';

import '../models/terminal_models.dart';

typedef _Read = ({
  ApiAuthSnapshot session,
  Future<List<TerminalServerInfo>> answer,
});

/// The reads of the account's terminals, one at a time for a session. Who
/// asks while one is under way shares the next, which begins as that one
/// ends: what made them ask may have changed since it began. Nothing is kept
/// once it has answered, and a read that fails fails all who share it.
final class TerminalListReads {
  TerminalListReads(this._api, this._list);

  final ApiService _api;
  final Future<List<TerminalServerInfo>> Function(ApiAuthSnapshot session)
  _list;
  _Read? _underWay;
  _Read? _next;

  Future<List<TerminalServerInfo>> ask() {
    final session = _api.captureAuthSnapshot();
    // First: as a read ends, there is none under way before the next begins.
    if (_next case final next? when _isInUse(next.session)) return next.answer;
    final underWay = _underWay;
    if (underWay == null || !_isInUse(underWay.session)) return _begin(session);
    final answer = underWay.answer
        .then<void>((_) {}, onError: (Object _) {})
        .then((_) {
          if (!_isInUse(session)) {
            throw DioException.requestCancelled(
              requestOptions: RequestOptions(),
              reason: 'Another session is in use than the one that asked.',
            );
          }
          _next = null;
          return _begin(session);
        });
    _next = (session: session, answer: answer);
    return answer;
  }

  bool _isInUse(ApiAuthSnapshot session) => _api.authSnapshotIsCurrent(session);

  Future<List<TerminalServerInfo>> _begin(ApiAuthSnapshot session) {
    late final Future<List<TerminalServerInfo>> answer;
    answer = _list(session).whenComplete(() {
      if (identical(_underWay?.answer, answer)) _underWay = null;
    });
    _underWay = (session: session, answer: answer);
    return answer;
  }
}
