import 'dart:async';

import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_session_search_providers.dart'
    show hermesSessionTitleMatches, hermesSessionsHiddenHere;
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_connection_coordinator.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show hermesTranscriptRowId;
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_open.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/models/hermes_session_tools.dart';
import 'package:conduit_core/features/chat/utils/chat_export_file_name.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider;
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'event_bus.dart';
import 'hermes_connection.dart';
import 'hermes_rooms_service.dart' show HermesBotChats;
import 'settled.dart';

/// The chat id a Hermes session opens as, the same one mobile uses.
String hermesChatId(String sessionId) => 'local:hermes_$sessionId';

/// The session behind a Hermes chat id, or null for any other chat.
String? hermesSessionOf(String chatId) =>
    chatId.startsWith('local:hermes_') && chatId.length > 'local:hermes_'.length
    ? chatId.substring('local:hermes_'.length)
    : null;

/// Implements `hermes.*` over the core's Hermes providers.
///
/// The connection, its secrets and every session action go through the
/// providers mobile uses -- which check that the connection did not change
/// under an action, and forget a session's document trust before deleting
/// it -- so the daemon adds nothing to what they already guard.
final class HermesService {
  HermesService(this._container, {EventBus? events})
    : _events = events,
      connection = HermesConnectionKey(_container) {
    // What one server said of its sessions is that server's: another
    // connection, or another account's server, starts from its own lists.
    _connectionWatch = _container.listen<HermesBackendService?>(
      hermesApiServiceProvider,
      (previous, next) {
        if (!identical(previous, next)) _forgetServer();
      },
    );
    _serverWatch = _container.listen<String?>(
      activeServerProvider.select((server) => server.value?.id),
      (previous, next) {
        if (previous != next) _forgetServer();
      },
    );
    // A session found read-only (opened, or a send Hermes refused) changes
    // what its chat offers: the window reads it again.
    _readOnlyWatch = _container.listen<Map<String, String>>(
      hermesReadOnlySessionsProvider,
      (previous, next) {
        for (final id in <String>{...?previous?.keys, ...next.keys}) {
          if (previous?[id] != next[id]) _announceChat(id);
        }
      },
    );
    // A title Hermes gives a session (it names a chat during its turn):
    // the windows read the list, and the chat's header, again.
    _titleWatch = _container.listen<
      AsyncValue<({String sessionId, String title})>
    >(hermesSessionTitleChangesProvider, (_, next) {
      final sessionId = next.value?.sessionId;
      if (sessionId != null) unawaited(_announceRetitled(sessionId));
    });
    // Show Scheduled Runs changes what the lists hold: the windows read
    // them again.
    _scheduledWatch = _container.listen<bool>(
      appSettingsProvider.select((s) => s.hermesShowScheduledSessions),
      (previous, next) {
        if (previous != next) _announce();
      },
    );
  }

  final ProviderContainer _container;
  final EventBus? _events;

  /// The connection in use, as requests and answers bound to it name it.
  final HermesConnectionKey connection;
  ProviderSubscription<Map<String, String>>? _readOnlyWatch;
  ProviderSubscription<HermesBackendService?>? _connectionWatch;
  ProviderSubscription<String?>? _serverWatch;

  /// Bumped when the connection or the account's server changes: a read
  /// begun before is the last server's.
  var _serverGeneration = 0;

  /// [_serverGeneration], for another service's reads of this server's
  /// sessions (a job's runs): one answered under another value is the last
  /// server's, never kept or shown for this one.
  int get serverGeneration => _serverGeneration;

  /// Another connection, or another account's server: nothing one server
  /// said of its sessions, or their messages, is kept for the next.
  void _forgetServer() {
    _serverGeneration++;
    _known.clear();
    _transcripts.clear();
    _previous.clear();
    _lastRead.clear();
    _unreadHere.clear();
    _opened.clear();
    _onPage.clear();
    _paging.clear();
    _pagingMoved.clear();
  }

  ProviderSubscription<bool>? _scheduledWatch;
  ProviderSubscription<AsyncValue<({String sessionId, String title})>>?
  _titleWatch;

  /// Tells the windows of [sessionId]'s new title once the list read again
  /// for it has it: a chat's header reads its title from the list.
  Future<void> _announceRetitled(String sessionId) async {
    try {
      await readSettled(_container, hermesSessionsProvider.future);
    } on Object {
      return;
    }
    _announce();
    _announceChat(sessionId);
  }

  /// The bots whose Bot Chats sessions are (`hermes.bots.*`).
  HermesBotChats? botChats;

  void dispose() {
    _readOnlyWatch?.close();
    _connectionWatch?.close();
    _serverWatch?.close();
    connection.dispose();
    _scheduledWatch?.close();
    _titleWatch?.close();
  }

  void _announceChat(String sessionId) => _events?.emit(
    ConduitEventSpecs.chatsChanged,
    ChatsChanged(chatId: hermesChatId(sessionId)),
  );

  HermesConfigController get _config =>
      _container.read(hermesConfigProvider.notifier);

  void _announce() => _events?.emit(
    ConduitEventSpecs.hermesChanged,
    HermesChanged(connection: connection.current),
  );

  // ---------------------------------------------------------------------------
  // Connection
  // ---------------------------------------------------------------------------

  Future<HermesSettings> settings() async {
    await _config.waitForSecretsHydration();
    final config = _container.read(hermesConfigProvider);
    return HermesSettings(
      enabled: config.enabled,
      baseUrl: config.baseUrl,
      mode: _modeName(config.mode),
      hasApiKey: config.apiKey?.trim().isNotEmpty ?? false,
      hasSessionKey: config.sessionKey?.trim().isNotEmpty ?? false,
      desktopProfile: config.desktopProfile,
      desktopAuthKind: config.desktopAuthKind.name,
      desktopSignedIn: config.desktopCredentials?.nativeTokens != null,
      allowSelfSignedCertificates: config.allowSelfSignedCertificates,
      tailscaleRouting: config.tailscaleRouting.storageValue,
      // Not before its sign-in: counted usable, onboarding went straight on
      // to a chat whose every message failed as "couldn't connect", with
      // the sign-in button left behind on a page nobody was sent to.
      usable: config.isUsable && !config.awaitsSignIn,
    );
  }

  Future<HermesSettings> saveSettings(HermesSettingsEdit edit) async {
    await _config.waitForSecretsHydration();
    if (edit.onboarding) return _commitOnboarding(edit);
    try {
      await _config.saveConnection(
        baseUrl: edit.baseUrl,
        mode: _mode(edit.mode),
        desktopAuthKind: _authKind(edit.desktopAuthKind),
        desktopProfile: edit.desktopProfile,
        allowSelfSignedCertificates: edit.allowSelfSignedCertificates,
        tailscaleRouting: ServerTailscaleRouting.fromStorage(
          edit.tailscaleRouting,
        ),
        apiKeyChanged: edit.apiKey != null,
        apiKey: _blankIsNull(edit.apiKey),
        sessionKeyChanged: edit.sessionKey != null,
        sessionKey: _blankIsNull(edit.sessionKey),
        desktopCredentialsChanged: edit.legacyToken != null,
        desktopCredentials: _desktopCredentials(edit),
      );
      await _config.setEnabled(edit.enabled);
    } on ArgumentError catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: '${error.message}',
      );
    }
    _announce();
    return settings();
  }

  /// Onboarding's Hermes choice, through the core's own commit, as the
  /// phone's "Finish setup" makes it: the connection saved, Hermes turned
  /// on, a session key for an API server, and Hermes the preferred backend,
  /// all together or, when a step fails, none of them.
  ///
  /// The preferred backend is what the core routes by: without it a
  /// Hermes-only setup still read as onboarding on every launch.
  Future<HermesSettings> _commitOnboarding(HermesSettingsEdit edit) async {
    final saved = _container.read(hermesConfigProvider);
    final draft = HermesConnectionDraft(
      config: saved.copyWith(
        baseUrl: edit.baseUrl.trim(),
        mode: _mode(edit.mode),
        desktopAuthKind: _authKind(edit.desktopAuthKind),
        desktopProfile: edit.desktopProfile,
        allowSelfSignedCertificates: edit.allowSelfSignedCertificates,
        tailscaleRouting: ServerTailscaleRouting.fromStorage(
          edit.tailscaleRouting,
        ),
        apiKey: edit.apiKey == null ? saved.apiKey : _blankIsNull(edit.apiKey),
        sessionKey: edit.sessionKey == null
            ? saved.sessionKey
            : _blankIsNull(edit.sessionKey),
        desktopCredentials: edit.legacyToken == null
            ? saved.desktopCredentials
            : _desktopCredentials(edit),
      ),
      apiKeyChanged: edit.apiKey != null,
      sessionKeyChanged: edit.sessionKey != null,
      desktopCredentialsChanged: edit.legacyToken != null,
    );
    try {
      await _container
          .read(hermesConnectionGatewayProvider)
          .commitOnboarding(draft, isCurrent: () => true);
    } on HermesConnectionCommitException catch (failure) {
      throw RpcError(
        code: failure.error is ArgumentError
            ? ConduitErrorCodes.invalidParams
            : ConduitErrorCodes.internal,
        debugMessage:
            'hermes onboarding failed at ${failure.stage.name}: '
            '${failure.error.runtimeType}',
      );
    } finally {
      _announce();
    }
    return settings();
  }

  /// Tries [edit] without saving it, as the settings form's Test does.
  Future<HermesTestResult> test(HermesSettingsEdit edit) async {
    await _config.waitForSecretsHydration();
    final saved = _container.read(hermesConfigProvider);
    // A secret left blank in the form means the saved one, when the form
    // is about the same server. Another server gets none of the saved ones:
    // not the key, the session key, nor the gateway's sign-in.
    final sameServer =
        HermesConfig.connectionEndpoint(saved.baseUrl) ==
        HermesConfig.connectionEndpoint(edit.baseUrl);
    final draft = saved.copyWith(
      enabled: true,
      baseUrl: edit.baseUrl.trim(),
      mode: _mode(edit.mode),
      desktopProfile: edit.desktopProfile,
      desktopAuthKind: _authKind(edit.desktopAuthKind),
      allowSelfSignedCertificates: edit.allowSelfSignedCertificates,
      tailscaleRouting: ServerTailscaleRouting.fromStorage(
        edit.tailscaleRouting,
      ),
      apiKey: edit.apiKey ?? (sameServer ? saved.apiKey : null),
      sessionKey: edit.sessionKey ?? (sameServer ? saved.sessionKey : null),
      desktopCredentials: sameServer ? saved.desktopCredentials : null,
    );
    if (HermesConfig.connectionOrigin(draft.baseUrl) == null) {
      return const HermesTestResult(reason: 'invalid');
    }
    try {
      if (draft.mode == HermesBackendMode.desktopGateway) {
        final service = HermesDesktopApiService(config: draft);
        try {
          await service.statusProbe(refresh: true);
        } finally {
          service.close();
        }
        return const HermesTestResult(ok: true);
      }
      final ok = await testHermesDraftConnection(draft);
      return HermesTestResult(ok: ok, reason: ok ? null : 'unreachable');
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      return HermesTestResult(
        reason: status == 401 || status == 403 ? 'unauthorized' : 'unreachable',
      );
    } on Object {
      return const HermesTestResult(reason: 'unreachable');
    }
  }

  Future<HermesStatus> status() async {
    await _config.waitForSecretsHydration();
    final config = _container.read(hermesConfigProvider);
    final service = _container.read(hermesApiServiceProvider);
    final key = connection.current;
    if (!config.isUsable || service == null) {
      return HermesStatus(configured: config.isUsable, connection: key);
    }
    final reachable = await service.health().catchError((Object _) => false);
    final capabilities = await readSettled(
      _container,
      hermesCapabilitiesProvider.future,
    ).catchError((Object _) => HermesCapabilities.enabledByDefault);
    final details = reachable
        ? await service.healthDetailed().catchError(
            (Object _) => const <String, dynamic>{},
          )
        : const <String, dynamic>{};
    return HermesStatus(
      configured: true,
      reachable: reachable,
      capabilities: HermesCapabilitiesDto(
        runApproval: capabilities.runApproval,
        skills: capabilities.skills,
        toolsets: capabilities.toolsets,
        jobs: capabilities.jobs,
        jobsAdmin: capabilities.jobsAdmin,
        sessions: capabilities.sessions,
        inputImages: capabilities.inputImages,
        inputFiles: capabilities.inputFiles,
      ),
      details: details,
      connection: key,
    );
  }

  /// Signs in to a desktop gateway with native PKCE: the gateway's page
  /// opens in the system browser, and the tokens it gives back are kept
  /// with the other Hermes secrets.
  ///
  /// Asked for a connection no longer in use (another window switched it
  /// meanwhile), nothing opens: no sign-in lands on another connection.
  Future<HermesSettings> signIn(HermesSignInRequest request) async {
    connection.require(request.connection);
    final service = _container.read(hermesApiServiceProvider);
    if (service is! HermesDesktopApiService) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'save a desktop-gateway connection first',
      );
    }
    // Captured before sign-in starts: the writer is bound to this
    // connection's lifetime, so an edit or sign-out while the browser is open
    // revokes it instead of writing tokens onto a different connection.
    final writeCredentials = _config.nativeCredentialsWriter();
    try {
      await const HermesDesktopConnectionCoordinator().signInNative(
        _container.read(hermesConfigProvider),
        service: service,
        onCredentialsChanged: writeCredentials,
      );
    } on DioException catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.unauthorized,
        debugMessage: 'Hermes sign-in failed (${error.response?.statusCode})',
      );
    }
    _announce();
    return settings();
  }

  Future<HermesSettings> signOut() async {
    await _config.signOutDesktop();
    _announce();
    return settings();
  }

  // ---------------------------------------------------------------------------
  // Sessions
  // ---------------------------------------------------------------------------

  Future<HermesSessions> sessions() => _guard(() async {
    for (var attempt = 0; ; attempt++) {
      if (_container.read(hermesApiServiceProvider) == null) {
        return const HermesSessions();
      }
      // Sessions just opened are listed as their rows say.
      if (_adopting.isNotEmpty) {
        await Future.wait([
          for (final reading in _adopting.values)
            reading.catchError((Object _) {}),
        ]);
      }
      // Both lists are read from one connection: rows read before another
      // came into use are never kept, shown or read on for it.
      final generation = _serverGeneration;
      final read = await _readLists();
      if (generation == _serverGeneration) return _listed(read);
      if (attempt == 2) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          retryable: true,
          debugMessage: 'the Hermes connection changed; try again',
        );
      }
    }
  });

  Future<
    ({
      List<HermesSessionSummary> sessions,
      List<HermesSessionSummary> archived,
      bool archivedFailed,
    })
  >
  _readLists() async {
    _container
      ..invalidate(hermesSessionsProvider)
      ..invalidate(hermesArchivedSessionsProvider);
    final sessions = await readSettled(
      _container,
      hermesSessionsProvider.future,
    );
    // The archived row has its own failure, as on a phone: it never takes
    // the conversations with it, and says so with Try Again.
    try {
      final archived = await readSettled(
        _container,
        hermesArchivedSessionsProvider.future,
      );
      return (sessions: sessions, archived: archived, archivedFailed: false);
    } on Object {
      return (
        sessions: sessions,
        archived: const <HermesSessionSummary>[],
        archivedFailed: true,
      );
    }
  }

  /// The windows' lists from [read], the connection in use's: its rows,
  /// and the sessions opened past its page ([_opened]) as [_known] has
  /// them now, through the same filter.
  HermesSessions _listed(
    ({
      List<HermesSessionSummary> sessions,
      List<HermesSessionSummary> archived,
      bool archivedFailed,
    })
    read,
  ) {
    final (:sessions, :archived, :archivedFailed) = read;
    _onPage
      ..clear()
      ..addAll([
        for (final session in [...sessions, ...archived]) session.id,
      ]);
    for (final session in <HermesSessionSummary>[...sessions, ...archived]) {
      _known[session.id] = session;
      // In the gateway's page now: listed as any other.
      _opened.remove(session.id);
    }
    // Gone (deleted, or never this connection's): no longer listed.
    _opened.removeWhere((id) => !_known.containsKey(id));
    final opened = [
      for (final id in _opened)
        if (_known[id] case final session? when !session.hidden) session,
    ];
    final active = [
      ...sessions,
      for (final session in opened)
        if (!session.archived) session,
    ];
    final archivedRows = [
      ...archived,
      for (final session in opened)
        if (session.archived) session,
    ];
    // Scheduled agents' runs are left out here, as the phone's list leaves
    // them out, when a server could not leave them out itself; how many
    // is said, so a list of only runs does not read as empty.
    final showScheduled = _container
        .read(appSettingsProvider)
        .hermesShowScheduledSessions;
    final listed = hermesListedSessions(active, showScheduled: showScheduled);
    final archivedListed = hermesListedSessions(
      archivedRows,
      showScheduled: showScheduled,
    );
    // Read one after the other, a session archived in between is in both:
    // the later read, the archive, has it.
    final archivedIds = <String>{
      for (final session in archivedRows) session.id,
    };
    final shown = listed.where((s) => !archivedIds.contains(s.id));
    return HermesSessions(
      sessions: <HermesSessionDto>[
        // Pinned first, as the phone's list sections them.
        for (final session in shown)
          if (session.pinned) _sessionDto(session),
        for (final session in shown)
          if (!session.pinned) _sessionDto(session),
      ],
      archived: <HermesSessionDto>[
        for (final session in archivedListed) _sessionDto(session),
      ],
      archivedFailed: archivedFailed,
      hiddenScheduledRuns:
          active.length -
          listed.length +
          archivedRows.length -
          archivedListed.length,
    );
  }

  /// Tells the windows' sessions of [session], one no list shows (a
  /// scheduled agent's run), so it opens as any other: its owner decides
  /// whether it opens read-only.
  HermesSessionDto remember(HermesSessionSummary session) =>
      _sessionDto(_known[session.id] = session);

  HermesSessionDto _sessionDto(HermesSessionSummary session) =>
      HermesSessionDto(
        id: session.id,
        chatId: hermesChatId(session.id),
        title: session.title,
        preview: session.preview,
        listTitle: hermesSessionListTitle(session),
        updatedAtMs: session.updatedAt?.millisecondsSinceEpoch,
        pinned: session.pinned,
        archived: session.archived,
        hidden: session.hidden,
        source: session.source,
        running: _isRunning(session.id),
        unread: session.unread == null
            ? null
            : session.unread! && !_readOnScreen(session),
      );

  // ---------------------------------------------------------------------------
  // Read state
  // ---------------------------------------------------------------------------

  /// The session each window's view shows on screen, by `<window>/<view>`.
  final Map<String, String> _shown = <String, String>{};

  /// Sessions marked unread while on screen: they keep their dot until
  /// shown again.
  final Set<String> _unreadHere = <String>{};

  /// Each session's automatic read on its way to the gateway: a mark made
  /// meanwhile waits for it, so the mark is the last write.
  final Map<String, Future<void>> _reading = <String, Future<void>>{};

  /// [chatId] is what view [view] shows now (null: no chat, or not a
  /// Hermes one). A session coming on screen is read, as Hermes Desktop
  /// reads a session it opens, and while on screen it stays read: a turn
  /// that lands in it is read too.
  void setShown(String view, String? chatId) {
    final sessionId = chatId == null ? null : hermesSessionOf(chatId);
    final before = _shown[view];
    if (sessionId == null) {
      _shown.remove(view);
      return;
    }
    if (before == sessionId) return;
    _shown[view] = sessionId;
    // Shown again: a mark of unread made while it was on screen is spent.
    _unreadHere.remove(sessionId);
    final known = _known[sessionId];
    if (known != null && _onPage.contains(sessionId)) {
      _readOnScreen(known);
    } else {
      // Not on the gateway's page (never listed, kept past it, or pushed
      // off it since), where no list read refreshes it: its row is read
      // from the gateway now, and it is listed from then on.
      final reading = _adoptOpened(sessionId);
      _adopting[sessionId] = reading;
      unawaited(
        reading.whenComplete(() {
          if (identical(_adopting[sessionId], reading)) {
            _adopting.remove(sessionId);
          }
        }),
      );
    }
  }

  /// Sessions opened that the list's page does not hold (a search hit past
  /// the most recent), by id: listed from then on with their row in
  /// [_known], which every action keeps, so their menu and read state work
  /// as any other's. An id goes once the page holds it or its row is gone.
  final Set<String> _opened = <String>{};

  /// The rows of opened sessions being read now ([_adoptOpened]): a list
  /// read waits for them, so it lists (or leaves out) what they found.
  final Map<String, Future<void>> _adopting = <String, Future<void>>{};

  /// The sessions the gateway's last page listed (both lists): kept apart
  /// from [_known], whose rows outlive the page.
  final Set<String> _onPage = <String>{};

  /// Reads the row of session [sessionId], opened though no list holds it,
  /// from the connection in use; dropped if the server changes meanwhile.
  Future<void> _adoptOpened(String sessionId) async {
    final service = _container.read(hermesApiServiceProvider);
    if (service == null) return;
    final generation = _serverGeneration;
    final changes = _rowChanges[sessionId] ?? 0;
    final Map<String, dynamic>? row;
    try {
      row = await service.getSession(sessionId);
    } on Object catch (error) {
      DebugLogger.warning(
        'opened-session-row-failed',
        scope: 'hermes/sessions',
        data: {'errorType': error.runtimeType.toString()},
      );
      return;
    }
    if (generation != _serverGeneration ||
        !identical(_container.read(hermesApiServiceProvider), service) ||
        // On the page meanwhile: that row is the gateway's.
        _onPage.contains(sessionId) ||
        // Deleted, hidden, archived or renamed meanwhile, or still being:
        // what was read may be older than that, and is never kept.
        (_rowChanges[sessionId] ?? 0) != changes ||
        _rowsChanging.containsKey(sessionId)) {
      return;
    }
    if (row == null) {
      // Gone from the gateway (deleted elsewhere): no longer listed.
      if (_opened.remove(sessionId)) {
        _known.remove(sessionId);
        _announce();
      }
      return;
    }
    final summary = HermesSessionSummary.fromJson(row);
    if (summary == null || summary.id != sessionId) return;
    _known[sessionId] = summary;
    _opened.add(sessionId);
    _readOnScreen(summary);
    _announce();
  }

  /// How often each session was changed here (deleted, hidden, archived,
  /// pinned, marked, renamed), counted as each change begins and as it
  /// lands: a row read meanwhile is older than the change.
  final Map<String, int> _rowChanges = <String, int>{};

  void _rowChanged(String id) => _rowChanges[id] = (_rowChanges[id] ?? 0) + 1;

  /// The changes to each session's row still out: a row read while one is
  /// may predate it, whatever the count says at either end.
  final Map<String, int> _rowsChanging = <String, int>{};

  /// Whether [session] is read because it is on screen; reads it on the
  /// gateway when the gateway says otherwise.
  bool _readOnScreen(HermesSessionSummary session) {
    // Only the row the connection in use gave ([_known], emptied when
    // another comes into use) is read on: never one an earlier connection
    // said of a session.
    if (!identical(_known[session.id], session) ||
        session.unread != true ||
        _unreadHere.contains(session.id) ||
        !_shown.containsValue(session.id)) {
      return false;
    }
    if (!_reading.containsKey(session.id)) {
      final generation = _serverGeneration;
      final id = session.id;
      final read = () async {
        try {
          await _sessions().setUnread(session, false);
          if (generation != _serverGeneration) return;
          if (_known[id] case final known?) {
            _known[id] = known.copyWith(unread: false);
          }
          // The windows' lists still say unread.
          _announce();
        } on Object {
          // Read again when it next comes on screen or is listed.
        } finally {
          _reading.remove(id);
        }
      }();
      _reading[id] = read;
      unawaited(read);
    }
    return true;
  }

  /// The sessions the windows have been told of, by id: what an action on
  /// one changes from.
  final Map<String, HermesSessionSummary> _known =
      <String, HermesSessionSummary>{};

  /// Sessions with a turn of this daemon's running in them.
  final Set<String> _running = <String>{};

  bool _isRunning(String sessionId) {
    if (_running.contains(sessionId)) return true;
    // A Desktop Gateway also says when another app's turn runs in it.
    final service = _container.read(hermesApiServiceProvider);
    return service is HermesDesktopApiService &&
        service.turnStateFor(sessionId) == HermesDesktopTurnState.running;
  }

  /// A turn started or ended in [sessionId]: its row's spinner follows.
  void setRunning(String sessionId, bool running) {
    final changed = running
        ? _running.add(sessionId)
        : _running.remove(sessionId);
    if (changed) _announce();
  }

  /// Pins, archives or hides session [request.id], or undoes one of them,
  /// through the phone's own list controller (which keeps this device's
  /// way back to a session no Hermes list shows).
  Future<HermesSessions> update(HermesSessionUpdate request) =>
      _guard(() => _changingRow(request.id, () => _update(request)));

  /// Runs [change] to session [id]'s row, counted in [_rowChanges] as it
  /// begins and as it ends.
  Future<T> _changingRow<T>(String id, Future<T> Function() change) async {
    _rowChanged(id);
    _rowsChanging[id] = (_rowsChanging[id] ?? 0) + 1;
    try {
      return await change();
    } finally {
      final left = (_rowsChanging[id] ?? 1) - 1;
      if (left > 0) {
        _rowsChanging[id] = left;
      } else {
        _rowsChanging.remove(id);
      }
      _rowChanged(id);
    }
  }

  Future<HermesSessions> _update(HermesSessionUpdate request) async {
    final generation = _serverGeneration;
    var session = await _summary(request.id);
    _stillServer(generation);
    final controller = _sessions();
    if (request.hidden case final hidden?) {
      await controller.setHidden(session, hidden);
      _stillServer(generation);
      session = session.copyWith(
        hidden: hidden,
        pinned: hidden && session.pinned ? false : null,
      );
    }
    if (request.archived case final archived?) {
      await controller.setArchived(session, archived);
      _stillServer(generation);
      session = session.copyWith(
        archived: archived,
        pinned: archived && session.pinned ? false : null,
      );
    }
    if (request.pinned case final pinned?) {
      await controller.setPinned(session, pinned);
      _stillServer(generation);
      session = session.copyWith(pinned: pinned);
    }
    if (request.unread case final unread?) {
      session = await _setUnread(session, unread);
    }
    _stillServer(generation);
    _known[session.id] = session;
    _announce();
    return sessions();
  }

  /// Mark All as Read: each listed session with news (archived ones
  /// too) marked read on the gateway as Mark as Read marks one; one the
  /// gateway refuses keeps its mark and is counted, and the rest go on.
  /// Only the sessions listed: the gateway's one page. Another connection
  /// coming into use stops it; what it marked stays marked.
  Future<HermesMarkedAllRead> markAllRead() => _guard(() async {
    final began = connection.current;
    final generation = _serverGeneration;
    final listed = await sessions();
    var notMarked = 0;
    for (final listedSession in [...listed.sessions, ...listed.archived]) {
      if (listedSession.unread != true) continue;
      final id = listedSession.id;
      try {
        await _changingRow(id, () async {
          final session = await _summary(id);
          _stillServer(generation);
          _known[id] = await _setUnread(session, false);
          _stillServer(generation);
        });
      } on Object catch (error) {
        connection.stillCurrent(began);
        _stillServer(generation);
        notMarked++;
        DebugLogger.warning(
          'mark-all-read-refused',
          scope: 'daemon/hermes',
          data: {'error': error.runtimeType.toString()},
        );
      }
    }
    _announce();
    return HermesMarkedAllRead(
      sessions: await sessions(),
      notMarked: notMarked,
    );
  });

  /// Mark as Read or Mark as Unread of [session] on the gateway, as
  /// [update] makes it.
  Future<HermesSessionSummary> _setUnread(
    HermesSessionSummary session,
    bool unread,
  ) async {
    final controller = _sessions();
    if (session.unread == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'this Hermes server keeps no read state',
      );
    }
    // Asked of the connection in use now: after each wait, another
    // connection's gateway is never written to, nor its list filled.
    final began = connection.current;
    // A mark made on screen holds until the session is shown again;
    // a refused one puts back what was there.
    final markedBefore = _unreadHere.contains(session.id);
    if (unread && _shown.containsValue(session.id)) {
      _unreadHere.add(session.id);
    } else if (!unread) {
      _unreadHere.remove(session.id);
    }
    try {
      // An automatic read still out lands first, or it would undo a
      // Mark as Unread made after it.
      await _reading[session.id];
      connection.stillCurrent(began);
      await controller.setUnread(session, unread);
      connection.stillCurrent(began);
    } on Object {
      if (connection.current == began) {
        if (markedBefore) {
          _unreadHere.add(session.id);
        } else {
          _unreadHere.remove(session.id);
        }
      }
      rethrow;
    }
    return session.copyWith(unread: unread);
  }

  /// The sessions hidden from every list, newest first: Hidden Chats.
  Future<HermesSessions> hidden() => _guard(() async {
    if (_container.read(hermesApiServiceProvider) == null) {
      return const HermesSessions();
    }
    _container.invalidate(hermesHiddenSessionsProvider);
    final hidden = await readSettled(
      _container,
      hermesHiddenSessionsProvider.future,
    );
    return HermesSessions(
      sessions: <HermesSessionDto>[
        for (final session in hidden)
          _sessionDto(_known[session.id] = session.copyWith(hidden: true)),
      ],
    );
  });

  /// Refuses what was asked under [generation] once another connection or
  /// server is in use: nothing it read is kept for the new one.
  void _stillServer(int generation) {
    if (generation != _serverGeneration) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        retryable: true,
        debugMessage: 'the Hermes connection changed; try again',
      );
    }
  }

  /// Session [id] as the windows were last told of it, or as Hermes lists
  /// it now (a hidden one included).
  Future<HermesSessionSummary> _summary(String id) async {
    if (_known[id] case final known?) return known;
    await sessions();
    if (_known[id] == null) await hidden();
    if (_known[id] case final known?) return known;
    // No list holds it (a search hit past the gateway's page): its row is
    // read from the connection in use, and dropped if that changes meanwhile.
    final service = _container.read(hermesApiServiceProvider);
    if (service != null) {
      final generation = _serverGeneration;
      final row = await service.getSession(id);
      _stillServer(generation);
      final summary = row == null ? null : HermesSessionSummary.fromJson(row);
      if (summary != null && summary.id == id) return summary;
    }
    throw RpcError(
      code: ConduitErrorCodes.notFound,
      args: <String, String>{'sessionId': id},
      debugMessage: 'no such Hermes session',
    );
  }

  Future<HermesSessions> rename(HermesRename request) =>
      _guard(() => _changingRow(request.id, () => _rename(request)));

  Future<HermesSessions> _rename(HermesRename request) async {
    final generation = _serverGeneration;
    final title = request.title.trim();
    await _sessions().rename(request.id, title);
    _stillServer(generation);
    // A session opened past the list keeps its row here.
    if (_known[request.id] case final known?) {
      _known[request.id] = known.copyWith(title: title);
    }
    _announce();
    return sessions();
  }

  Future<HermesSessions> delete(String id) =>
      _guard(() => _changingRow(id, () => _delete(id)));

  Future<HermesSessions> _delete(String id) async {
    final generation = _serverGeneration;
    final deleted = await deleteHermesSessionLeavingIt(_container, id);
    // Refused because another connection came into use: nothing of the
    // new one's is dropped.
    if (!deleted) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        retryable: true,
        debugMessage: 'the Hermes connection changed; try again',
      );
    }
    _stillServer(generation);
    _transcripts.remove(id);
    _previous.remove(id);
    _paging.remove(id);
    _pagingMoved.remove(id);
    _titles.remove(id);
    _known.remove(id);
    _opened.remove(id);
    _running.remove(id);
    _announce();
    return sessions();
  }

  /// A read-only session's chat [request.chatId], continued in a session
  /// this app owns; answers with it, to open. Continue Here is Hermes's
  /// fork: every message, in a session the API server owns, which ends the
  /// original in the other app. Continue in a Copy is a new session that
  /// leaves the other app's chat alone; Hermes never stores the history a
  /// REST turn replays, so the copied messages are kept on this device as
  /// the copy's earlier messages (as the phone's notice does).
  Future<HermesSessionDto> continueChat(HermesContinue request) =>
      _guard(() async {
        final sessionId = hermesSessionOf(request.chatId);
        final service = _container.read(hermesApiServiceProvider);
        if (sessionId == null || service == null) {
          throw RpcError(
            code: ConduitErrorCodes.invalidParams,
            args: <String, String>{'chatId': request.chatId},
            debugMessage: 'not a Hermes chat',
          );
        }
        final title = await titleOf(sessionId) ?? '';
        if (!request.copy) {
          final forked = await fork(sessionId);
          return forked.title.isEmpty ? forked.copyWith(title: title) : forked;
        }
        // Read before anything is asked: the copy's messages are kept for
        // the connection that made it. A connection that keeps none (a
        // Desktop Gateway) would make an empty copy, so none is made.
        final identity = hermesSessionConnectionIdentity(
          service,
          _config.documentTrustPrincipalId(),
        ).connectionIdentity;
        final store = hermesCopiedHistoryFor(_container, service, identity);
        if (store == null || identity == null) {
          throw RpcError(
            code: ConduitErrorCodes.unsupported,
            args: <String, String>{'chatId': request.chatId},
            debugMessage: 'this Hermes connection keeps no copied messages',
          );
        }
        final transcript = await service.getSessionMessages(sessionId);
        // Untitled: Hermes refuses a second session with the same title.
        final copyId = await service.createSession();
        try {
          await saveHermesCopyHistory(
            store: store,
            connectionIdentity: identity,
            service: service,
            sessionId: copyId,
            transcript: transcript,
          );
        } on HermesCopyHistoryException catch (error) {
          _container.invalidate(hermesSessionsProvider);
          _announce();
          throw RpcError(
            code: ConduitErrorCodes.conflict,
            retryable: true,
            debugMessage: 'the copy could not keep its messages: $error',
          );
        }
        final copy = HermesSessionSummary(
          id: copyId,
          title: title,
          source: kHermesApiOwnedSessionSources.first,
          updatedAt: DateTime.now(),
        );
        _known[copyId] = copy;
        _titles[copyId] = title;
        _container.invalidate(hermesSessionsProvider);
        _announce();
        return _sessionDto(copy);
      });

  /// A branch made from a chat (Branch from Here), or another session
  /// this app made, told of before Hermes lists it: its title, and the
  /// earlier messages it opens with on REST (saved on this device).
  Future<HermesSessionDto> adopt(
    HermesSessionSummary session, {
    List<Map<String, dynamic>>? transcript,
  }) async {
    var summary = session;
    if (transcript != null) {
      final service = _container.read(hermesApiServiceProvider);
      final identity = service == null
          ? null
          : hermesSessionConnectionIdentity(
              service,
              _config.documentTrustPrincipalId(),
            ).connectionIdentity;
      final store = service == null
          ? null
          : hermesCopiedHistoryFor(_container, service, identity);
      if (service != null && store != null && identity != null) {
        await saveHermesCopyHistory(
          store: store,
          connectionIdentity: identity,
          service: service,
          sessionId: session.id,
          transcript: transcript,
        );
      }
    }
    if (summary.title.isNotEmpty) _titles[summary.id] = summary.title;
    summary = _known[summary.id] = summary;
    _transcripts.remove(summary.id);
    _paging.remove(summary.id);
    _pagingMoved.remove(summary.id);
    _container.invalidate(hermesSessionsProvider);
    _announce();
    return _sessionDto(summary);
  }

  /// What session [sessionId]'s chat is, beside its messages.
  HermesChatDto chatState(String sessionId) {
    final owner = _container.read(hermesReadOnlySessionsProvider)[sessionId];
    return HermesChatDto(
      sessionId: sessionId,
      readOnly: owner != null,
      owner: owner == null || owner.trim().isEmpty
          ? ''
          : hermesSessionSourceName(owner),
      bot: botChats?.botOf(sessionId),
    );
  }

  /// What a Hermes chat offers: its history's actions, unless another
  /// Hermes app owns it (Undo needs a Desktop Gateway, whose session keeps
  /// the transcript); and, whoever owns it, its agent's work and its
  /// context window and usage.
  ChatAbilities abilities(String sessionId) {
    final service = _container.read(hermesApiServiceProvider);
    final readOnly = chatState(sessionId).readOnly;
    final gateway = service is HermesDesktopApiService;
    return ChatAbilities(
      branchFromHere: !readOnly,
      undoLastTurn: !readOnly && gateway,
      // A Desktop Gateway keeps every message of a session, which Hermes
      // Desktop exports as one JSON file.
      export: gateway,
      exportJsonOnly: gateway,
      // Restoring changes files where the session works; another app's
      // session is left to it.
      rollback: !readOnly && gateway,
      hermesWork: service != null,
      hermesContext: service != null,
    );
  }

  // ---------------------------------------------------------------------------
  // Search, export and checkpoints
  // ---------------------------------------------------------------------------

  /// The Desktop Gateway's full-text search of its sessions. Not offered
  /// (`offered` false) without one, or when its gateway has no search; an
  /// answer from a connection no longer in use is dropped.
  ///
  /// Asked to [HermesSessionSearch.matchTitles], a connection that cannot
  /// search answers as the phone's list does: the listed sessions whose
  /// titles match, and why.
  Future<HermesSessionSearchResults> search(HermesSessionSearch request) =>
      _guard(() async {
        final service = _container.read(hermesApiServiceProvider);
        if (service is! HermesDesktopApiService) {
          return request.matchTitles && service != null
              ? _titleMatches(
                  service,
                  request.query,
                  HermesSearchTitlesOnly.noServerSearch,
                )
              : const HermesSessionSearchResults();
        }
        final generation = _serverGeneration;
        final List<HermesSessionSearchHit> hits;
        try {
          hits = await service.searchSessions(
            request.query,
            limit: request.limit,
          );
        } on HermesSessionSearchUnavailable {
          return request.matchTitles
              ? _titleMatches(
                  service,
                  request.query,
                  HermesSearchTitlesOnly.noServerSearch,
                )
              : const HermesSessionSearchResults();
        } on Object {
          if (!request.matchTitles) rethrow;
          return _titleMatches(
            service,
            request.query,
            HermesSearchTitlesOnly.unreachable,
          );
        }
        if (generation != _serverGeneration ||
            !identical(_container.read(hermesApiServiceProvider), service)) {
          return const HermesSessionSearchResults();
        }
        // The phone's list leaves out what this device hid, which Hermes's
        // search still finds.
        final hiddenHere = request.matchTitles
            ? hermesSessionsHiddenHere(service)
            : const <String>{};
        return HermesSessionSearchResults(
          offered: true,
          hits: [
            for (final hit in hits)
              if (!hiddenHere.contains(hit.sessionId))
                HermesSessionSearchHitDto(
                  sessionId: hit.sessionId,
                  chatId: hermesChatId(hit.sessionId),
                  title: hit.title,
                  snippet: hit.snippet,
                  updatedAtMs: hit.updatedAt?.millisecondsSinceEpoch,
                  archived: hit.archived,
                ),
          ],
        );
      });

  /// The listed sessions of [service]'s connection whose titles hold
  /// [query] ([hermesSessionTitleMatches]), as hits; none once another
  /// connection is in use.
  Future<HermesSessionSearchResults> _titleMatches(
    HermesBackendService service,
    String query,
    HermesSearchTitlesOnly why,
  ) async {
    final generation = _serverGeneration;
    final listed = <HermesSessionSummary>[];
    for (final (future, held) in [
      (
        hermesSessionsProvider.future,
        () => _container.read(hermesSessionsProvider).value,
      ),
      (
        hermesArchivedSessionsProvider.future,
        () => _container.read(hermesArchivedSessionsProvider).value,
      ),
    ]) {
      try {
        listed.addAll(await readSettled(_container, future));
      } on Object {
        // A read that failed (offline) leaves the rows the list last held,
        // which the windows still show: their titles match, while that
        // list was this connection's (`_rowsOf` on the phone).
        final rows = held();
        if (rows != null && identical(hermesSessionListOwner(rows), service)) {
          listed.addAll(rows);
        }
      }
    }
    if (generation != _serverGeneration ||
        !identical(_container.read(hermesApiServiceProvider), service)) {
      return const HermesSessionSearchResults();
    }
    final found = hermesSessionTitleMatches(
      listed,
      query,
      showScheduled: _container
          .read(appSettingsProvider)
          .hermesShowScheduledSessions,
      hiddenHere: hermesSessionsHiddenHere(service),
    );
    return HermesSessionSearchResults(
      titlesOnly: why,
      hits: [
        for (final session in found)
          HermesSessionSearchHitDto(
            sessionId: session.id,
            chatId: hermesChatId(session.id),
            title: session.title,
            updatedAtMs: session.updatedAt?.millisecondsSinceEpoch,
            archived: session.archived,
          ),
      ],
    );
  }

  HermesDesktopApiService _gateway() {
    final service = _container.read(hermesApiServiceProvider);
    if (service is HermesDesktopApiService) return service;
    throw const RpcError(
      code: ConduitErrorCodes.unsupported,
      debugMessage: 'needs a Desktop Gateway connection',
    );
  }

  /// Session [sessionId] as a JSON file, as Hermes Desktop exports one.
  Future<ChatExportFile> export(String sessionId, {DateTime? now}) =>
      _guard(() async {
        final service = _gateway();
        final title = await titleOf(sessionId);
        final String content;
        try {
          content = await service.exportSession(sessionId, title: title);
        } on HermesExportTooLarge catch (error) {
          throw RpcError(
            code: ConduitErrorCodes.invalidParams,
            debugMessage: error.toString(),
          );
        }
        return ChatExportFile(
          fileName: chatExportFileName(
            title ?? '',
            now ?? DateTime.now(),
            'json',
          ),
          content: content,
          mimeType: 'application/json',
        );
      });

  /// Hermes chat [request.chatId]'s checkpoints, newest first, from the
  /// connection the window asks under.
  Future<HermesCheckpointList> checkpoints(HermesCheckpointsQuery request) =>
      _guard(() async {
        connection.require(request.connection);
        final began = connection.current;
        final service = _gateway();
        final list = await service.listCheckpoints(
          _sessionOfChat(request.chatId),
        );
        connection.stillCurrent(began);
        return HermesCheckpointList(
          enabled: list.enabled,
          checkpoints: [
            for (final checkpoint in list.checkpoints)
              HermesCheckpointDto(
                hash: checkpoint.hash,
                takenAtMs: checkpoint.timestamp?.millisecondsSinceEpoch,
                message: checkpoint.message,
              ),
          ],
        );
      });

  /// What restoring a checkpoint of [request.chatId] would change.
  Future<HermesCheckpointDiffDto> checkpointDiff(HermesCheckpointRef request) =>
      _guard(() async {
        connection.require(request.connection);
        final began = connection.current;
        final diff = await _gateway().checkpointDiff(
          _sessionOfChat(request.chatId),
          request.hash,
        );
        connection.stillCurrent(began);
        return HermesCheckpointDiffDto(
          stat: diff.stat,
          diff: diff.diff,
          files: diff.files,
        );
      });

  /// Puts [request.chatId]'s working directory back to a checkpoint, on the
  /// machine of the connection [request.connection] names, or not at all:
  /// refused without one, once the connection in use is another, and for
  /// another app's session. `TurnsService.restoreHermesCheckpoint` calls it
  /// with the chat idle, and refreshes the chat when the restore also took
  /// turns off it.
  Future<HermesCheckpointRestored> restoreCheckpoint(
    HermesCheckpointRef request,
  ) => _guard(() async {
    final sessionId = _sessionOfChat(request.chatId);
    final asked = request.connection;
    if (asked == null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a restore names the connection it was confirmed for',
      );
    }
    connection.require(asked);
    if (chatState(sessionId).readOnly) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'another Hermes app owns this session',
      );
    }
    final result = await _gateway().restoreCheckpoint(sessionId, request.hash);
    return HermesCheckpointRestored(
      success: result.success,
      error: result.success ? null : result.error,
      restoredFiles: result.restoredFiles,
      skippedUserEdits: result.skippedUserEdits,
      historyRemoved: result.historyRemoved,
    );
  });

  String _sessionOfChat(String chatId) =>
      hermesSessionOf(chatId) ??
      (throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'chatId': chatId},
        debugMessage: 'not a Hermes chat',
      ));

  /// A copy of a session to go on from; answers with the copy.
  Future<HermesSessionDto> fork(String id) => _guard(() async {
    final forked = await _sessions().fork(id);
    if (forked == null) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: 'the session could not be forked',
      );
    }
    _announce();
    final all = await sessions();
    return all.sessions.firstWhere(
      (s) => s.id == forked,
      orElse: () => HermesSessionDto(id: forked, chatId: hermesChatId(forked)),
    );
  });

  HermesSessionsController _sessions() =>
      _container.read(hermesSessionsProvider.notifier);

  // ---------------------------------------------------------------------------
  // Transcripts
  // ---------------------------------------------------------------------------

  /// Each open session's messages: read from Hermes once, then kept as
  /// turns add to them. Hermes is where they are stored; this is what the
  /// window is shown between reads.
  final Map<String, List<ChatMessage>> _transcripts =
      <String, List<ChatMessage>>{};

  /// [transcript] as the gateway answered it, or null when no Hermes
  /// client is there to ask (Hermes off): never read as an empty chat by
  /// what only a real read may settle (a chat a restore left stale).
  Future<List<ChatMessage>?> gatewayTranscript(
    String sessionId, {
    bool reload = false,
  }) async {
    if (_container.read(hermesApiServiceProvider) == null) return null;
    return transcript(sessionId, reload: reload);
  }

  /// Tail-first paging state per session (Desktop Gateway sessions & Bot Chats).
  final Map<String, HermesTranscriptPagingState> _paging =
      <String, HermesTranscriptPagingState>{};

  /// Sessions whose paged window the session may have moved under since it
  /// was read: a [forget] (a settled turn, an undo, a restore) that no read
  /// followed, as when the chat stays open. Their next older page starts
  /// from the window read again ([_rebasedPaging]).
  final Set<String> _pagingMoved = <String>{};

  bool hasOlder(String sessionId) => _paging[sessionId]?.hasOlder ?? false;

  /// The window [transcript] and [loadOlder] keep for [sessionId], as a
  /// value that is new each time either changes it.
  Object? pagedWindow(String sessionId) => _paging[sessionId];

  Future<List<ChatMessage>> transcript(
    String sessionId, {
    bool reload = false,
  }) async {
    final cached = _transcripts[sessionId];
    if (cached != null && !reload) return List<ChatMessage>.of(cached);
    final generation = _serverGeneration;
    final forgotten = _forgets[sessionId] ?? 0;
    final service = _container.read(hermesApiServiceProvider);
    if (service == null) return const <ChatMessage>[];
    final identity = hermesSessionConnectionIdentity(
      service,
      _config.documentTrustPrincipalId(),
    ).connectionIdentity;
    final List<Map<String, dynamic>> raw;
    HermesTranscriptPagingState? nextPaging;
    if (service is HermesDesktopApiService) {
      final page = await _guard(
        () => service.getSessionMessagesPage(sessionId),
      );
      final wasShortened = [
        service.takeShortenedTranscript(sessionId),
        service.takeCompactedTranscript(sessionId),
      ].any((taken) => taken);
      final existing = _paging[sessionId];
      final merged = mergeHermesTranscriptTailPage(
        existingRaw: existing?.loadedRaw ?? const [],
        freshPage: page,
        existingHasOlder: existing?.hasOlder ?? false,
        existingNextOffset: existing?.nextOffset,
        existingNextCursor: existing?.nextCursor,
        shortened: wasShortened,
      );
      raw = merged.raw;
      nextPaging = HermesTranscriptPagingState(
        sessionId: sessionId,
        loadedRaw: merged.raw,
        hasOlder: merged.hasOlder,
        nextOffset: merged.nextOffset,
        nextCursor: merged.nextCursor,
        honoredLatest: page.honoredLatest,
        byCursor: page.byCursor,
      );
    } else {
      // A REST copy opens with the earlier messages this device keeps for it.
      raw = await _guard(
        () async => withHermesCopiedHistory(
          hermesCopiedHistoryFor(_container, service, identity),
          identity,
          sessionId,
          await service.getSessionMessages(sessionId),
        ),
      );
    }
    final read = hermesMessagesToChatMessages(
      raw,
      modelId: kHermesDefaultModelId,
      trustedLocalDocumentKeys: identity == null
          ? const <String>{}
          : HermesLocalDocumentTrustStore.trustedDocumentKeys(
              connectionIdentity: identity,
              sessionId: sessionId,
            ),
      sensitiveValues: service.config.sensitiveValues,
    );
    // Hermes's rows carry no ids of their own, so each read names them
    // anew: what a window or a chat's scope already calls a message keeps
    // that name, or a reply chosen in the window is not found in the
    // scope (Branch from Here, edit).
    // Answered after the connection or server changed: the last server's
    // messages, never shown or kept for this one.
    if (generation != _serverGeneration) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the Hermes connection changed during the read',
      );
    }
    final messages = keepHermesMessageIds(
      read,
      _transcripts[sessionId] ?? _previous.remove(sessionId),
      earlier: _lastRead[sessionId],
    );
    // Another Hermes app's session opens read-only on REST, as on a phone.
    final summary = _known[sessionId];
    final readOnly =
        summary != null &&
        await hermesSessionOpensReadOnly(_container, service, summary);
    // Finding that out can wait on the server: checked again after it, so
    // nothing of the last server is marked or kept for the next.
    if (generation != _serverGeneration) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the Hermes connection changed during the read',
      );
    }
    if (readOnly) {
      _container
          .read(hermesReadOnlySessionsProvider.notifier)
          .mark(sessionId, source: summary.source);
    }
    // A read that a forget overtook (a restore took turns off meanwhile)
    // holds what is gone: returned to its caller, never kept for the next.
    if ((_forgets[sessionId] ?? 0) == forgotten) {
      _transcripts[sessionId] = messages;
      _lastRead[sessionId] = messages;
      if (nextPaging != null) {
        _paging[sessionId] = nextPaging;
      } else {
        _paging.remove(sessionId);
      }
      _pagingMoved.remove(sessionId);
    }
    return List<ChatMessage>.of(messages);
  }

  /// How often each session's transcript was forgotten ([forget]).
  final Map<String, int> _forgets = <String, int>{};

  /// Fetches the next older page of [sessionId]'s transcript from Hermes,
  /// prepends it onto the cached transcript, and returns the newly loaded
  /// messages (or the full replacement when the server reset its cursor).
  ///
  /// Once nothing older remains, the answer is the window this chat holds:
  /// windows share it, so the first of two to ask pages for both, and the
  /// second fills what it missed rather than being told there is nothing.
  Future<({List<ChatMessage> messages, bool hasOlder, bool reset})> loadOlder(
    String sessionId,
  ) async {
    // A change made while a read is out (an undo, an edit, a settled turn:
    // [forget]; a refresh that replaced the window) moves the window that
    // read was asked for: its answer is dropped, and the read made again
    // from the window as it now is, a few times.
    for (var attempt = 0; attempt < 3; attempt++) {
      final older = await _loadOlderOnce(
        sessionId,
        forgotten: forgets(sessionId),
      );
      if (older != null) return older;
    }
    throw const RpcError(
      code: ConduitErrorCodes.conflict,
      retryable: true,
      debugMessage: 'the chat kept changing while its older page was read',
    );
  }

  /// One [loadOlder] read; null when [sessionId] was forgotten while it was
  /// out, as the [forgotten] count says, or its window was replaced.
  Future<({List<ChatMessage> messages, bool hasOlder, bool reset})?>
  _loadOlderOnce(String sessionId, {required int forgotten}) async {
    final kept = _paging[sessionId];
    if (kept == null) {
      return (messages: const <ChatMessage>[], hasOlder: false, reset: false);
    }
    var paging = kept;
    final generation = _serverGeneration;
    final service = _container.read(hermesApiServiceProvider);
    if (service is! HermesDesktopApiService) {
      return (messages: const <ChatMessage>[], hasOlder: false, reset: false);
    }
    if (_pagingMoved.remove(sessionId)) {
      try {
        paging = await _guard(() => _rebasedPaging(service, kept));
      } on Object {
        _pagingMoved.add(sessionId);
        rethrow;
      }
      if (generation != _serverGeneration) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the Hermes connection changed during the read',
        );
      }
      if (forgets(sessionId) != forgotten) return null;
      _paging[sessionId] = paging;
    }
    final identity = hermesSessionConnectionIdentity(
      service,
      _config.documentTrustPrincipalId(),
    ).connectionIdentity;
    final trustedKeys = identity == null
        ? const <String>{}
        : HermesLocalDocumentTrustStore.trustedDocumentKeys(
            connectionIdentity: identity,
            sessionId: sessionId,
          );
    if (!paging.hasOlder) {
      // Windows of one chat are indistinguishable here, since a request names
      // no window: while older pages remain, two windows can be handed pages
      // one behind each other, and only a chat read again fills the gap.
      final whole = _namedWindow(
        sessionId,
        hermesMessagesToChatMessages(
          paging.loadedRaw,
          modelId: kHermesDefaultModelId,
          trustedLocalDocumentKeys: trustedKeys,
          sensitiveValues: service.config.sensitiveValues,
        ),
      );
      return (
        messages: List<ChatMessage>.of(whole),
        hasOlder: false,
        reset: false,
      );
    }
    final olderPage = await _guard(
      () => service.getSessionMessagesPage(
        sessionId,
        offset: paging.nextOffset ?? 0,
        cursor: paging.nextCursor,
        before: paging.nextCursor == null
            ? hermesOldestRowId(paging.loadedRaw)
            : null,
      ),
    );
    if (generation != _serverGeneration) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the Hermes connection changed during the read',
      );
    }
    if (forgets(sessionId) != forgotten) return null;
    final latestPaging = _paging[sessionId];
    if (latestPaging == null) {
      return (messages: const <ChatMessage>[], hasOlder: false, reset: false);
    }
    // The page was read behind the window's oldest row: a refresh that
    // replaced the window meanwhile leaves it following nothing, and it is
    // read again behind the window as it now is.
    if (paging.nextCursor == null &&
        hermesOldestRowId(latestPaging.loadedRaw) !=
            hermesOldestRowId(paging.loadedRaw)) {
      return null;
    }
    final prepended = prependHermesOlderTranscriptPage(
      latestPaging.loadedRaw,
      olderPage,
    );
    if (hermesOlderPageStalled(
      olderPage,
      // The cursor this call sent: a second call asking the same one is
      // answered the page the first already took, which is no stall.
      askedCursor: paging.nextCursor,
      addedRows: prepended.keptOlder.isNotEmpty,
    )) {
      throw const RpcError(
        code: ConduitErrorCodes.internal,
        debugMessage: 'the gateway answered with the page just read',
      );
    }
    final existing = _transcripts[sessionId] ?? const <ChatMessage>[];
    final List<ChatMessage> returned;
    final List<ChatMessage> updated;
    // Mapped as one record: an older page can end with the call whose
    // result opens the page already read, and only a whole read pairs the
    // two.
    final mapped = hermesMessagesToChatMessages(
      prepended.raw,
      modelId: kHermesDefaultModelId,
      trustedLocalDocumentKeys: trustedKeys,
      sensitiveValues: service.config.sensitiveValues,
    );
    if (prepended.reset || !prepended.hasOlder) {
      // Nothing older remains (or the server reset its rows): the answer is
      // the whole window in its own order, so a window that missed pages
      // while another paged takes them now, and one whose rows were
      // forgotten gets the window rather than the page alone.
      updated = _namedWindow(sessionId, mapped);
      returned = updated;
    } else {
      final named = keepHermesMessageIds(
        mapped,
        existing,
        earlier: _lastRead[sessionId],
      );
      final existingIds = <String>{for (final message in existing) message.id};
      // The page's own rows, not the window's: the caller adds what it is
      // given before what it holds, so the rows it already has are already
      // there.
      final olderRowIds = <int>{
        for (final row in prepended.keptOlder) ?hermesTranscriptRowId(row),
      };
      final olderMessages = <ChatMessage>[
        for (final message in named)
          if (!existingIds.contains(message.id) &&
              (olderRowIds.isEmpty ||
                  hermesChatMessageRowId(message) == null ||
                  olderRowIds.contains(hermesChatMessageRowId(message))))
            message,
      ];
      returned = olderMessages;
      updated = <ChatMessage>[...olderMessages, ...existing];
    }
    final nextPaging = HermesTranscriptPagingState(
      sessionId: sessionId,
      loadedRaw: prepended.raw,
      hasOlder: prepended.hasOlder,
      nextOffset: prepended.nextOffset,
      nextCursor: prepended.nextCursor,
      honoredLatest: latestPaging.honoredLatest,
      byCursor: latestPaging.byCursor,
    );
    // A window that already used up the older rows is not walked back by a
    // page another window asked for earlier.
    _paging[sessionId] =
        !latestPaging.hasOlder && nextPaging.hasOlder
        ? latestPaging
        : nextPaging;
    // A settle or an undo drops the kept transcript, and the window this page
    // came from predates the reply: the next read fetches Hermes's own record
    // rather than this page's rows standing in for it. Read here, not when
    // the page was asked for: one may have landed while it was out.
    if (_transcripts.containsKey(sessionId)) {
      _transcripts[sessionId] = updated;
      _lastRead[sessionId] = updated;
    }
    return (
      messages: List<ChatMessage>.of(returned),
      hasOlder: prepended.hasOlder,
      reset: prepended.reset,
    );
  }

  /// [paging]'s window as Hermes now holds it: its rows from the window's
  /// oldest on, read again newest first. An undo or an edit took rows off
  /// the session's end, or a reply added some, so the offset of the next
  /// older page is the count of those rows, and only they may make up the
  /// window an older page completes. Each read behind the newest page must
  /// meet the rows read before it ([readHermesRowsBefore]); one that cannot
  /// fails the rebase, and the window stays as it was for the next ask to
  /// try again. A window paged by cursor (a Bot Chat) is not moved by
  /// offsets and stays as it is.
  Future<HermesTranscriptPagingState> _rebasedPaging(
    HermesDesktopApiService service,
    HermesTranscriptPagingState paging,
  ) async {
    if (!paging.honoredLatest || paging.byCursor || paging.nextCursor != null) {
      return paging;
    }
    final from = hermesOldestRowId(paging.loadedRaw);
    if (from == null) return paging;
    bool atOrAfter(Map<String, dynamic> row) =>
        (hermesTranscriptRowId(row) ?? from) >= from;
    var page = await service.getSessionMessagesPage(paging.sessionId);
    if (!page.honoredLatest || page.byCursor) return paging;
    final window = <Map<String, dynamic>>[];
    for (var reads = 1; ; reads++) {
      final rows = [...page.leading, ...page.messages];
      final reached = rows.any(
        (row) => (hermesTranscriptRowId(row) ?? from) <= from,
      );
      window.insertAll(0, [
        for (final row in rows)
          if (atOrAfter(row)) row,
      ]);
      if (reached || !page.hasOlder || rows.isEmpty) {
        final hasOlder = page.hasOlder || rows.any((row) => !atOrAfter(row));
        return HermesTranscriptPagingState(
          sessionId: paging.sessionId,
          loadedRaw: window,
          hasOlder: hasOlder,
          nextOffset: hasOlder ? window.length : null,
          honoredLatest: true,
        );
      }
      final anchor = window.isEmpty
          ? null
          : hermesTranscriptRowId(window.first);
      // As many pages as a chat's whole read takes.
      if (anchor == null || reads >= 400) {
        throw StateError(
          'This Hermes chat could not be read again from here. Try again.',
        );
      }
      page = await service.getSessionMessagesPage(
        paging.sessionId,
        offset: window.length,
        before: anchor,
      );
    }
  }

  /// [window], [sessionId]'s whole loaded window mapped afresh, under the
  /// ids the chat already knows its messages by. The chat's own copy (the
  /// scope's, which [forget] keeps until a read) names the part from its
  /// first row on, its turns lined up from there: a turn that settled here
  /// has no row ids, so only its place names it. The last read names the
  /// rest.
  List<ChatMessage> _namedWindow(String sessionId, List<ChatMessage> window) {
    final known = _transcripts[sessionId] ?? _previous[sessionId];
    final earlier = _lastRead[sessionId];
    final firstRow = known
        ?.map(hermesChatMessageRowId)
        .firstWhere((rowId) => rowId != null, orElse: () => null);
    final at = firstRow == null
        ? -1
        : window.indexWhere(
            (message) => hermesChatMessageRowId(message) == firstRow,
          );
    if (at <= 0) return keepHermesMessageIds(window, known, earlier: earlier);
    return [
      ...keepHermesMessageIds(window.sublist(0, at), earlier),
      ...keepHermesMessageIds(window.sublist(at), known, earlier: earlier),
    ];
  }

  /// Each session's last read, whose ids a tool step's rows keep.
  final Map<String, List<ChatMessage>> _lastRead =
      <String, List<ChatMessage>>{};

  /// How many times [sessionId]'s transcript was dropped ([forget]): a read
  /// that began before the last of them may hold turns it took off.
  int forgets(String sessionId) => _forgets[sessionId] ?? 0;

  /// Drops what is kept of [sessionId]'s transcript, so the next read is
  /// Hermes's own record: a turn has added to it there. Its messages'
  /// ids -- [latest]'s, the chat scope's, when given -- name the same
  /// messages in that read.
  void forget(String sessionId, {List<ChatMessage>? latest}) {
    _forgets[sessionId] = (_forgets[sessionId] ?? 0) + 1;
    if (_paging.containsKey(sessionId)) _pagingMoved.add(sessionId);
    final kept = latest ?? _transcripts[sessionId];
    _transcripts.remove(sessionId);
    if (kept != null) _previous[sessionId] = List<ChatMessage>.of(kept);
  }

  /// Transcripts dropped by [forget], until the next read takes their ids.
  final Map<String, List<ChatMessage>> _previous =
      <String, List<ChatMessage>>{};

  /// Titles of sessions this app made that Hermes leaves untitled (a copy
  /// keeps its chat's title while the list does not).
  final Map<String, String> _titles = <String, String>{};

  /// The conversation metadata a session's chat opens with: a Bot Chat's
  /// bot (the phone writes the same when its roster opens one).
  Map<String, Object> chatMetadata(String sessionId) =>
      botChats?.botMetadataOf(sessionId) ?? const <String, Object>{};

  /// The session's title as the list has it, for a chat header.
  Future<String?> titleOf(String sessionId) async {
    final sessions = _container.read(hermesSessionsProvider).value;
    final listed = sessions?.where((s) => s.id == sessionId).firstOrNull?.title;
    if (listed != null && listed != 'Untitled session') return listed;
    return _titles[sessionId] ?? listed ?? _known[sessionId]?.title;
  }

  void announceSessions() {
    _container.invalidate(hermesSessionsProvider);
    _announce();
  }

  // ---------------------------------------------------------------------------
  // Plumbing
  // ---------------------------------------------------------------------------

  static String _modeName(HermesBackendMode mode) => switch (mode) {
    HermesBackendMode.responsesApi => 'responses',
    HermesBackendMode.desktopGateway => 'desktop',
  };

  static HermesBackendMode _mode(String name) => name == 'desktop'
      ? HermesBackendMode.desktopGateway
      : HermesBackendMode.responsesApi;

  static HermesDesktopAuthKind _authKind(String name) =>
      HermesDesktopAuthKind.values.where((k) => k.name == name).firstOrNull ??
      HermesDesktopAuthKind.legacyToken;

  /// The saved Desktop Gateway credentials with [edit]'s legacy token in
  /// place (null: the edit leaves them alone). With another server's
  /// address only the token goes: the saved sign-in and access headers
  /// belong to the old server, as the core's connection form keeps them.
  HermesDesktopCredentials? _desktopCredentials(HermesSettingsEdit edit) {
    final token = edit.legacyToken;
    if (token == null) return null;
    final config = _container.read(hermesConfigProvider);
    final saved =
        HermesConfig.connectionOrigin(config.baseUrl) ==
            HermesConfig.connectionOrigin(edit.baseUrl.trim())
        ? config.desktopCredentials
        : null;
    return HermesDesktopCredentials(
      legacyToken: _blankIsNull(token),
      nativeTokens: saved?.nativeTokens,
      accessHeaders: saved?.accessHeaders ?? const <String, String>{},
    );
  }

  static String? _blankIsNull(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  static Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on RpcError {
      rethrow;
    } on StateError catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        retryable: true,
        debugMessage: error.message,
      );
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      throw RpcError(
        code: switch (status) {
          401 || 403 => ConduitErrorCodes.unauthorized,
          404 => ConduitErrorCodes.notFound,
          null => ConduitErrorCodes.connectionFailed,
          _ => ConduitErrorCodes.serverError,
        },
        args: <String, String>{'status': '${status ?? ''}'},
        debugMessage: 'Hermes request failed ($status)',
        retryable: status == null || status >= 500,
      );
    }
  }
}
