import 'dart:async';

import 'package:conduit_core/auth/address_check_client.dart'
    show refuseSignInPageOfAlways;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show copyLibreChatConversation;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show isLibreChatModel;
import 'package:conduit_core/features/librechat/models/librechat_prompts.dart'
    show LibreChatMemoryDraft;
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_memories_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_server_routing.dart';
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatRefusalText;
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart'
    show LibreChatApiService;
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart'
    show
        LibreChatAuthService,
        LibreChatSignedIn,
        LibreChatTwoFactorRequired,
        LibreChatTwoFactorFlow,
        LibreChatTwoFactorFailure;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/features/librechat/services/librechat_probe.dart'
    show
        LibreChatProbeFound,
        LibreChatProbeNeedsHttps,
        LibreChatProbeNotLibreChat,
        LibreChatProbeUnreachable,
        probeLibreChatServer;
import 'package:conduit_core/features/librechat/services/librechat_sso.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show alwaysRefusalIn;
import 'package:conduit_core/l10n/core_strings_locale.dart'
    show coreStringsProvider;
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'server_said_args.dart';
import 'account_scope.dart';
import 'accounts_service.dart';
import 'event_bus.dart';
import 'librechat_copy_error.dart';
import 'models_service.dart' show currentModel;
import 'settled.dart';

/// Implements `librechat.*`: signing in to LibreChat accounts, and what only
/// LibreChat has -- its composer tools, memories and Duplicate.
///
/// Everything is the core's: the probe, the auth service, the account
/// registry, the primary-account switcher (which parks Open WebUI), the
/// capabilities, the memories controller and the copy of a chat. This holds
/// what the phone's sign-in form holds between steps -- the server's
/// two-step token, kept here so it never leaves -- and the boundary: the
/// window gets outcomes, never a token.
///
/// The list of LibreChat accounts, switching and signing out are
/// `accounts.*` ([AccountsService]), since the two kinds share them.
final class LibreChatService {
  LibreChatService(
    this._container, {
    required EventBus events,
    required AccountsService accounts,
    DateTime Function()? clock,
  }) : _events = events,
       _accounts = accounts,
       _clock = clock ?? DateTime.now;

  final ProviderContainer _container;
  // ignore: unused_field
  final EventBus _events;
  final AccountsService _accounts;
  final DateTime Function() _clock;

  static const Uuid _uuid = Uuid();

  /// How long a two-step sign-in waits for its code: LibreChat's token
  /// lasts five minutes.
  static const Duration twoFactorWindow = LibreChatTwoFactorFlow.window;

  /// What the servers the window probed answered, by base address: signing
  /// in there reuses it (the SSO buttons, the server's own address). How a
  /// sign-in reaches the server is that sign-in's own ([_server]).
  final Map<String, LibreChatServerInfo> _probed = {};

  /// The https address each http one led to when it was probed last.
  final Map<String, String> _sentOn = {};

  /// The http address each https one was offered for, at another port.
  final Map<String, String> _offered = {};

  /// Two-step sign-ins waiting for their code, by flow id.
  final Map<String, _TwoFactorFlow> _flows = {};

  /// Bumped as each sign-in begins (a password sent, single sign-on
  /// started): an older one still out, a two-step flow waiting for its code
  /// or a single sign-on started before, then puts no account in charge.
  /// A code sent for a two-step flow, or a single sign-on completed, goes
  /// on in the round of the step that began it.
  int _signInRound = 0;

  /// The single sign-on started last: its id, round and account, and the
  /// routing picked for it; only its completion goes ahead, in that round,
  /// under that account, by that routing.
  ({String id, _Begun begun, String? routing})? _ssoStarted;

  /// A newer sign-in begins: the ones before it are superseded. Captured
  /// before the step's first wait.
  _Begun _beginSignIn() {
    for (final flow in _flows.values) {
      flow.challenge.cancel();
    }
    _flows.clear();
    _ssoStarted = null;
    return (round: ++_signInRound, account: AccountScope.capture(_container));
  }

  /// Whether a step [begun] is still the sign-in under way: no newer one
  /// began, and the account in charge is the one it began under (no account
  /// change at all since).
  bool _current(_Begun begun) =>
      begun.round == _signInRound && begun.account.isCurrent;

  // -------------------------------------------------------------------------
  // Probe
  // -------------------------------------------------------------------------

  Future<LibreChatProbeResult> probe(LibreChatProbe request) async {
    final baseUrl = LibreChatServer.normalizeBaseUrl(request.url);
    if (baseUrl == null) {
      return const LibreChatProbeResult(
        outcome: LibreChatProbeOutcome.invalidAddress,
      );
    }
    final result = await probeLibreChatServer(
      await _serverToAsk(baseUrl, request.tailscaleRouting),
      adapter: _container.read(libreChatHttpAdapterProvider),
      toHttps: _asSaved,
    );
    if (result is! LibreChatProbeUnreachable) {
      // It answered: where it led before counts no more.
      _sentOn.remove(baseUrl);
      _offered.removeWhere((_, from) => from == baseUrl);
    }
    switch (result) {
      case LibreChatProbeFound(:final server, :final info):
        _probed[server.baseUrl] = info;
        if (server.baseUrl != baseUrl) _sentOn[baseUrl] = server.baseUrl;
        return LibreChatProbeResult(
          outcome: LibreChatProbeOutcome.found,
          server: LibreChatServerDto(
            baseUrl: server.baseUrl,
            title: info.appTitle,
            passwordSignIn: info.passwordSignInEnabled,
            ldap: info.ldapEnabled,
            ldapUsesUsername: info.ldapUsesUsername,
            ssoProviders: <LibreChatSsoProviderDto>[
              for (final provider in info.ssoProviders)
                LibreChatSsoProviderDto(
                  kind: provider.kind.name,
                  label: provider.label,
                ),
            ],
          ),
        );
      case LibreChatProbeNeedsHttps(:final address):
        _offered[address] = baseUrl;
        return LibreChatProbeResult(
          outcome: LibreChatProbeOutcome.needsHttps,
          httpsAddress: address,
        );
      case LibreChatProbeNotLibreChat(:final looksLikeOpenWebUi):
        return LibreChatProbeResult(
          outcome: looksLikeOpenWebUi
              ? LibreChatProbeOutcome.openWebUi
              : LibreChatProbeOutcome.notLibreChat,
        );
      case LibreChatProbeUnreachable(:final error):
        if (alwaysRefusalIn(error) case final refused?) throw refused;
        return const LibreChatProbeResult(
          outcome: LibreChatProbeOutcome.unreachable,
        );
    }
  }

  /// The server at [baseUrl] for a sign-in that picked [routing].
  /// Automatic too is a pick; null is none.
  Future<LibreChatServer> _serverToAsk(String baseUrl, String? routing) async {
    final registry = await _registry();
    final server =
        _leadingTo(baseUrl, registry)?.at(baseUrl) ??
        LibreChatServer(baseUrl: baseUrl);
    return registry.asSaved(switch (_picked(routing)) {
      final picked? => server.withRouting(picked),
      null => server,
    });
  }

  static ServerTailscaleRouting? _picked(String? routing) =>
      routing == null ? null : ServerTailscaleRouting.fromStorage(routing);

  /// [asked] as it is saved now when it is, or as the one is whose http
  /// address led to it, else [asked] itself.
  Future<LibreChatServer> _asSaved(LibreChatServer asked) async {
    final registry = await _registry();
    return registry.asSaved(
      _leadingTo(asked.baseUrl, registry)?.at(asked.baseUrl) ?? asked,
    );
  }

  /// The server saved at an http address that led to [baseUrl].
  LibreChatServer? _leadingTo(String baseUrl, LibreChatRegistry registry) => [
    for (final sent in _sentOn.entries)
      if (sent.value == baseUrl) sent.key,
    ?_offered[baseUrl],
  ].map(registry.savedServerAt).nonNulls.firstOrNull;

  Future<LibreChatRegistry> _registry() =>
      readSettled(_container, libreChatRegistryProvider.future);

  /// Changes how a saved account's server is reached
  /// ([saveLibreChatRouting]). Called again with `force` once the user has
  /// agreed to stop a reply.
  Future<LibreChatSetRoutingResult> setRouting(
    LibreChatSetRouting request,
  ) async {
    final outcome = await saveLibreChatRouting(
      _container,
      accountId: request.accountId,
      routing: ServerTailscaleRouting.fromStorage(request.tailscaleRouting),
      stopReplies: request.force,
    );
    final wire = switch (outcome) {
      LibreChatRoutingOutcome.saved => LibreChatSetRoutingOutcome.saved,
      // Never left: only an editor in this process is.
      LibreChatRoutingOutcome.replyRunning || LibreChatRoutingOutcome.left =>
        LibreChatSetRoutingOutcome.blockedByActiveReply,
      LibreChatRoutingOutcome.unreachable =>
        LibreChatSetRoutingOutcome.unreachable,
      LibreChatRoutingOutcome.notLibreChat =>
        LibreChatSetRoutingOutcome.notLibreChat,
      LibreChatRoutingOutcome.accountGone => throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'accountId': request.accountId},
        debugMessage: 'no saved LibreChat account with that id',
      ),
    };
    return LibreChatSetRoutingResult(
      outcome: wire,
      accounts: await _accounts.list(),
    );
  }

  /// [_server], or why the sign-in ends there.
  Future<(_Target?, LibreChatSignInResult)> _serverOrWhyNot(
    String url,
    String? routing,
  ) async {
    const unreachable = LibreChatSignInResult(
      outcome: LibreChatSignInOutcome.unreachable,
    );
    try {
      return (await _server(url, routing), unreachable);
    } on LibreChatSignInNeedsHttps catch (error, stackTrace) {
      return (null, _failure(error, stackTrace));
    }
  }

  /// The server at [url] as a sign-in that picked [routing] asks it, with
  /// what its probe read, probing it again when this run has not. Throws
  /// [LibreChatSignInNeedsHttps] where that says to go on at https.
  Future<_Target?> _server(String url, String? routing) async {
    final baseUrl = LibreChatServer.normalizeBaseUrl(url);
    if (baseUrl == null) return null;
    if (!_probed.containsKey(_sentOn[baseUrl] ?? baseUrl)) {
      final asked = await probe(
        LibreChatProbe(url: baseUrl, tailscaleRouting: routing),
      );
      if (asked.httpsAddress case final address?) {
        throw LibreChatSignInNeedsHttps(address);
      }
    }
    final found = _sentOn[baseUrl] ?? baseUrl;
    final info = _probed[found];
    if (info == null) return null;
    return (
      server: await _serverToAsk(found, routing),
      info: info,
      routing: routing,
    );
  }

  // -------------------------------------------------------------------------
  // Sign-in
  // -------------------------------------------------------------------------

  Future<LibreChatSignInResult> signIn(LibreChatSignIn request) async {
    final begun = _beginSignIn();
    final (target, whyNot) = await _serverOrWhyNot(
      request.url,
      request.tailscaleRouting,
    );
    if (target == null) return whyNot;
    final auth = _auth(target);
    try {
      final result = await auth.signIn(
        email: request.email,
        password: request.password,
      );
      switch (result) {
        case LibreChatSignedIn(:final session):
          return await _finish(
            target,
            session,
            force: request.force,
            begun: begun,
          );
        case LibreChatTwoFactorRequired(:final tempToken):
          // Superseded meanwhile: no flow waits for its code.
          if (!_current(begun)) return _superseded;
          final flowId = _uuid.v4();
          _flows[flowId] = _TwoFactorFlow(
            target: target,
            challenge: LibreChatTwoFactorFlow(tempToken, _clock()),
            begun: begun,
          );
          return LibreChatSignInResult(
            outcome: LibreChatSignInOutcome.twoFactorRequired,
            flowId: flowId,
          );
      }
    } on Object catch (error, stackTrace) {
      return _failure(error, stackTrace, at: target);
    } finally {
      auth.close();
    }
  }

  /// A code for a two-step flow: it goes on in the round of the password
  /// step that began the flow, under the account in charge then. A code for
  /// a flow that is gone supersedes nothing, and tries of one flow's code
  /// never supersede each other: the server takes its token once.
  Future<LibreChatSignInResult> verify(LibreChatVerify request) async {
    final begunAt = _flows[request.flowId]?.target;
    final server = begunAt == null
        ? null
        : await _serverToAsk(begunAt.server.baseUrl, begunAt.routing);
    final flow = _flows[request.flowId];
    if (server == null ||
        flow == null ||
        !flow.challenge.canVerify(_clock(), current: _current(flow.begun))) {
      // Begun under another account than the one in charge now: the flow
      // is no good for this one.
      _flows.remove(request.flowId);
      return const LibreChatSignInResult(
        outcome: LibreChatSignInOutcome.expired,
      );
    }
    final begun = flow.begun;
    final code = request.code.trim();
    if (code.isEmpty) {
      return LibreChatSignInResult(
        outcome: LibreChatSignInOutcome.invalidCode,
        flowId: request.flowId,
      );
    }
    final target = (
      server: server,
      info: flow.target.info,
      routing: flow.target.routing,
    );
    final auth = _auth(target);
    try {
      final session = await flow.challenge.verify(
        auth,
        code,
        backup: request.backupCode,
      );
      if (!flow.challenge.consume()) return _superseded;
      _flows.remove(request.flowId);
      return await _finish(
        target,
        session,
        force: request.force,
        begun: begun,
      );
    } on LibreChatApiException catch (error) {
      if (!_current(begun)) flow.challenge.cancel();
      switch (flow.challenge.refused(error)) {
        case LibreChatTwoFactorFailure.expired:
          _flows.remove(request.flowId);
          return _superseded;
        case LibreChatTwoFactorFailure.invalidCode:
          return LibreChatSignInResult(
            outcome: LibreChatSignInOutcome.invalidCode,
            flowId: request.flowId,
          );
        case LibreChatTwoFactorFailure.rejected:
          return _failure(error, StackTrace.current, at: target);
      }
    } on Object catch (error, stackTrace) {
      return _failure(error, stackTrace, at: target);
    } finally {
      auth.close();
    }
  }

  /// Where single sign-on with [request]'s provider starts, and the rules
  /// the window's browser follows (the core's, which the phone's web view
  /// follows too).
  Future<LibreChatSsoPlan> ssoStart(LibreChatSsoStart request) async {
    final begun = _beginSignIn();
    final startId = _uuid.v4();
    final routing = request.tailscaleRouting;
    _ssoStarted = (id: startId, begun: begun, routing: routing);
    final (target, _) = await _serverOrWhyNot(request.url, routing);
    if (target == null) {
      throw RpcError(
        code: ConduitErrorCodes.connectionFailed,
        args: <String, String>{'url': request.url},
        debugMessage: 'no LibreChat server answered there',
      );
    }
    final provider = target.info.ssoProviders
        .where((provider) => provider.kind.name == request.provider)
        .firstOrNull;
    if (provider == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'provider': request.provider},
        debugMessage: 'the server offers no such sign-in',
      );
    }
    refuseSignInPageOfAlways(
      _container,
      target.server.baseUrl,
      routing: target.server.tailscaleRouting,
    );
    final base = libreChatSsoBase(
      target.server.baseUrl,
      target.info.serverDomain,
    );
    final path = base.path.endsWith('/')
        ? base.path.substring(0, base.path.length - 1)
        : base.path;
    return LibreChatSsoPlan(
      startUrl: '$base${provider.path}',
      cookieUrl: libreChatSsoCookieUrl(base).toString(),
      serverOrigins: <String>[base.origin],
      basePath: path,
      startId: startId,
    );
  }

  /// Completes the single sign-on started last, in its round and under the
  /// account in charge when it started: one started before another sign-in
  /// began, or under another account, puts no account in charge.
  Future<LibreChatSignInResult> completeSso(
    LibreChatSsoCompletion request,
  ) async {
    final started = _ssoStarted;
    // Cookies from another start than the one started last (an older
    // sign-in window), or naming none, put no account in charge.
    if (started == null || started.id != request.startId) return _superseded;
    final begun = started.begun;
    if (!_current(begun)) return _superseded;
    final (target, whyNot) = await _serverOrWhyNot(
      request.url,
      started.routing,
    );
    if (target == null) return whyNot;
    final cookies = libreChatCookiesFrom(<String, String>{
      for (final entry in request.cookies.entries)
        if (entry.key == LibreChatCookies.refreshTokenName ||
            entry.key == LibreChatCookies.tokenProviderName)
          entry.key: entry.value,
    });
    if (!cookies.hasRefreshToken) {
      return const LibreChatSignInResult(
        outcome: LibreChatSignInOutcome.ssoUnfinished,
      );
    }
    final auth = _auth(target);
    try {
      final session = await auth.sessionFromCookies(cookies);
      return await _finish(
        target,
        session,
        force: request.force,
        begun: begun,
      );
    } on LibreChatSessionExpiredException {
      return const LibreChatSignInResult(
        outcome: LibreChatSignInOutcome.ssoUnfinished,
      );
    } on Object catch (error, stackTrace) {
      return _failure(error, stackTrace, at: target);
    } finally {
      auth.close();
    }
  }

  /// Saves the account signed in to and puts it in charge of the chats, as
  /// the phone's sign-in does: saved first, then switched to through the
  /// core's switcher, which parks Open WebUI.
  ///
  /// A sign-in another step superseded, or begun under another account
  /// than the one in charge now (the user chose one meanwhile), saves and
  /// switches nothing: the round and the account it began under are asked
  /// again after every wait, last inside the save (before the session is
  /// written) and inside the switch (before the account is put in charge).
  /// One superseded after its save, before its switch, stays saved, not in
  /// charge.
  Future<LibreChatSignInResult> _finish(
    _Target target,
    LibreChatSession session, {
    required bool force,
    required _Begun begun,
  }) async {
    if (!_current(begun)) return _superseded;
    final LibreChatAccount account;
    try {
      account = await _container
          .read(libreChatAccountsProvider)
          .saveSignedIn(
            server: target.server,
            session: session,
            routing: _picked(target.routing),
            info: target.info,
            activate: false,
            stillCurrent: () => _current(begun),
          );
    } on AccountChangeSuperseded {
      return _superseded;
    } on Object catch (error, stackTrace) {
      return _failure(error, stackTrace);
    }
    final AccountChangeResult result;
    try {
      // Parking Open WebUI moves the account in charge: past the switch's
      // own check of where it starts from, only the round is asked.
      result = await _accounts.useLibreChat(
        account.id,
        force: force,
        scope: begun.account,
        stillCurrent: () => begun.round == _signInRound,
      );
    } on AccountChangeSuperseded {
      return _superseded;
    }
    return LibreChatSignInResult(
      outcome: result.outcome == AccountChangeOutcome.blockedByActiveReply
          ? LibreChatSignInOutcome.blockedByActiveReply
          : LibreChatSignInOutcome.signedIn,
      accountId: account.id,
      accounts: result.accounts,
    );
  }

  static const _superseded = LibreChatSignInResult(
    outcome: LibreChatSignInOutcome.expired,
  );

  LibreChatAuthService _auth(_Target target) => LibreChatAuthService(
    target.server,
    adapter: _container.read(libreChatHttpAdapterProvider),
  );

  /// A step that failed: the server's refusal in its own words, as the
  /// phone's form shows it, or a plain failure. A request refused for a
  /// server set to Always use Tailscale fails the call instead, so the
  /// window says why (`net.tailscaleNotConnected`, `routing: always`).
  LibreChatSignInResult _failure(
    Object error,
    StackTrace stackTrace, {
    _Target? at,
  }) {
    if (alwaysRefusalIn(error) case final refused?) throw refused;
    if (error case LibreChatSignInNeedsHttps(:final address)) {
      if (at != null) _offered[address] = at.server.baseUrl;
      return LibreChatSignInResult(
        outcome: LibreChatSignInOutcome.needsHttps,
        serverMessage: _container
            .read(coreStringsProvider)
            .signInHttpsNeeded(address),
        httpsAddress: address,
      );
    }
    if (error is LibreChatApiException) {
      return LibreChatSignInResult(
        outcome: LibreChatSignInOutcome.rejected,
        serverMessage: libreChatRefusalText(error),
      );
    }
    DebugLogger.error(
      'librechat-sign-in-failed',
      scope: 'daemon/librechat',
      error: error,
      stackTrace: stackTrace,
    );
    return const LibreChatSignInResult(outcome: LibreChatSignInOutcome.failed);
  }

  // -------------------------------------------------------------------------
  // Composer
  // -------------------------------------------------------------------------

  Future<LibreChatComposer> composer(LibreChatComposerTarget request) async {
    final model = await _model(request.modelId);
    if (model == null || !isLibreChatModel(model)) {
      return const LibreChatComposer();
    }
    final options = await libreChatComposerOptionsFor(
      model,
      capabilities: () =>
          readSettled(_container, libreChatCapabilitiesProvider.future),
      api: () => _container.read(libreChatApiServiceProvider),
    );
    return LibreChatComposer(
      libreChat: true,
      webSearchToolId: options.webSearch ? kLibreChatWebSearchToolId : null,
      codeInterpreterToolId: options.codeInterpreter
          ? kLibreChatCodeToolId
          : null,
      fileSearchToolId: options.fileSearch ? kLibreChatFileSearchToolId : null,
      mcpServers: <LibreChatMcpServerDto>[
        for (final server in options.mcpServers)
          LibreChatMcpServerDto(
            name: server.name,
            toolId: server.toolId,
            toolCount: server.toolCount,
            needsConnection: server.needsConnection,
          ),
      ],
      prompts: options.prompts,
      webUrl: _container.read(libreChatFileBaseUrlProvider),
    );
  }

  Future<core.Model?> _model(String? id) async {
    if (id == null || id.isEmpty) return currentModel(_container);
    final List<core.Model> models;
    try {
      models = await readSettled(_container, modelsProvider.future);
    } on Object {
      return null;
    }
    return models.where((model) => model.id == id).firstOrNull;
  }

  // -------------------------------------------------------------------------
  // Memories
  // -------------------------------------------------------------------------

  /// The account's memories with its own rights: if another account signs
  /// in while they are read, nothing goes out (one account's memories never
  /// with another's rights).
  Future<LibreChatMemories> memories() async {
    _requireSignedIn();
    final account = _container.read(libreChatApiServiceProvider);
    forgetFailure(_container, libreChatMemoriesProvider);
    final state = await readFirstAnswer(_container, libreChatMemoriesProvider);
    final capabilities = await readSettled(
      _container,
      libreChatCapabilitiesProvider.future,
    );
    _sameAccount(account);
    final usage = state.memories.usage;
    return LibreChatMemories(
      enabled: state.enabled,
      memories: <LibreChatMemoryDto>[
        for (final memory in state.memories.memories)
          LibreChatMemoryDto(
            key: memory.key,
            value: memory.value,
            tokenCount: memory.tokenCount ?? 0,
            updatedMs: memory.updatedAt?.millisecondsSinceEpoch,
          ),
      ],
      totalTokens: state.memories.totalTokens,
      tokenLimit: state.memories.tokenLimit,
      usagePercent: usage == null ? null : (usage * 100).round(),
      canCreate: capabilities.memoryActions.create,
      canUpdate: capabilities.memoryActions.edit,
      canOptOut: capabilities.memoryActions.toggle,
    );
  }

  Future<LibreChatMemories> saveMemory(LibreChatMemoryEdit request) async {
    _requireSignedIn();
    final draft = LibreChatMemoryDraft(
      originalKey: request.originalKey,
      key: request.key,
      value: request.value,
    );
    if (!draft.validKey) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'key': draft.key},
        debugMessage: 'a memory key takes lowercase letters and underscores',
      );
    }
    await _write(
      () => _container
          .read(libreChatMemoriesProvider.notifier)
          .save(
            originalKey: draft.originalKey,
            key: draft.key,
            value: draft.value,
          ),
    );
    return memories();
  }

  Future<LibreChatMemories> deleteMemory(LibreChatMemoryRef request) async {
    _requireSignedIn();
    await _write(
      () => _container
          .read(libreChatMemoriesProvider.notifier)
          .delete(request.key),
    );
    return memories();
  }

  Future<LibreChatMemories> setMemoriesEnabled(
    LibreChatMemoryToggle request,
  ) async {
    _requireSignedIn();
    await _write(
      () => _container
          .read(libreChatMemoriesProvider.notifier)
          .setEnabled(request.enabled),
    );
    return memories();
  }

  /// The memories controller lives only while read: it is read first, so a
  /// write lands on a built one, a list that failed before is asked for again,
  /// and refused writes leave as the server's
  /// words. A write is the account's it was asked for: if another account
  /// signed in while the list was read, it is refused, never sent there.
  Future<void> _write(Future<void> Function() write) async {
    final account = _container.read(libreChatApiServiceProvider);
    forgetFailure(_container, libreChatMemoriesProvider);
    await readFirstAnswer(_container, libreChatMemoriesProvider);
    _sameAccount(account);
    try {
      await write();
    } on LibreChatApiException catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        args: refusalArgs(error),
        debugMessage: 'LibreChat refused: ${libreChatRefusalText(error)}',
      );
    }
  }

  /// Refuses (session expired) once another LibreChat account than
  /// [account] -- the one a request began under -- is signed in.
  void _sameAccount(LibreChatApiService? account) {
    if (!identical(_container.read(libreChatApiServiceProvider), account)) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'another LibreChat account signed in meanwhile',
      );
    }
  }

  void _requireSignedIn() {
    if (_container.read(libreChatApiServiceProvider) == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'no LibreChat account is signed in',
      );
    }
  }

  // -------------------------------------------------------------------------
  // Duplicate
  // -------------------------------------------------------------------------

  /// Copies LibreChat chat [request] whole, on its server, and stores the
  /// copy: the phone's Duplicate.
  Future<ChatForked> duplicate(ChatRef request) async {
    _requireSignedIn();
    try {
      final copy = await copyLibreChatConversation(_container, request.id);
      return ChatForked(chatId: copy.id);
    } on LibreChatApiException catch (error) {
      throw libreChatCopyError(error);
    }
  }
}

/// A sign-in's round and the account in charge when it began.
typedef _Begun = ({int round, AccountScope account});

/// The server a sign-in goes to, as it asks it, and what its probe read.
typedef _Target = ({
  LibreChatServer server,
  LibreChatServerInfo info,
  String? routing,
});

final class _TwoFactorFlow {
  _TwoFactorFlow({
    required this.target,
    required this.challenge,
    required this.begun,
  });

  final _Target target;
  final LibreChatTwoFactorFlow challenge;

  /// The password step's round and account in charge.
  final _Begun begun;
}
