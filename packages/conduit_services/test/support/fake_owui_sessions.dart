part of 'fake_owui_auth_server.dart';

/// Open WebUI 0.14.2's sessions, as far as a sign-in and its renewal need them:
/// every access token names its session, and a refresh token brings the next.
final class FakeOwuiSessionRoutes {
  /// Whether password sign-ins are given such sessions.
  bool enabled = false;

  final _emails = <String, String>{};

  /// Ends every session given: none is renewed any more.
  void endAll() => _emails.clear();
  var _count = 0;

  String _access(FakeOwuiAuthServer owui, String email, String session) {
    final now = clock.now().millisecondsSinceEpoch ~/ 1000;
    final token = _token({
      'typ': 'session',
      'id': owui._users[email]!.id,
      'sid': session,
      'iat': now,
      'exp': now + 900,
      'jti': 'access-${++_count}',
    });
    owui._tokens[token] = email;
    return token;
  }

  String _signIn(FakeOwuiAuthServer owui, String email) {
    final session = 'session-${++_count}';
    _emails[session] = email;
    return _access(owui, email, session);
  }

  Map<String, dynamic> _credentials(
    FakeOwuiAuthServer owui,
    String email,
    String session,
  ) {
    final now = clock.now().millisecondsSinceEpoch ~/ 1000;
    return <String, dynamic>{
      'session_id': session,
      'token': _access(owui, email, session),
      'token_type': 'Bearer',
      'expires_at': now + 900,
      'refresh_token': _token({
        'typ': 'refresh',
        'id': owui._users[email]!.id,
        'sid': session,
        'jti': 'refresh-${++_count}',
        'exp': now + 86400,
      }),
      'refresh_expires_at': now + 86400,
    };
  }

  String _token(Map<String, Object?> claims) {
    final body = base64Url
        .encode(utf8.encode(jsonEncode(claims)))
        .replaceAll('=', '');
    return 'eyJhbGciOiJIUzI1NiJ9.$body.signature';
  }

  /// The answer for the session routes, or null for any other.
  Map<String, dynamic>? _answer(
    FakeOwuiAuthServer owui,
    String path, {
    required String? email,
    required Map<String, dynamic> body,
  }) {
    if (path == '/api/v1/auths/sessions' && email != null) {
      final session = 'session-${++_count}';
      _emails[session] = email;
      return _credentials(owui, email, session);
    }
    if (path == '/api/v1/auths/sessions/refresh') {
      final claims = jsonDecode(
        utf8.decode(
          base64Url.decode(
            base64Url.normalize((body['refresh_token'] as String).split('.')[1]),
          ),
        ),
      ) as Map;
      final session = claims['sid'] as String;
      final owner = _emails[session];
      return owner == null ? null : _credentials(owui, owner, session);
    }
    return null;
  }
}
