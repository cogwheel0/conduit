import 'dart:async';

import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/tools/tool_sign_in.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Signs the user in to a tool that wants a sign-in of their own. One at a
/// time: its state is the attempt waiting, null when none is. A page closes
/// when its own is no longer there.
final toolSignInProvider = NotifierProvider<ToolSignIns, String?>(
  ToolSignIns.new,
);

typedef _Waiting = ({
  ToolSignInRequest request,
  OpenWebUiCacheOwnershipSnapshot owner,
  ApiAuthSnapshot auth,
});

class ToolSignIns extends Notifier<String?> {
  _Waiting? _waiting;

  /// Counts begins and cancels: one that waited on the server while another
  /// came is not published over it.
  int _turn = 0;

  /// Waits for the server to answer again, after a sign-in it may have taken
  /// ended with the tools unread.
  StreamSubscription<Uri>? _unread;

  @override
  String? build() {
    // Another account, or another session of this one: whatever waits was
    // begun for the last.
    ref
      ..watch(openWebUiAuthSessionEpochProvider)
      ..watch(activeServerProvider.select((server) => server.value?.id))
      ..watch(currentUserProvider2.select((user) => user?.id));
    _waiting = null;
    _turn++;
    ref.onDispose(() => unawaited(_unread?.cancel()));
    return null;
  }

  /// Asks the server for [toolId]'s sign-in, and answers the page to show
  /// and the callback to catch. Replaces one still waiting, which can come
  /// back to the same callback: only its [cancel]'s attempt is its own.
  Future<({String attempt, Uri signInUrl, String callback})> begin(
    String toolId,
  ) async {
    final turn = ++_turn;
    _end();
    final serverId = toolSignInServerId(toolId);
    if (serverId == null) {
      throw const ToolSignInException(ToolSignInFailure.notSetUp);
    }
    final (:owner, :auth) = _owner();
    final ToolSignInStart? start;
    try {
      start = await owner.api.beginToolSignIn(serverId, authSnapshot: auth);
    } on DioException catch (error) {
      _stillOwned(turn, owner);
      final status = error.response?.statusCode;
      // 401 is the account's session, and a gateway error the way there.
      if (status == null || status == 401 || (status >= 502 && status <= 504)) {
        rethrow;
      }
      throw const ToolSignInException(ToolSignInFailure.notSetUp);
    }
    _stillOwned(turn, owner);
    if (start == null) {
      // Not Open WebUI's answer: a sign-in proxy's, say. Reading the tools
      // meets the same proxy, which the app then reports as ever.
      unawaited(ref.read(toolsListProvider.notifier).refresh());
      throw const ToolSignInException(ToolSignInFailure.notFinished);
    }
    // A server elsewhere must not send the page to a service on this device.
    if (classifyToolSignInNavigation(
              start.signInUrl.toString(),
              callback: start.callback,
              signInUrl: start.signInUrl.toString(),
            ) !=
            WebSignInNavigation.allow ||
        (isOnThisDevice(start.signInUrl) &&
            !isOnThisDevice(Uri.parse(owner.api.serverConfig.url)))) {
      throw const ToolSignInException(ToolSignInFailure.notSetUp);
    }
    _waiting = (
      request: ToolSignInRequest(toolId, serverId, start),
      owner: owner,
      auth: auth,
    );
    final attempt = state = const Uuid().v4();
    DebugLogger.auth('tool-sign-in-started', scope: 'tools/sign-in');
    return (
      attempt: attempt,
      signInUrl: start.signInUrl,
      callback: start.callback,
    );
  }

  /// Hands the server [callbackUrl], the navigation the page caught, and
  /// answers the tool once the server lists it as signed in, or fails with
  /// the list's own error when that can't be read. Once only: the
  /// sign-in ends here whatever the outcome, but the callback of another
  /// leaves it waiting.
  Future<Tool> complete(String callbackUrl) async {
    final waiting = _waiting;
    final answer = waiting?.request.answerIn(callbackUrl);
    if (waiting == null || answer == null) {
      throw const ToolSignInException(ToolSignInFailure.expired);
    }
    final (:request, :owner, :auth) = waiting;
    _turn++;
    _end();
    if (request.expired) {
      throw const ToolSignInException(ToolSignInFailure.expired);
    }
    if (!openWebUiCacheOwnershipIsCurrent(ref, owner)) {
      throw const ToolSignInException(ToolSignInFailure.superseded);
    }
    ToolSignInRequest.requireCode(answer);
    try {
      await owner.api.finishToolSignIn(
        request.serverId,
        query: Uri.parse(callbackUrl.trim()).query,
        cookie: request.start.cookie,
        authSnapshot: auth,
      );
    } on DioException catch (error) {
      // Its answer may be all that was lost. The code works once, so it is
      // not sent again: the list says what came of it.
      DebugLogger.warning(
        'tool-sign-in-callback-failed',
        scope: 'tools/sign-in',
        data: {'status': error.response?.statusCode},
      );
    }
    if (!ref.mounted || !openWebUiCacheOwnershipIsCurrent(ref, owner)) {
      throw const ToolSignInException(ToolSignInFailure.superseded);
    }
    final List<Tool>? tools;
    try {
      tools = await ref.read(toolsListProvider.notifier).readFromServer();
    } catch (_) {
      if (ref.mounted && openWebUiCacheOwnershipIsCurrent(ref, owner)) {
        _readOnceAnswered(owner);
        rethrow;
      }
      throw const ToolSignInException(ToolSignInFailure.superseded);
    }
    if (tools == null ||
        !ref.mounted ||
        !openWebUiCacheOwnershipIsCurrent(ref, owner)) {
      throw const ToolSignInException(ToolSignInFailure.superseded);
    }
    final tool = tools.where((tool) => tool.id == request.toolId).firstOrNull;
    if (tool == null || tool.needsSignIn) {
      throw const ToolSignInException(ToolSignInFailure.notFinished);
    }
    DebugLogger.auth('tool-sign-in-done', scope: 'tools/sign-in');
    return tool;
  }

  /// Reads the tools as soon as the server answers anything again. Once: a
  /// proxy's page counts as an answer too, and could go on for ever.
  void _readOnceAnswered(OpenWebUiCacheOwnershipSnapshot owner) {
    // With its path: another server can be at the same host.
    String? address(Uri? uri) => uri == null
        ? null
        : '${ConnectivityService.originKey(uri)}'
              '${uri.path.replaceFirst(RegExp(r'/+$'), '')}';
    final server = address(Uri.tryParse(owner.api.baseUrl));
    unawaited(_unread?.cancel());
    _unread = ConnectivityService.successfulTraffic.listen((uri) {
      if (address(uri) != server) return;
      unawaited(_unread?.cancel());
      _unread = null;
      if (!openWebUiCacheOwnershipIsCurrent(ref, owner)) return;
      unawaited(ref.read(toolsListProvider.notifier).refresh());
    });
  }

  /// Ends [attempt]; true when it was the one waiting.
  bool cancel(String attempt) {
    if (state != attempt) return false;
    _turn++;
    _end();
    return true;
  }

  /// Signs the user out of [toolId] on the server, and switches it off in
  /// the app's chat. The tools, read again, say whether it worked; when they
  /// can't be read, the server's own word does. Throws when it did not, and
  /// the tool stays as it was, or when another account took over meanwhile.
  Future<void> signOut(String toolId) async {
    final serverId = toolSignInServerId(toolId);
    if (serverId == null) return;
    final (:owner, :auth) = _owner();
    // Another account's by now, or another session's: nobody here can say
    // that it worked.
    void requireOwner() {
      if (ref.mounted && openWebUiCacheOwnershipIsCurrent(ref, owner)) return;
      throw const ToolSignInException(ToolSignInFailure.superseded);
    }

    final ended = await owner.api.endToolSignIn(serverId, authSnapshot: auth);
    requireOwner();
    final list = ref.read(toolsListProvider.notifier);
    List<Tool>? tools;
    try {
      tools = await list.readFromServer();
    } catch (error) {
      DebugLogger.warning(
        'tool-sign-out-list-unread',
        scope: 'tools/sign-in',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    requireOwner();
    if (tools == null && ended) {
      await list.markSignedOut(toolId);
      requireOwner();
    } else if (tools == null ||
        tools.any((tool) => tool.id == toolId && tool.signedIn)) {
      throw const ToolSignInException(ToolSignInFailure.notFinished);
    }
    // A tool still picked is asked for, and answered without.
    final selected = ref.read(selectedToolIdsProvider);
    if (selected.contains(toolId)) {
      ref.read(selectedToolIdsProvider.notifier).set([
        for (final id in selected)
          if (id != toolId) id,
      ]);
    }
  }

  void _end() {
    _waiting = null;
    state = null;
  }

  ({OpenWebUiCacheOwnershipSnapshot owner, ApiAuthSnapshot auth}) _owner() {
    final api = ref.read(apiServiceProvider);
    final owner = api == null
        ? null
        : captureOpenWebUiCacheOwnership(ref, api: api);
    if (owner == null) {
      throw const ToolSignInException(ToolSignInFailure.superseded);
    }
    return (owner: owner, auth: owner.api.captureAuthSnapshot());
  }

  void _stillOwned(int turn, OpenWebUiCacheOwnershipSnapshot owner) {
    if (!ref.mounted || !openWebUiCacheOwnershipIsCurrent(ref, owner)) {
      throw const ToolSignInException(ToolSignInFailure.superseded);
    }
    if (turn != _turn) {
      throw const ToolSignInException(ToolSignInFailure.expired);
    }
  }
}
