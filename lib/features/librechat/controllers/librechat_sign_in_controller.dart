import 'package:flutter/widgets.dart';

import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatRefusalText;
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_probe.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';

/// Where adding a LibreChat account stands.
enum LibreChatSignInStep {
  /// Asking for the server's address.
  server,

  /// The server answered; offering its ways to sign in.
  methods,

  /// Waiting for an authenticator or backup code.
  twoFactor,
}

/// Why a step could not go on, for the form to word.
enum LibreChatSignInIssue {
  invalidAddress,
  unreachable,
  notLibreChat,
  isOpenWebUi,
  rejected,
  invalidCode,
  expired,

  /// Google refuses sign-in inside an app's web view.
  googleUnsupported,

  /// A single sign-on page closed or failed before signing in.
  ssoUnfinished,

  /// Something else went wrong, such as saving the signed-in session.
  failed,

  /// Not sent: the server is set to Always use Tailscale, and Tailscale
  /// isn't connected.
  tailscaleAlwaysNotConnected,

  /// Not sent: the server is set to Always use Tailscale, which this build
  /// lacks.
  tailscaleAlwaysNotInBuild,

  /// Not sent: the server is set to Always use Tailscale, which has no route
  /// to its address.
  tailscaleAlwaysNoRoute,
  /// Not sent: a list of saved servers could not be read.
  savedServersUnread,
}

/// Saves a signed-in session as an account and returns it.
typedef LibreChatSaveSignedIn = Future<LibreChatAccount> Function({
  required LibreChatServer server,
  required LibreChatSession session,
  LibreChatServerInfo? info,
});

/// Drives adding a LibreChat account: the address, then a password (local
/// or LDAP, with two-step verification) or single sign-on, then saving.
class LibreChatSignInController extends ChangeNotifier {
  LibreChatSignInController({
    required LibreChatSaveSignedIn saveSignedIn,
    Future<LibreChatServer> Function(LibreChatServer asked)? asSaved,
    HttpClientAdapter? adapter,
  }) : _saveSignedIn = saveSignedIn,
       _asSaved = asSaved,
       _adapter = adapter;

  final LibreChatSaveSignedIn _saveSignedIn;

  /// A server with the settings saved accounts at its address reach it by, or
  /// as it is ([LibreChatRegistry.asSaved]): the sign-in saves the server it went
  /// to over the account's.
  final Future<LibreChatServer> Function(LibreChatServer asked)? _asSaved;
  final HttpClientAdapter? _adapter;

  final TextEditingController address = TextEditingController();
  final TextEditingController email = TextEditingController();
  final TextEditingController password = TextEditingController();
  final TextEditingController code = TextEditingController();

  LibreChatSignInStep step = LibreChatSignInStep.server;
  LibreChatServer? server;
  LibreChatServerInfo? info;

  /// The issue to show, with the server's own words when it gave some.
  LibreChatSignInIssue? issue;
  String? serverMessage;

  bool busy = false;

  /// Two-step verification by a backup code instead of the app's code.
  bool useBackupCode = false;

  LibreChatTwoFactorFlow? _challenge;
  bool _disposed = false;

  /// Starts at [baseUrl]: signing in again to an account whose session
  /// ended goes straight to its server's ways to sign in.
  Future<void> startAt(String baseUrl) {
    address.text = baseUrl;
    return probe();
  }

  /// Notes that Google sign-in was asked for, which cannot work here.
  void reportGoogleUnsupported() =>
      _report(LibreChatSignInIssue.googleUnsupported);

  /// Notes that a single sign-on page ended without signing in.
  void reportSingleSignOnUnfinished() =>
      _report(LibreChatSignInIssue.ssoUnfinished);

  /// Notes that the account signed in to could not be put in use.
  void reportFailed() => _report(LibreChatSignInIssue.failed);

  void _report(LibreChatSignInIssue value) {
    issue = value;
    serverMessage = null;
    _notify();
  }

  /// Checks the typed address and reads how to sign in there.
  Future<void> probe() => _run(() async {
    final baseUrl = LibreChatServer.normalizeBaseUrl(address.text);
    if (baseUrl == null) {
      issue = LibreChatSignInIssue.invalidAddress;
      return;
    }
    final LibreChatServer candidate;
    try {
      final asked = LibreChatServer(baseUrl: baseUrl);
      candidate = await _asSaved?.call(asked) ?? asked;
    } catch (error, stackTrace) {
      // Nothing was sent: only the saved accounts were asked for.
      DebugLogger.error(
        'librechat-saved-accounts-unread',
        scope: 'librechat/sign-in',
        error: error,
        stackTrace: stackTrace,
      );
      issue = LibreChatSignInIssue.savedServersUnread;
      return;
    }
    final result = await probeLibreChatServer(
      candidate,
      adapter: _adapter,
      toHttps: true,
    );
    switch (result) {
      case LibreChatProbeFound(:final server, :final info):
        // One saved at https already is reached as it is there; another as the
        // one saved at the http address was.
        this.server = server.baseUrl == candidate.baseUrl
            ? server
            : await _asSaved?.call(server) ?? server;
        this.info = info;
        step = LibreChatSignInStep.methods;
      case LibreChatProbeNotLibreChat(:final looksLikeOpenWebUi):
        issue = looksLikeOpenWebUi
            ? LibreChatSignInIssue.isOpenWebUi
            : LibreChatSignInIssue.notLibreChat;
      case LibreChatProbeUnreachable(:final error):
        issue = _refused(error) ?? LibreChatSignInIssue.unreachable;
    }
  });

  /// Signs in with the typed email (or LDAP username) and password.
  /// Returns the saved account, or null when another step is needed or it
  /// failed.
  Future<LibreChatAccount?> signIn() async {
    LibreChatAccount? account;
    await _run(() async {
      final auth = _auth();
      try {
        final result = await auth.signIn(
          email: email.text,
          password: password.text,
        );
        switch (result) {
          case LibreChatSignedIn(:final session):
            account = await _save(session);
          case LibreChatTwoFactorRequired(:final tempToken):
            if (_disposed || step != LibreChatSignInStep.methods) return;
            _challenge = LibreChatTwoFactorFlow(tempToken, DateTime.now());
            useBackupCode = false;
            code.clear();
            step = LibreChatSignInStep.twoFactor;
        }
      } finally {
        auth.close();
      }
    });
    return account;
  }

  /// Finishes two-step verification with the typed code.
  Future<LibreChatAccount?> verifyCode() async {
    final challenge = _challenge;
    if (challenge == null || code.text.trim().isEmpty) return null;
    if (!challenge.canVerify(DateTime.now(), current: !_disposed)) {
      back();
      _report(LibreChatSignInIssue.expired);
      return null;
    }
    LibreChatAccount? account;
    await _run(() async {
      final auth = _auth();
      final LibreChatSession session;
      try {
        session = await challenge.verify(auth, code.text, backup: useBackupCode);
      } on LibreChatApiException catch (error) {
        if (_disposed || _challenge != challenge) return;
        switch (challenge.refused(error)) {
          case LibreChatTwoFactorFailure.invalidCode:
            issue = LibreChatSignInIssue.invalidCode;
          case LibreChatTwoFactorFailure.expired:
            back();
            issue = LibreChatSignInIssue.expired;
          case LibreChatTwoFactorFailure.rejected:
            rethrow;
        }
        return;
      } finally {
        auth.close();
      }
      if (!challenge.consume()) return;
      _challenge = null;
      step = LibreChatSignInStep.methods;
      code.clear();
      account = await _save(session);
    });
    return account;
  }

  /// Finishes single sign-on with the cookies the sign-in page left.
  Future<LibreChatAccount?> completeSingleSignOn(
    LibreChatCookies cookies,
  ) async {
    LibreChatAccount? account;
    await _run(() async {
      final auth = _auth();
      try {
        account = await _save(await auth.sessionFromCookies(cookies));
      } finally {
        auth.close();
      }
    });
    return account;
  }

  void toggleBackupCode() {
    useBackupCode = !useBackupCode;
    code.clear();
    issue = null;
    _notify();
  }

  /// Back a step: from the code to the methods, from the methods to the
  /// address.
  void back() {
    issue = null;
    serverMessage = null;
    code.clear();
    if (step == LibreChatSignInStep.twoFactor) {
      _challenge?.cancel();
      _challenge = null;
      useBackupCode = false;
      step = LibreChatSignInStep.methods;
    } else {
      // What was typed for this server is not sent to the next one.
      email.clear();
      password.clear();
      step = LibreChatSignInStep.server;
      server = null;
      info = null;
    }
    _notify();
  }

  LibreChatAuthService _auth() =>
      LibreChatAuthService(server!, adapter: _adapter);

  Future<LibreChatAccount> _save(LibreChatSession session) =>
      _saveSignedIn(server: server!, session: session, info: info);

  Future<void> _run(Future<void> Function() action) async {
    if (busy) return;
    busy = true;
    issue = null;
    serverMessage = null;
    _notify();
    try {
      await action();
    } on LibreChatApiException catch (error) {
      if (_refused(error) case final refused?) {
        issue = refused;
      } else {
        issue = LibreChatSignInIssue.rejected;
        serverMessage = libreChatRefusalText(error);
      }
    } catch (error, stackTrace) {
      // Saving an accepted sign-in (secure storage, the account list) can
      // fail too; the form says so and the step can be tried again.
      DebugLogger.error(
        'librechat-sign-in-failed',
        scope: 'librechat/sign-in',
        error: error,
        stackTrace: stackTrace,
      );
      issue = LibreChatSignInIssue.failed;
    } finally {
      busy = false;
      _notify();
    }
  }

  static LibreChatSignInIssue? _refused(Object error) => whenAlwaysRefused(
    error,
    notConnected: LibreChatSignInIssue.tailscaleAlwaysNotConnected,
    notInBuild: LibreChatSignInIssue.tailscaleAlwaysNotInBuild,
    noRoute: LibreChatSignInIssue.tailscaleAlwaysNoRoute,
    listUnread: LibreChatSignInIssue.savedServersUnread,
  );

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _challenge?.cancel();
    address.dispose();
    email.dispose();
    password.dispose();
    code.dispose();
    super.dispose();
  }
}
