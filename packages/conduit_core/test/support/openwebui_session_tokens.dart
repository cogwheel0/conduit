import 'dart:convert';

String _segment(Object? json) =>
    base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');

/// An Open WebUI 0.14.2 access token for [session], unsigned: what the
/// server issues at sign-in and at every renewal.
String sessionToken({
  required String user,
  required String session,
  int exp = 4102444800,
  String typ = 'session',
}) =>
    '${_segment({'alg': 'HS256', 'typ': 'JWT'})}.'
    '${_segment({'id': user, 'sid': session, 'typ': typ, 'exp': exp})}.'
    'signature';

/// A token from a server before 0.14.2: it names a user and no session.
String legacyToken({required String user, int exp = 4102444800}) =>
    '${_segment({'alg': 'HS256', 'typ': 'JWT'})}.'
    '${_segment({'id': user, 'exp': exp})}.'
    'signature';
