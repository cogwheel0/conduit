import 'dart:async';

import 'package:conduit_core/network/network_address.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_thoughts_shown.dart';
import 'package:conduit_core/features/hermes/providers/hermes_read_state.dart'
    show HermesReadMarks, hermesReadMarksProvider;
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
import 'package:conduit_core/features/hermes/models/hermes_connection_form.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart'
    show notificationsDeliveredNow;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show alwaysRefusalIn;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider, isTemporaryChat;
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/demo_mode.dart';
import 'event_bus.dart';
import 'hermes_connection.dart';
import 'hermes_list_news.dart';
import 'hermes_rooms_service.dart' show HermesBotChats;
import 'hermes_transcripts.dart';
import 'hermes_checkpoint_restore.dart';
import 'settled.dart';

part 'hermes_service_read_state.dart';
part 'hermes_service_search.dart';
part 'hermes_service_session_changes.dart';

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
        if (identical(previous, next)) return;
        _forgetServer();
        // What names the client in use names another now.
        _announce();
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
    _titleWatch = _container
        .listen<AsyncValue<({String sessionId, String title})>>(
          hermesSessionTitleChangesProvider,
          (_, next) {
            final sessionId = next.value?.sessionId;
            if (sessionId != null) unawaited(_announceRetitled(sessionId));
          },
        );
    // A change is shown while Hermes is asked, and no longer once it refused.
    _askedWatch = _container.listen<int>(
      hermesSessionsShownOtherwiseProvider,
      (_, _) => _announce(),
    );
    // The windows read their chats again, with their thoughts or without.
    _thinkingWatch = _container.listen<int>(
      hermesThinkingChangesProvider,
      (_, _) => _events?.emit(ConduitEventSpecs.chatsChanged, const ChatsChanged()),
    );
    _listNews = HermesListNews(_container, _announce,
        begins: _listBegins, isArchived: (id) => _known[id]?.archived ?? false);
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
    _transcripts.connectionChanged();
    _known.clear();
    _opened.clear();
    _onPage.clear();
    _shownAgain.clear();
    _lastShown.clear();
    _deleted.clear();
    _lastDeleted.clear();
    _archivedFailed = null;
  }

  late final HermesListNews<_ListBegan> _listNews;
  ProviderSubscription<bool>? _scheduledWatch;
  ProviderSubscription<int>? _askedWatch;
  ProviderSubscription<int>? _thinkingWatch;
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
    _askedWatch?.close();
    _thinkingWatch?.close();
    _titleWatch?.close();
    _listNews.dispose();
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

  /// [edit] with its address in its network form, when it was changed.
  HermesSettingsEdit _addressed(HermesSettingsEdit edit) => edit.copyWith(
    baseUrl: networkAddress(
      edit.baseUrl.trim(),
      saved: _container.read(hermesConfigProvider).baseUrl,
    ),
  );

  Future<HermesSettings> saveSettings(HermesSettingsEdit edit) async {
    await _config.waitForSecretsHydration();
    edit = _addressed(edit);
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
        plainHttpConsentOrigin: _plainHttpConsentOf(
          edit,
          _container.read(hermesConfigProvider),
        ),
        apiKeyChanged: edit.apiKey != null,
        apiKey: _blankIsNull(edit.apiKey),
        sessionKeyChanged: edit.sessionKey != null,
        sessionKey: _blankIsNull(edit.sessionKey),
        desktopCredentialsChanged: edit.legacyToken != null,
        desktopCredentials: _desktopCredentials(edit),
      );
      await _config.setEnabled(edit.enabled);
    } on HermesPlainHttpConsentRequired {
      throw _plainHttpConsent;
    } on ArgumentError catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: '${error.message}',
      );
    }
    await endDemoForHermes(_container);
    _announce();
    return settings();
  }

  /// The origin [edit] agrees to send its credentials to unencrypted, else
  /// the one agreed to before.
  static String? _plainHttpConsentOf(
    HermesSettingsEdit edit,
    HermesConfig saved,
  ) => edit.allowPlainHttp
      ? HermesConfig.plainHttpOrigin(edit.baseUrl)
      : saved.plainHttpConsentOrigin;

  /// Credentials would travel unencrypted to an address the user has not
  /// agreed to: the window asks, as the connection editor does, and sends
  /// its request again with `allowPlainHttp`.
  static const RpcError _plainHttpConsent = RpcError(
    code: ConduitErrorCodes.invalidParams,
    args: <String, String>{'reason': 'plainHttpConsent'},
    debugMessage: 'credentials would travel unencrypted',
  );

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
        // Not this form's to give: the connection keeps its name, or goes on
        // being named after its address.
        name: null,
        plainHttpConsentOrigin: _plainHttpConsentOf(edit, saved),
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
    if (!draft.config.mayUsePlainHttp) throw _plainHttpConsent;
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
    edit = _addressed(edit);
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
      plainHttpConsentOrigin: _plainHttpConsentOf(edit, saved),
    );
    if (HermesConfig.connectionOrigin(draft.baseUrl) == null) {
      return const HermesTestResult(reason: 'invalid');
    }
    if (!draft.mayUsePlainHttp) throw _plainHttpConsent;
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
      // A server set to Always says why: the call fails as the refusal.
      if (alwaysRefusalIn(error) case final refused?) throw refused;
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
      final signedIn = await const HermesDesktopConnectionCoordinator()
          .signInNative(
            _container.read(hermesConfigProvider),
            service: service,
            onCredentialsChanged: writeCredentials,
          );
      if (!signedIn) {
        throw const RpcError(
          code: ConduitErrorCodes.cancelled,
          debugMessage: 'the browser was closed',
        );
      }
    } on DioException catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.unauthorized,
        debugMessage: 'Hermes sign-in failed (${error.response?.statusCode})',
      );
    }
    await endDemoForHermes(_container);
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
      final generation = _generationNow;
      // Hermes is still asked: the list it gave last, with that.
      if (hermesIsChangingSessions(_container.read(hermesApiServiceProvider))) {
        if (_lastListed() case final last?) return last;
      }
      final justRead = _listNews.takeRead();
      final began = justRead ?? _listBegins();
      final read = await _readLists(again: justRead == null);
      if (generation == _generationNow) return _listed(read, began);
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
  _readLists({bool again = true}) async {
    if (again) _container.invalidate(hermesSessionsProvider);
    _container.invalidate(hermesArchivedSessionsProvider);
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

  /// The windows' lists of [sessions] and [archived], with the sessions
  /// opened past the page ([_opened]) as [_known] has them now.
  HermesSessions _view(
    List<HermesSessionSummary> sessions,
    List<HermesSessionSummary> archived, {
    required bool archivedFailed,
  }) {
    final opened = [
      for (final id in _opened)
        if (_known[id] case final session? when !session.hidden) session,
    ];
    final service = _container.read(hermesApiServiceProvider);
    final active = hermesRowsAsAsked(service, archived: false, [
      ...sessions,
      for (final session in opened)
        if (!session.archived) session,
    ]);
    final archivedRows = hermesRowsAsAsked(service, archived: true, [
      ...archived,
      for (final session in opened)
        if (session.archived) session,
    ]);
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
        running: _tellsRunning(session.id),
        unread: session.unread == null
            ? null
            : session.unread! && !_readOnScreen(session),
        connection: connection.row,
      );

  // ---------------------------------------------------------------------------
  // Read state
  // ---------------------------------------------------------------------------

  /// The session each window's view shows on screen, by `<window>/<view>`, or
  /// the temporary chat, whose session is looked up on the connection in use
  /// each time ([sessionAskedIn]).
  final Map<String, String> _shown = <String, String>{};

  /// The session a window's temporary chat asks Hermes in.
  String? Function(String chatId)? sessionAskedIn;

  /// The sessions whose automatic read is on its way to the gateway.
  final Set<String> _reading = <String>{};

  /// The order of the marks, and those of unread that hold: the core's.
  HermesReadMarks get _marks => _container.read(hermesReadMarksProvider);

  /// Sessions opened that the list's page does not hold (a search hit past
  /// the most recent), by id: listed from then on with their row in
  /// [_known], which every action keeps, so their menu and read state work
  /// as any other's. An id goes once the page holds it or its row is gone.
  final Set<String> _opened = <String>{};

  /// The rows of opened sessions being read now ([_adoptOpened]): a list
  /// read waits for them, so it lists (or leaves out) what they found.
  final Map<String, Future<void>> _adopting = <String, Future<void>>{};

  /// The sessions the last list read listed (both lists), in its order:
  /// kept apart from [_known], whose rows outlive the page. Each with the
  /// list the gateway gave it in (true: the archive), or null for one the
  /// read brought back itself.
  final Map<String, bool?> _onPage = <String, bool?>{};

  /// Whether the last list read could not read the archived sessions;
  /// null before a list was read from the connection in use.
  bool? _archivedFailed;

  /// Sessions shown again since the last list read, in the order shown,
  /// each with when it was ([_shownAgainCount]): a list read clears only
  /// the ones there when it began.
  final Map<String, int> _shownAgain = <String, int>{};
  var _shownAgainCount = 0;

  /// When each session was last shown again: kept past the list read that
  /// clears [_shownAgain], for a read begun before the show.
  final Map<String, int> _lastShown = <String, int>{};

  /// Sessions deleted here, on the connection in use: a change that
  /// answers after the delete, or a list read begun before it, never lists
  /// one again. A session merely not cached is not one. What the server is
  /// asked after the delete has it again when something else wrote to it
  /// ([_isBack]).
  final Set<String> _deleted = <String>{};

  /// The count of deletes as each session was last deleted, kept also once it
  /// is back: for what was asked before.
  final Map<String, int> _lastDeleted = <String, int>{};
  var _deletes = 0;

  bool _deletedSince(String id, int deletes) =>
      (_lastDeleted[id] ?? 0) > deletes;

  /// Whether an answer asked for at [deletes], which has session [id], says
  /// that it is there now, also if it was deleted before.
  bool _isBack(String id, int deletes) {
    if (_deletedSince(id, deletes)) return false;
    _deleted.remove(id);
    return true;
  }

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
        _onPage.containsKey(sessionId) ||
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
  /// pinned, marked, renamed), counted as each change lands and as it
  /// ends: a row read meanwhile is older than the change. A change refused
  /// changed nothing, and is not counted.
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
        _marks.holdsUnread(session.id) ||
        !_isOnScreen(session.id)) {
      return false;
    }
    if (_reading.add(session.id)) {
      final generation = _serverGeneration;
      final id = session.id;
      unawaited(() async {
        try {
          final read = await _sessions().setUnread(
            session,
            false,
            automatic: true,
          );
          if (!read || generation != _serverGeneration) return;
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
      }());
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

  /// The sessions that the windows were last told run.
  final Set<String> _toldRunning = <String>{};

  bool _tellsRunning(String sessionId) {
    final runs = _isRunning(sessionId);
    runs ? _toldRunning.add(sessionId) : _toldRunning.remove(sessionId);
    return runs;
  }

  /// Hermes says that [sessionId] runs no more. A Stop is told before that, with the
  /// session still running there.
  void ranOut(String sessionId) {
    if (_toldRunning.contains(sessionId) && !_isRunning(sessionId)) _announce();
  }

  /// A turn started or ended in [sessionId]: its row's spinner follows.
  void setRunning(String sessionId, bool running) {
    if (running) _transcripts.keep(sessionId);
    final changed = running
        ? _running.add(sessionId)
        : _running.remove(sessionId);
    if (changed) _announce();
  }

  /// Pins, archives or hides session [request.id], or undoes one of them,
  /// through the phone's own list controller (which keeps this device's
  /// way back to a session no Hermes list shows).
  Future<HermesSessions> update(HermesSessionUpdate request) =>
      _guard(() {
        final shown = request.unread == false
            ? notificationsDeliveredNow(_container)
            : null;
        return _changingRow(request.id, () => _update(request, shown));
      });

  /// Runs [change] to session [id]'s row, counted in [_rowChanges] as it
  /// ends unless it failed, and in [_rowsChanging] while it is out.
  Future<T> _changingRow<T>(String id, Future<T> Function() change) async {
    _rowsChanging[id] = (_rowsChanging[id] ?? 0) + 1;
    var made = false;
    try {
      final result = await change();
      made = true;
      return result;
    } finally {
      final left = (_rowsChanging[id] ?? 1) - 1;
      if (left > 0) {
        _rowsChanging[id] = left;
      } else {
        _rowsChanging.remove(id);
      }
      if (made) _rowChanged(id);
    }
  }

  Future<HermesSessions> _update(
    HermesSessionUpdate request,
    Future<List<DeliveredNotification>>? shown,
  ) async {
    final generation = _serverGeneration;
    final deletes = _deletes;
    var session = await _summary(request.id);
    _stillServer(generation);
    final controller = _sessions();
    if (request.hidden case final hidden?) {
      await controller.setHidden(session, hidden);
      _stillServer(generation);
      session = session.copyWith(
        hidden: hidden,
        pinned: session.flagChange(hidden: hidden).pinned,
      );
    }
    if (request.archived case final archived?) {
      await controller.setArchived(session, archived);
      _stillServer(generation);
      session = session.copyWith(
        archived: archived,
        pinned: session.flagChange(archived: archived).pinned,
      );
    }
    if (request.pinned case final pinned?) {
      await controller.setPinned(session, pinned);
      _stillServer(generation);
      session = session.copyWith(pinned: pinned);
    }
    if (request.unread case final unread?) {
      session = await _setUnread(session, unread, shown: shown);
    }
    _stillServer(generation);
    if (!_deleted.contains(session.id) && !_deletedSince(session.id, deletes)) {
      _known[session.id] = _keptChange(request, session);
      // Landed: a list read begun before now is older than this row.
      _rowChanged(session.id);
      if (request.hidden == false) {
        _shownAgain[session.id] = _lastShown[session.id] = ++_shownAgainCount;
      }
    }
    _announce();
    return _sessionsAfterChange(generation);
  }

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
    _titles.remove(id);
    _known.remove(id);
    _opened.remove(id);
    _onPage.remove(id);
    _shownAgain.remove(id);
    _lastShown.remove(id);
    _deleted.add(id);
    _lastDeleted[id] = ++_deletes;
    _running.remove(id);
    _announce();
    return _sessionsAfterChange(generation);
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
        final sessionId = _sessionOfChat(request.chatId);
        final began = connection.current;
        final service = _container.read(hermesApiServiceProvider);
        if (service == null) {
          throw const RpcError(
            code: ConduitErrorCodes.unsupported,
            debugMessage: 'Hermes is not connected',
          );
        }
        final title = await titleOf(sessionId) ?? '';
        connection.stillCurrent(began);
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
    if (_transcripts.find(summary.id) case final kept?) {
      kept
        ..messages = null
        ..paging = null
        ..pagingMoved = false;
    }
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
    final actions = hermesSessionAbilities(
      gateway: gateway,
      readOnly: readOnly,
    );
    return ChatAbilities(
      branchFromHere: actions.branch,
      undoLastTurn: actions.undo,
      // A Desktop Gateway keeps every message of a session, which Hermes
      // Desktop exports as one JSON file.
      export: actions.export,
      exportJsonOnly: actions.export,
      // Restoring changes files where the session works; another app's
      // session is left to it.
      rollback: actions.rollback,
      hermesWork: service != null,
      hermesContext: service != null,
    );
  }

  // ---------------------------------------------------------------------------
  // Search, export and checkpoints
  // ---------------------------------------------------------------------------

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
        await _requireHere(sessionId);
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
    final current = connection.current;
    switch (hermesRestoreBlocker(
      requested: asked,
      current: current,
      readOnly: chatState(sessionId).readOnly,
    )) {
      case HermesRestoreBlocker.missingConnection:
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'a restore names the connection it was confirmed for',
        );
      case HermesRestoreBlocker.changedConnection:
        throw HermesConnectionKey.stale(asked!, current);
      case HermesRestoreBlocker.readOnly:
        throw const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'another Hermes app owns this session',
        );
      case null:
        break;
    }
    return restoreHermesFiles(_gateway(), sessionId, request.hash);
  });

  /// The session of [chatId], refused when it is another connection's.
  String _sessionOfChat(String chatId) {
    final sessionId = hermesSessionOf(chatId);
    if (sessionId == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'chatId': chatId},
        debugMessage: 'not a Hermes chat',
      );
    }
    connection.requireSession(sessionId);
    return sessionId;
  }

  /// A copy of a session to go on from; answers with the copy.
  Future<HermesSessionDto> fork(String id) => _guard(() async {
    final generation = _serverGeneration;
    final forked = await _sessions().fork(id);
    if (forked == null) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: 'the session could not be forked',
      );
    }
    _announce();
    final all = await _sessionsAfterChange(generation);
    return all.sessions.firstWhere(
      (s) => s.id == forked,
      orElse: () => HermesSessionDto(
        id: forked,
        chatId: hermesChatId(forked),
        connection: connection.row,
      ),
    );
  });

  HermesSessionsController _sessions() =>
      _container.read(hermesSessionsProvider.notifier);

  // ---------------------------------------------------------------------------
  // Transcripts
  // ---------------------------------------------------------------------------

  HermesTranscripts get _transcripts => connection.transcripts;

  /// Session [sessionId]'s chat as it was on the connection used before this
  /// one, and whose it is: for a window that still shows it, and the turn
  /// that then offers to go back. Null for a session of the connection in
  /// use, which its list says where nothing of it was read yet; that
  /// connection is not asked about the id.
  Future<HermesChatElsewhere?> elsewhere(String sessionId) async {
    if (_transcripts.elsewhere(sessionId) == null) return null;
    var listed = _known.containsKey(sessionId);
    if (!listed) {
      try {
        listed = (await readSettled(
          _container,
          hermesSessionsProvider.future,
        )).any((session) => session.id == sessionId);
      } on Object {
        // Not listed, as far as can be told.
      }
    }
    final other = _transcripts.elsewhere(sessionId);
    if (listed || other == null) return null;
    final transcript = other.transcript;
    final messages = transcript.messages ?? transcript.previous;
    // It ran there, and nothing of it was kept to show.
    if (messages == null) throw HermesConnectionKey.otherGateway();
    return (
      connection: other.connection,
      connectionName:
          connection.nameOf(other.connection) ??
          other.transcript.connectionName,
      messages: List<ChatMessage>.of(messages),
      title: transcript.title,
      metadata: transcript.metadata,
    );
  }

  /// Refuses what would ask the connection in use for [sessionId]'s record
  /// when that is on another.
  Future<void> _requireHere(String sessionId) async {
    if (await elsewhere(sessionId) != null) {
      throw HermesConnectionKey.otherGateway();
    }
  }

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

  bool hasOlder(String sessionId) => 
      _transcripts.find(sessionId)?.paging?.hasOlder ?? false;

  /// The window [transcript] and [loadOlder] keep for [sessionId], as a
  /// value that is new each time either changes it.
  Object? pagedWindow(String sessionId) => _transcripts.find(sessionId)?.paging;

  Future<List<ChatMessage>> transcript(
    String sessionId, {
    bool reload = false,
  }) async {
    final cached = _transcripts.find(sessionId)?.messages;
    if (cached != null && !reload) return List<ChatMessage>.of(cached);
    final generation = _serverGeneration;
    final forgotten = _forgets[sessionId] ?? 0;
    final deletes = _deletes;
    final service = _container.read(hermesApiServiceProvider);
    if (service == null) return const <ChatMessage>[];
    final identity = hermesSessionConnectionIdentity(
      service,
      _config.documentTrustPrincipalId(),
    ).connectionIdentity;
    final deletedBefore = hermesSessionDeletes(_container, identity, sessionId);
    final List<Map<String, dynamic>> raw;
    HermesTranscriptPagingState? nextPaging;
    if (service is HermesDesktopApiService) {
      // An undo that comes while this is read is the next read's.
      final undone = service.takeShortenedTranscript(sessionId);
      final HermesTranscriptPage page;
      try {
        page = await _guard(() => service.getSessionMessagesPage(sessionId));
      } on Object {
        if (undone) service.leaveTranscriptShortened(sessionId);
        rethrow;
      }
      final compacted = service.takeCompactedTranscript(sessionId);
      final wasShortened = undone || compacted;
      final existing = _transcripts.find(sessionId)?.paging;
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
    await settleHermesEdits(_container, service, identity, sessionId);
    final read = hermesMessagesToChatMessages(
      raw,
      modelId: kHermesDefaultModelId,
      trustedLocalDocumentKeys: identity == null
          ? const <String>{}
          : HermesLocalDocumentTrustStore.trustedDocumentKeys(
              connectionIdentity: identity,
              sessionId: sessionId,
            ),
      sensitiveValues: hermesSentSecrets(service),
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
    final before = _transcripts.find(sessionId);
    final messages = keepHermesMessageIds(
      read,
      before?.messages ?? before?.previous,
      earlier: before?.lastRead,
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
    if ((_forgets[sessionId] ?? 0) == forgotten &&
        _isBack(sessionId, deletes) &&
        hermesSessionOpened(
          _container,
          identity,
          sessionId,
          deletes: deletedBefore,
        )) {
      _transcripts.keep(sessionId)
        ..messages = messages
        ..previous = null
        ..lastRead = messages
        ..paging = nextPaging
        ..pagingMoved = false
        ..title = _titleNow(sessionId) ?? before?.title ?? ''
        ..metadata = chatMetadata(sessionId);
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
    await _requireHere(sessionId);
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
    final transcript = _transcripts.find(sessionId);
    final kept = transcript?.paging;
    if (transcript == null || kept == null) {
      return (messages: const <ChatMessage>[], hasOlder: false, reset: false);
    }
    var paging = kept;
    final generation = _serverGeneration;
    final service = _container.read(hermesApiServiceProvider);
    if (service is! HermesDesktopApiService) {
      return (messages: const <ChatMessage>[], hasOlder: false, reset: false);
    }
    if (transcript.pagingMoved) {
      transcript.pagingMoved = false;
      try {
        paging = await _guard(() => _rebasedPaging(service, kept));
      } on Object {
        transcript.pagingMoved = true;
        rethrow;
      }
      if (generation != _serverGeneration) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the Hermes connection changed during the read',
        );
      }
      if (forgets(sessionId) != forgotten) return null;
      transcript.paging = paging;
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
          sensitiveValues: hermesSentSecrets(service),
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
    final latestPaging = transcript.paging;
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
    final existing = transcript.messages ?? const <ChatMessage>[];
    final List<ChatMessage> returned;
    final List<ChatMessage> updated;
    // Mapped as one record: an older page can end with the call whose
    // result opens the page already read, and only a whole read pairs the
    // two.
    final mapped = hermesMessagesToChatMessages(
      prepended.raw,
      modelId: kHermesDefaultModelId,
      trustedLocalDocumentKeys: trustedKeys,
      sensitiveValues: hermesSentSecrets(service),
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
        earlier: transcript.lastRead,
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
    transcript.paging = !latestPaging.hasOlder && nextPaging.hasOlder
        ? latestPaging
        : nextPaging;
    // A settle or an undo drops the kept transcript, and the window this page
    // came from predates the reply: the next read fetches Hermes's own record
    // rather than this page's rows standing in for it. Read here, not when
    // the page was asked for: one may have landed while it was out.
    if (transcript.messages != null) {
      transcript
        ..messages = updated
        ..lastRead = updated;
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
    final transcript = _transcripts.find(sessionId);
    final known = transcript?.messages ?? transcript?.previous;
    final earlier = transcript?.lastRead;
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

  /// How many times [sessionId]'s transcript was dropped ([forget]): a read
  /// that began before the last of them may hold turns it took off.
  int forgets(String sessionId) => _forgets[sessionId] ?? 0;

  /// Drops what is kept of [sessionId]'s transcript, so the next read is
  /// Hermes's own record: a turn has added to it there. Its messages'
  /// ids -- [latest]'s, the chat scope's, when given -- name the same
  /// messages in that read. [connection] is the one the chat is on, which a
  /// turn can outlive; null for the one in use.
  void forget(
    String sessionId, {
    List<ChatMessage>? latest,
    String? connection,
  }) {
    _forgets[sessionId] = (_forgets[sessionId] ?? 0) + 1;
    final kept = latest == null
        ? _transcripts.find(sessionId, connection: connection)
        : _transcripts.keep(sessionId, connection: connection);
    if (kept == null) return;
    if (kept.paging != null) kept.pagingMoved = true;
    final messages = latest ?? kept.messages;
    kept.messages = null;
    if (messages != null) kept.previous = List<ChatMessage>.of(messages);
  }

  /// Titles of sessions this app made that Hermes leaves untitled (a copy
  /// keeps its chat's title while the list does not).
  final Map<String, String> _titles = <String, String>{};

  /// The conversation metadata a session's chat opens with: a Bot Chat's
  /// bot (the phone writes the same when its roster opens one).
  Map<String, Object> chatMetadata(String sessionId) =>
      botChats?.botMetadataOf(sessionId) ?? const <String, Object>{};

  /// The session's title as the list has it, for a chat header.
  Future<String?> titleOf(String sessionId) async {
    final title = _titleNow(sessionId);
    if (title != null) _transcripts.find(sessionId)?.title = title;
    return title;
  }

  String? _titleNow(String sessionId) {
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
        hermesServerChanged(config.baseUrl, edit.baseUrl)
        ? null
        : config.desktopCredentials;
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
      if (hermesSignedOut(error)) throw hermesSignedOutRefusal;
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        retryable: true,
        debugMessage: error.message,
      );
    } on DioException catch (error) {
      throw _failed(error.response?.statusCode);
    } on HermesDesktopHttpException catch (error) {
      throw _failed(error.status);
    }
  }

  /// A request answered with [status], or with nothing.
  static RpcError _failed(int? status) => RpcError(
    code: switch (status) {
      401 || 403 => ConduitErrorCodes.unauthorized,
      404 => ConduitErrorCodes.notFound,
      // The last three: a proxy that can't reach the server behind it, or a
      // gateway that is starting.
      null || 502 || 503 || 504 => ConduitErrorCodes.connectionFailed,
      _ => ConduitErrorCodes.serverError,
    },
    args: <String, String>{'status': '${status ?? ''}'},
    debugMessage: 'Hermes request failed ($status)',
    retryable: status == null || status >= 500,
  );
}
