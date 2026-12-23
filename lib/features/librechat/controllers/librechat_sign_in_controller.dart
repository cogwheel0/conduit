import 'package:flutter/widgets.dart';

import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_probe.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart'
    show TailscaleRouter;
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
}

/// Saves a signed-in session as an account and returns it.
typedef LibreChatSaveSignedIn = Future<LibreChatAccount> Function({
  required LibreChatServer server,
  required LibreChatSession session,
  LibreChatServerInfo? info,
  ServerTailscaleRouting? routing,
});

/// Drives adding a LibreChat account: the address, then a password (local
/// or LDAP, with two-step verification) or single sign-on, then saving.
class LibreChatSignInController extends ChangeNotifier {
  LibreChatSignInController({
    required LibreChatSaveSignedIn saveSignedIn,
    Future<LibreChatServer> Function(
      String baseUrl,
      ServerTailscaleRouting? picked,
    )?
    serverToAsk,
    this.routerFor,
    HttpClientAdapter? adapter,
  }) : _saveSignedIn = saveSignedIn,
       _serverToAsk = serverToAsk,
       _adapter = adapter;

  final LibreChatSaveSignedIn _saveSignedIn;

  /// The server at an address with the settings saved accounts reach it by
  /// ([LibreChatRegistry.serverToAsk]): the sign-in saves the server it went
  /// to over the account's.
  final Future<LibreChatServer> Function(
    String baseUrl,
    ServerTailscaleRouting? picked,
  )?
  _serverToAsk;
  final HttpClientAdapter? _adapter;

  /// What routes the requests to a server before the routing picked for it is
  /// saved (`libreChatCheckRouter`). With none picked, the app's own router
  /// does.
  final TailscaleRouter Function()? Function(LibreChatServer server)?
  routerFor;

  final TextEditingController address = TextEditingController();
  final TextEditingController email = TextEditingController();
  final TextEditingController password = TextEditingController();
  final TextEditingController code = TextEditingController();

  LibreChatSignInStep step = LibreChatSignInStep.server;
  LibreChatServer? server;
  LibreChatServerInfo? info;

  /// Whether inbuilt Tailscale carries the server, as chosen in the form;
  /// null keeps what its saved accounts have.
  ServerTailscaleRouting? routing;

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

  /// Notes that the sign-in page is kept shut ([refuseSignInPageOfAlways]).
  void reportRefused(Object error) =>
      _report(_refused(error) ?? LibreChatSignInIssue.failed);

  /// Notes that the account signed in to could not be put in use.
  void reportFailed() => _report(LibreChatSignInIssue.failed);

  void _report(LibreChatSignInIssue value) {
    issue = value;
    serverMessage = null;
    _notify();
  }

  void chooseRouting(ServerTailscaleRouting value) {
    routing = value;
    issue = null;
    _notify();
  }

  /// Checks the typed address and reads how to sign in there.
  Future<void> probe() => _run(() async {
    final baseUrl = LibreChatServer.normalizeBaseUrl(address.text);
    if (baseUrl == null) {
      issue = LibreChatSignInIssue.invalidAddress;
      return;
    }
    final candidate =
        await _serverToAsk?.call(baseUrl, routing) ??
        LibreChatServer(baseUrl: baseUrl);
    final result = await probeLibreChatServer(
      candidate,
      adapter: _adapter,
      routerFor: _routerFor(candidate),
    );
    switch (result) {
      case LibreChatProbeFound(:final server, :final info):
        this.server = server;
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

  TailscaleRouter Function()? _routerFor(LibreChatServer server) =>
      routing == null ? null : routerFor?.call(server);

  LibreChatAuthService _auth() => LibreChatAuthService(
    server!,
    adapter: _adapter,
    routerFor: _routerFor(server!),
  );

  Future<LibreChatAccount> _save(LibreChatSession session) =>
      _saveSignedIn(
        server: server!,
        session: session,
        info: info,
        routing: routing,
      );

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
        serverMessage = error.message;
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
