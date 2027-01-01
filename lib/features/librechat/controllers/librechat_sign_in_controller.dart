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
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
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

  /// Not sent: the server's http address leads to its https one
  /// ([LibreChatSignInController.httpsAddress]).
  needsHttps,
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

  /// The server's device turned the connection away: the tailnet's access
  /// rules don't let this app in there.
  tailscaleNotAllowed,

  /// Not sent: a list of saved servers could not be read.
  savedServersUnread,
}

/// Saves a signed-in session as an account and returns it. `routing` is the
/// one picked for this sign-in, null when none was.
typedef LibreChatSaveSignedIn = Future<LibreChatAccount> Function({
  required LibreChatServer server,
  required LibreChatSession session,
  ServerTailscaleRouting? routing,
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

  /// The server as it is saved now ([LibreChatRegistry.asSaved]), asked at
  /// each step.
  final Future<LibreChatServer> Function(LibreChatServer asked)? _asSaved;
  final HttpClientAdapter? _adapter;

  final TextEditingController address = TextEditingController();
  final TextEditingController email = TextEditingController();
  final TextEditingController password = TextEditingController();
  final TextEditingController code = TextEditingController();

  LibreChatSignInStep step = LibreChatSignInStep.server;
  LibreChatServer? server;
  LibreChatServerInfo? info;

  /// Whether inbuilt Tailscale carries the server, as chosen in the form for
  /// one not saved yet; null while nothing was chosen, which is not the same as
  /// Automatic: the server then goes on as the one is that led to it.
  ServerTailscaleRouting? routing;

  /// [routing], when the address checked last goes by it: one saved goes by its
  /// own.
  ServerTailscaleRouting? _picked;

  /// The issue to show, with the server's own words when it gave some.
  LibreChatSignInIssue? issue;
  String? serverMessage;

  /// Where [LibreChatSignInIssue.needsHttps] says to sign in: offered until a
  /// server is found, or left for another address.
  String? httpsAddress;

  /// The http address that led to each https one when it was checked last. Only
  /// that: how its server is reached is looked up whenever it is needed.
  final Map<String, String> _ledFrom = {};

  /// The http address that led to the one at [baseUrl], if one did.
  String? ledFrom(String baseUrl) => _ledFrom[baseUrl];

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

  /// Notes why the sign-in page is kept shut ([refuseSignInPageOfAlways], or
  /// [currentServer] failed).
  void reportRefused(Object error) => _report(
    error is _SavedAccountsUnread
        ? LibreChatSignInIssue.savedServersUnread
        : _refused(error) ?? LibreChatSignInIssue.failed,
  );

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
    final candidate = await _serverAt(baseUrl, routing);
    _picked = candidate.tailscaleRouting == routing ? routing : null;
    final result = await probeLibreChatServer(
      candidate,
      adapter: _adapter,
      toHttps: _saved,
    );
    if (result is! LibreChatProbeUnreachable) {
      // It answered: where it led before counts no more.
      _ledFrom.removeWhere((_, from) => from == baseUrl);
    }
    switch (result) {
      case LibreChatProbeFound(:final server, :final info):
        if (server.baseUrl != baseUrl) _ledFrom[server.baseUrl] = baseUrl;
        this.server = server;
        this.info = info;
        httpsAddress = null;
        step = LibreChatSignInStep.methods;
      case LibreChatProbeNeedsHttps(:final address):
        _offer(address, from: baseUrl);
      case LibreChatProbeNotLibreChat(:final looksLikeOpenWebUi):
        issue = looksLikeOpenWebUi
            ? LibreChatSignInIssue.isOpenWebUi
            : LibreChatSignInIssue.notLibreChat;
      case LibreChatProbeUnreachable(:final error):
        issue = _refused(error) ?? LibreChatSignInIssue.unreachable;
    }
  });

  /// Goes on at [httpsAddress], once the user has agreed to it.
  Future<void> useHttps() async {
    final offered = httpsAddress;
    if (offered == null || busy) return;
    address.text = offered;
    await probe();
  }

  /// Signs in with the typed email (or LDAP username) and password.
  /// Returns the saved account, or null when another step is needed or it
  /// failed.
  Future<LibreChatAccount?> signIn() async {
    LibreChatAccount? account;
    await _run(() async {
      final server = await currentServer();
      final auth = _auth(server);
      try {
        final result = await auth.signIn(
          email: email.text,
          password: password.text,
        );
        switch (result) {
          case LibreChatSignedIn(:final session):
            account = await _save(server, session);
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
      final server = await currentServer();
      final auth = _auth(server);
      final LibreChatSession session;
      try {
        // Left while the server was read: the code goes nowhere.
        if (_disposed || _challenge != challenge) return;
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
      account = await _save(server, session);
    });
    return account;
  }

  /// Finishes single sign-on with the cookies the sign-in page left.
  Future<LibreChatAccount?> completeSingleSignOn(
    LibreChatCookies cookies,
  ) async {
    LibreChatAccount? account;
    await _run(() async {
      final server = await currentServer();
      final auth = _auth(server);
      try {
        account = await _save(
          server,
          await auth.sessionFromCookies(cookies),
        );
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
      httpsAddress = null;
    }
    _notify();
  }

  Future<LibreChatServer> _saved(LibreChatServer asked) async {
    try {
      return await _asSaved?.call(asked) ?? asked;
    } catch (error, stackTrace) {
      // Nothing was sent: only the saved accounts were asked for.
      DebugLogger.error(
        'librechat-saved-accounts-unread',
        scope: 'librechat/sign-in',
        error: error,
        stackTrace: stackTrace,
      );
      throw const _SavedAccountsUnread();
    }
  }

  void _offer(String address, {required String from}) {
    httpsAddress = address;
    _ledFrom[address] = from;
    issue = LibreChatSignInIssue.needsHttps;
  }

  /// The server at [baseUrl] as it is reached now: as it is saved, else as the
  /// one is saved that led to it, by [picked] when that is not null.
  Future<LibreChatServer> _serverAt(
    String baseUrl,
    ServerTailscaleRouting? picked,
  ) async {
    final from = _ledFrom[baseUrl];
    final server = from == null
        ? LibreChatServer(baseUrl: baseUrl)
        : (await _saved(LibreChatServer(baseUrl: from))).at(baseUrl);
    return _saved(picked == null ? server : server.withRouting(picked));
  }

  /// [server] as it is reached now, for the step that goes to it next.
  Future<LibreChatServer> currentServer() =>
      _serverAt(server!.baseUrl, _picked);

  LibreChatAuthService _auth(LibreChatServer server) =>
      LibreChatAuthService(server, adapter: _adapter);

  Future<LibreChatAccount> _save(
    LibreChatServer server,
    LibreChatSession session,
  ) => _saveSignedIn(
    server: server,
    session: session,
    routing: _picked,
    info: info,
  );

  Future<void> _run(Future<void> Function() action) async {
    if (busy) return;
    busy = true;
    issue = null;
    serverMessage = null;
    _notify();
    try {
      await action();
    } on LibreChatSignInNeedsHttps catch (error) {
      // What was typed for it can be used there.
      if (step == LibreChatSignInStep.twoFactor) back();
      _offer(error.address, from: server!.baseUrl);
    } on LibreChatApiException catch (error) {
      if (_refused(error) case final refused?) {
        issue = refused;
      } else {
        issue = LibreChatSignInIssue.rejected;
        serverMessage = libreChatRefusalText(error);
      }
    } on _SavedAccountsUnread {
      issue = LibreChatSignInIssue.savedServersUnread;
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
    notAllowed: LibreChatSignInIssue.tailscaleNotAllowed,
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

/// The saved accounts could not be read, so neither could how their servers are
/// reached.
final class _SavedAccountsUnread implements Exception {
  const _SavedAccountsUnread();
}
