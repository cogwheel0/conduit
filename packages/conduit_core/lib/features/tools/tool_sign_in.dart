import 'package:clock/clock.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/auth/openwebui_web_sign_in.dart';

/// Signing in to a tool of an Open WebUI server that wants a sign-in of the
/// user's own (an MCP server with OAuth 2.1).
///
/// Conduit makes both requests to the server itself, with the account's own
/// client: the one that starts the sign-in, and the callback that ends it. A
/// web view only shows the tool's sign-in site between them, and hands back
/// the navigation to the callback instead of loading it. So nothing of the
/// account -- its token, its headers, the server's session cookie -- is ever
/// in the page.

/// The MCP server a tool id names (`server:mcp:<id>`), as Open WebUI's web
/// app reads it; null for any other tool.
String? toolSignInServerId(String toolId) {
  if (!toolId.startsWith('server:mcp:')) return null;
  final id = toolId.substring(toolId.lastIndexOf(':') + 1);
  return id.isEmpty ? null : id;
}

/// What the server answered to the start of a tool's sign-in.
@immutable
final class ToolSignInStart {
  const ToolSignInStart._({
    required this.signInUrl,
    required this.callback,
    required this.state,
    required this.cookie,
  });

  /// Reads the redirect (status, `Location`, `Set-Cookie`) a request to
  /// [from] was answered with. Null when it is not Open WebUI sending the
  /// user to a sign-in site for [serverId]'s callback: no session cookie of
  /// the server's, no absolute http(s) address, or another callback. The
  /// callback's host is not checked: the server's public address can be
  /// another than the one in use.
  static ToolSignInStart? fromRedirect({
    required String serverId,
    required Uri from,
    required int status,
    required List<String>? locations,
    required List<String>? cookies,
  }) {
    if (status < 300 || status >= 400 || locations?.length != 1) return null;
    final cookie = [
      for (final header in cookies ?? const <String>[])
        if (_sessionCookie.hasMatch(header)) header.split(';').first.trim(),
    ].lastOrNull;
    if (cookie == null) return null;
    try {
      final signIn = from.resolve(locations!.single.trim());
      final query = signIn.queryParametersAll;
      final states = query['state'];
      final callbacks = query['redirect_uri'];
      if (!_isWebAddress(signIn) ||
          states?.length != 1 ||
          states!.single.isEmpty ||
          callbacks?.length != 1) {
        return null;
      }
      final callback = Uri.parse(callbacks!.single);
      if (!_isWebAddress(callback) ||
          !Uri.decodeFull(
            callback.path,
          ).endsWith('/oauth/clients/mcp:$serverId/callback')) {
        return null;
      }
      return ToolSignInStart._(
        signInUrl: signIn,
        callback: Uri(
          scheme: callback.scheme,
          host: callback.host,
          port: callback.hasPort ? callback.port : null,
          path: callback.path,
        ).toString(),
        state: states.single,
        cookie: cookie,
      );
    } on FormatException {
      return null;
    } on ArgumentError {
      return null; // A malformed escape in the address.
    }
  }

  static final _sessionCookie = RegExp(r'^(owui|oui)-session=[^;\s]+');

  static bool _isWebAddress(Uri uri) =>
      (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty;

  /// The first page of the tool's sign-in site.
  final Uri signInUrl;

  /// The address the site sends the page to when it is done, without a query.
  final String callback;
  final String state;

  /// `name=value` of the server's session the sign-in was begun under.
  final String cookie;

  @override
  String toString() => 'ToolSignInStart(<redacted>)';
}

/// Why a tool's sign-in did not finish.
enum ToolSignInFailure {
  /// The user, or the tool's site, said no.
  declined,

  /// The server can't start a sign-in to this tool, or names an address no
  /// page may open: for an administrator to look at.
  notSetUp,

  /// No sign-in was waiting for this callback: it ran out of time (10
  /// minutes), was used, ended or replaced.
  expired,

  /// Another account, or another session of it, is in use now.
  superseded,

  /// Anything else: the server says the user is still not signed in.
  notFinished,
}

final class ToolSignInException implements Exception {
  const ToolSignInException(this.failure);

  final ToolSignInFailure failure;

  @override
  String toString() => 'ToolSignInException(${failure.name})';
}

/// A sign-in waiting for its callback. In memory only: it goes, with the
/// cookie it holds, when the page does.
final class ToolSignInRequest {
  ToolSignInRequest(this.toolId, this.serverId, this.start)
    : expiresAt = clock.now().add(openWebUiWebSignInLifetime);

  final String toolId;
  final String serverId;
  final ToolSignInStart start;
  final DateTime expiresAt;

  bool get expired => !clock.now().isBefore(expiresAt);

  /// The query of [callbackUrl] when it is this request's callback: the
  /// address the page was sent to, with the state the server made for it.
  /// Null for anything else, another request's callback included.
  Map<String, List<String>>? answerIn(String callbackUrl) {
    if (classifyToolSignInNavigation(
          callbackUrl,
          callback: start.callback,
          signInUrl: start.signInUrl.toString(),
        ) !=
        WebSignInNavigation.callback) {
      return null;
    }
    final uri = Uri.parse(callbackUrl.trim());
    try {
      final query = uri.queryParametersAll;
      final states = query['state'];
      return uri.userInfo.isEmpty &&
              states?.length == 1 &&
              constantTimeEquals(states!.single, start.state)
          ? query
          : null;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null; // A malformed escape.
    }
  }

  /// Throws [ToolSignInException] unless the sign-in site said yes.
  static void requireCode(Map<String, List<String>> query) {
    if (query['error'] case final errors?) {
      throw ToolSignInException(
        errors.contains('access_denied')
            ? ToolSignInFailure.declined
            : ToolSignInFailure.notFinished,
      );
    }
    if (query['code']?.length != 1) {
      throw const ToolSignInException(ToolSignInFailure.notFinished);
    }
  }

  @override
  String toString() => 'ToolSignInRequest(<redacted>)';
}
