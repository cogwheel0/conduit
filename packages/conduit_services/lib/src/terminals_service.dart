import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/features/terminal/controllers/terminal_events_watcher.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/chat_terminals.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_port_preview.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/terminal/services/terminal_shell.dart';
import 'package:conduit_core/features/terminal/services/terminal_shell_list.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/network/conduit_user_agent.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/server_tls_http_client_factory.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:crypto/crypto.dart' show sha1;
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'event_bus.dart';
import 'https_only_args.dart';
import 'settled.dart';
import 'terminal_model_scope.dart';

part 'terminals_service_chats.dart';

/// The chat scope the terminal page uses when no chat is open, as mobile's
/// sidebar terminal does.
const String _pageScope = 'sidebar-terminal';

/// What one operation's sockets use, read once at its start: the account
/// session and its terminal service, which gives the address and what the
/// handshake carries. The two therefore always come from the same account.
final class _Link {
  _Link(this.account, this.service);

  final Object account;
  final TerminalService service;
}

/// One terminal server in one scope, as a window refers to it.
final class _Handle {
  _Handle(this.account, this.server, this.scopeId, this.features);

  /// The account session it was attached under.
  final Object account;
  final TerminalServerInfo server;
  final String scopeId;
  final TerminalServerFeatures features;

  /// Port previews already serving, by port.
  final Map<int, PortPreview> previews = <int, PortPreview>{};

  /// The events sockets keeping the watched directory and the ports live
  /// (`terminal.watch`): files first, then ports. Empty until watched.
  final List<TerminalEventsWatcher> watchers = <TerminalEventsWatcher>[];

  /// The folder the terminal was last set to through this handle.
  String? folder;
  Future<void> settingFolder = Future<void>.value();

  /// The directory last asked to be watched, also while nothing could be.
  String? watched;

  void stopWatching() {
    for (final watcher in watchers) {
      watcher.stop();
    }
    watchers.clear();
  }

  /// What others opened through this handle and end with it
  /// ([TerminalsService.whileAttached]): a Computer view's relay.
  final List<Future<void> Function()> releases = <Future<void> Function()>[];

  /// The shell its page shows.
  TerminalShell? shell;

  /// Ends each shell open through this handle. With [taken], the window is
  /// told that it has the terminal no longer.
  final Set<void Function({required bool taken})> shells = {};

  void endShells({bool taken = false}) {
    for (final end in shells.toList()) {
      end(taken: taken);
    }
  }

  Future<void> close() async {
    endShells();
    for (final release in releases) {
      try {
        await release();
      } on Object {
        // The rest still go.
      }
    }
    releases.clear();
    stopWatching();
    for (final preview in previews.values) {
      await preview.close();
    }
    previews.clear();
  }
}

/// Implements `terminal.*`, `WS /terminal/{handle}` and
/// `POST /terminal-upload`.
///
/// A window never sees a terminal's credential. It asks for a handle, and
/// the daemon adds the Open WebUI token or the server's key on everything
/// done through it: REST calls through the core's [TerminalService], the
/// shell's socket -- whose first frame is the credential -- and port
/// previews.
final class TerminalsService {
  /// [modelFor] is the model a turn in a chat (null: a new chat) runs with,
  /// which a terminal made per model is used for. [fixedMachineOf] is the
  /// one that a chat is held to, if any.
  TerminalsService(
    this._container, {
    EventBus? events,
    Future<String> Function(String? chatId)? modelFor,
    Future<({String? id, bool unread, bool own})> Function(String chatId)?
    fixedMachineOf,
  }) : _events = events,
       _modelFor = modelFor,
       _fixedMachineOf = fixedMachineOf {
    // A handle, and every preview and watch it opened, belongs to the
    // account it was attached under: a system terminal's base and its token
    // are that account's. When the account changes they go, so an old handle
    // cannot pair one account's server with another's token, and no preview
    // goes on sending a credential after its sign-out.
    _accountWatch = _container.listen<Object?>(
      openWebUiAuthSessionEpochProvider,
      (previous, next) {
        _sessionNumber += 1;
        unawaited(_closeHandles());
      },
    );
  }

  final ProviderContainer _container;
  final EventBus? _events;
  final Future<String> Function(String? chatId)? _modelFor;
  final Future<({String? id, bool unread, bool own})> Function(String chatId)?
  _fixedMachineOf;
  late final ProviderSubscription<Object?> _accountWatch;

  /// From the first `terminal.watch` on.
  ProviderSubscription<TerminalService?>? _serviceWatch;
  final Map<String, _Handle> _handles = <String, _Handle>{};

  /// Which of this service's account sessions is in use: a handle starts
  /// with its own, so that one of an ended session is known as such.
  int _sessionNumber = 0;
  final Random _random = Random.secure();

  TerminalService _service() =>
      _container.read(terminalServiceProvider) ??
      (throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'terminals live on the server; sign in first',
      ));

  static String _scope(String scopeId) =>
      scopeId.trim().isEmpty ? _pageScope : scopeId.trim();

  // ---------------------------------------------------------------------------
  // Servers
  // ---------------------------------------------------------------------------

  /// Every server the account's chats may use, those that need a saved chat
  /// among them.
  Future<List<TerminalServerInfo>> _chatServers() => _guard(() async {
    final servers = await _service().getAvailableServers();
    return servers.where((s) => s.chatContextAvailable).toList(growable: false);
  });

  /// The servers usable in [scopeId]: a chat, or the page with none. One
  /// made per model is used for [modelId], else for the chat's model (the
  /// page's: New Chat's).
  Future<List<TerminalServerInfo>> _available(
    String scopeId, {
    String? modelId,
  }) async {
    final scope = _scope(scopeId);
    return [
      for (final server in await withTerminalModel(
        await _chatServers(),
        // An empty name is no model's.
        (modelId ?? '').trim().isEmpty ? _modelFor : (_) async => modelId!,
        scope,
      ))
        if (server.isAvailableForChatScope(scope)) server,
    ];
  }

  /// Every server the account's chats may use, for the window's page and
  /// composer. One made per model goes with New Chat's model; while New Chat
  /// has none ([TerminalServerInfo.needsModel]) it is left to saved chats,
  /// each with its own.
  Future<List<TerminalServerInfo>> _windowServers() async {
    final servers = await _chatServers();
    if (!servers.any((s) => s.requiresModelContext)) return servers;
    final modelId = await terminalModelIn(_modelFor, _pageScope);
    return [for (final server in servers) server.forModel(modelId)];
  }

  /// The servers [scopeId]'s chat may use. With none, every one the
  /// account's chats may use: the window offers one that needs a saved chat
  /// only to a saved chat, and never on the page, which opens outside any.
  /// The one selected is the one the chat uses: its coding agent's, its
  /// folder's, or else the one chosen for chats.
  Future<TerminalServers> servers(String scopeId) async {
    final servers = scopeId.trim().isEmpty
        ? await _windowServers()
        : await _available(scopeId);
    final selected = await _selectedIn(scopeId.trim(), servers);
    final ownRemoved = _container.read(ownConnectionsRemovedProvider);
    return TerminalServers(
      servers: <TerminalServerDto>[
        for (final server in servers)
          TerminalServerDto(
            id: server.selectionId,
            name: server.displayName,
            kind: server.kind.name,
            requiresSavedChat:
                server.requiresSavedChatContext || server.needsModel,
            device: server.isTetherDevice,
            pageOnly: server.isDirect && ownRemoved,
          ),
      ],
      selectedId: selected?.selectionId,
    );
  }

  /// Selects the terminal chats send and the page opens, from the chat
  /// [scopeId] (or none), which must be able to use it. A direct server is
  /// also marked in the account's settings, where mobile and the web client
  /// read the choice.
  Future<TerminalServers> select(
    String? serverId, {
    String scopeId = '',
  }) async {
    final session = _session();
    _service();
    final chat = scopeId.trim();
    if (isSavedTerminalChatScopeId(chat) &&
        _container.read(chatsHaveTheirOwnTerminalProvider)) {
      return _selectFor(chat, serverId, session);
    }
    final selection = _container.read(selectedTerminalIdProvider.notifier);
    var taken = false;
    // Before anything is read: a message sent right after goes with it.
    try {
      await _guard(
        () => _container
            .read(terminalPicksProvider.notifier)
            .pick(
              serverId,
              show: selection.set,
              find: () async {
                if (serverId == null) return null;
                final servers = await _available(scopeId);
                // The list, and the pick from it, are the account's the request
                // began under; another one's selection is never written with them.
                _requireSession(session);
                return servers
                        .where((s) => s.selectionId == serverId)
                        .firstOrNull ??
                    (throw RpcError(
                      code: ConduitErrorCodes.notFound,
                      debugMessage: 'no terminal server $serverId',
                    ));
              },
            ),
      );
      _requireSession(session);
      taken = true;
      return await servers('');
    } on RpcError catch (error) {
      _requireSession(session);
      // For the window, which shows the pick and can't know: taken, though the list
      // could not be read, or what is in force instead.
      final now = taken ? serverId ?? '' : await _inForce();
      _requireSession(session);
      throw error.copyWith(args: {...error.args, 'selectedId': ?now});
    }
  }

  /// The terminal in force as [servers] says it, or '' for none. Null where nobody
  /// knows, as the account's settings can't be read.
  Future<String?> _inForce() async {
    final picked = _container.read(selectedTerminalIdProvider);
    if (picked != null) return picked;
    try {
      final servers = await _service().getAvailableServers().timeout(
        const Duration(seconds: 5),
      );
      final server = pickedTerminalServer(
        servers,
        null,
        letGo: _container.read(terminalPicksProvider),
      );
      return server?.selectionId ?? '';
    } on Object {
      final marked = _container.read(terminalPicksProvider.notifier).marked;
      return marked == null ? null : marked.id ?? '';
    }
  }

  // ---------------------------------------------------------------------------
  // Handles, files, ports
  // ---------------------------------------------------------------------------

  Future<TerminalAttached> attach(TerminalAttach request) async {
    final session = _session();
    if (request.accountId case final id?
        when _container.read(apiServiceProvider)?.serverConfig.id != id) {
      _sessionEnded();
    }
    final scope = _scope(request.scopeId);
    final server = (await _available(
      request.scopeId,
      modelId: request.modelId,
    )).where((s) => s.selectionId == request.serverId).firstOrNull;
    _requireSession(session);
    if (server == null) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no terminal server ${request.serverId} here',
      );
    }
    final service = _service();
    final features = await service.getFeatures(server, sessionScopeId: scope);
    final portProxy = !server.isSystem || await _systemPortProxy();
    final supported = features.terminal;
    final cwd = supported
        ? await _guard(() => service.getCwd(server, sessionScopeId: scope))
        : null;
    // Attached under another account than the one now in use, or after the
    // service stopped: the cleanup has run, so this handle would outlive it.
    _requireSession(session);
    if (_disposed) {
      throw const RpcError(
        code: ConduitErrorCodes.daemonUnavailable,
        debugMessage: 'the terminals stopped',
      );
    }
    final handle = '$_sessionNumber.${_newKey()}';
    _handles[handle] = _Handle(session, server, scope, features)
      ..folder = cwd == null ? null : ensureTerminalDirectoryPath(cwd);
    final opening = terminalPortOpening(
      isDirect: server.isDirect,
      portProxy: portProxy,
      browserFeature: features.browser,
    );
    return TerminalAttached(
      handle: handle,
      cwd: ensureTerminalDirectoryPath(cwd ?? '/'),
      supported: supported,
      listsShells: supported && server.listsOwnShells(features),
      portsOpenIn: switch (opening) {
        TerminalPortOpening.preview => TerminalPortsOpen.preview,
        TerminalPortOpening.computer => TerminalPortsOpen.computer,
        TerminalPortOpening.listed => TerminalPortsOpen.listed,
      },
    );
  }

  /// Whether the server's machines still have its port proxy, from the
  /// server's version read now: the saved config can be older than the
  /// server (a fresh sign-in has none, and an upgrade changes it), and a
  /// wrong answer opens a port where 0.14.2 refuses it.
  Future<bool> _systemPortProxy() async {
    try {
      await readSettled(_container, backendConfigProvider.future);
      await _container.read(backendConfigProvider.notifier).refresh();
    } on Object {
      // Unknown, then: the proxy answers for itself.
    }
    return _container.read(systemTerminalPortProxyProvider);
  }

  _Handle _handle(String handle) =>
      _handles[handle] ??
      (throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no such terminal handle',
      ));

  /// Ends [release] with [handle]: when it is detached, its account
  /// changes or the service stops. False, keeping nothing, when the handle
  /// is gone already.
  bool whileAttached(String handle, Future<void> Function() release) {
    final h = _handles[handle.trim()];
    if (h == null) return false;
    h.releases.add(release);
    return true;
  }

  /// The server and scope [handle] names, for the Computer view of its
  /// machine (`computer.*` with a terminal handle).
  ({TerminalServerInfo server, String scopeId}) computerTarget(String handle) {
    final h = _handle(handle.trim());
    return (server: h.server, scopeId: h.scopeId);
  }

  /// One directory, folders first. The shell's working directory follows,
  /// as mobile's does, so the next `ls` in a new shell is there too.
  Future<TerminalListing> list(TerminalPath request) async {
    final path = ensureTerminalDirectoryPath(request.path);
    final entries = await _inItsSession(request.handle, (h) async {
      final service = _service();
      final entries = await service.listFiles(
        h.server,
        path,
        sessionScopeId: h.scopeId,
      );
      // Only for another folder than the last: reading the same one again, as
      // after a reconnect, would put back what somebody else set since.
      if (h.folder != path) {
        h.folder = path;
        // One after the other: the last one asked for is the one it keeps.
        h.settingFolder = h.settingFolder.then((_) async {
          if (h.folder != path || !identical(h.account, _session())) return;
          try {
            await service.setCwd(h.server, path, sessionScopeId: h.scopeId);
          } on Object {
            if (h.folder == path) h.folder = null;
          }
        });
      }
      return entries;
    });
    final sorted = [...entries]
      ..sort((a, b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    return TerminalListing(
      path: path,
      entries: <TerminalEntry>[
        for (final entry in sorted)
          TerminalEntry(
            name: entry.displayName,
            path: entry.path,
            directory: entry.isDirectory,
            size: entry.size,
            modifiedAtMs: entry.modifiedAt?.millisecondsSinceEpoch,
          ),
      ],
    );
  }

  /// What [ask] gets through [handle], which belongs to the account session
  /// it was attached in: no later one is given it, nor told that it failed.
  Future<T> _inItsSession<T>(
    String handle,
    Future<T> Function(_Handle handle) ask,
  ) async {
    final session = _session();
    final number = int.tryParse(handle.split('.').first);
    if (number != null && number != _sessionNumber) _sessionEnded();
    final h = _handle(handle);
    _requireSession(h.account);
    try {
      return await _guard(() => ask(h));
    } finally {
      _requireSession(session);
    }
  }

  Future<TerminalFileContent> read(TerminalPath request) =>
      _inItsSession(request.handle, (h) async {
        final file = await _service().readFile(
          h.server,
          request.path,
          sessionScopeId: h.scopeId,
        );
        final bytes = file.bytes;
        return TerminalFileContent(
          name: file.fileName,
          contentType: file.contentType,
          path: file.path,
          text: file.text,
          base64: bytes == null ? null : base64Encode(bytes),
          html: await _html(file),
        );
      });

  Future<TerminalHtmlFile?> _html(TerminalFileReadResult file) async {
    final text = file.text;
    if (text == null ||
        !isHtmlFile(name: file.fileName, contentType: file.contentType)) {
      return null;
    }
    if (text.length > kHtmlFilePageMaxLength) {
      return const TerminalHtmlFile(tooLong: true);
    }
    try {
      return TerminalHtmlFile(
        missesParts: await _container
            .read(workerManagerProvider)
            .schedule(
              htmlFileLoadsOtherFiles,
              text,
              debugLabel: 'html_file_page',
            ),
      );
    } catch (error, stackTrace) {
      // The text is there: the file opens, and its page with no word on
      // what that lacks.
      DebugLogger.error(
        'html-file-check-failed',
        scope: 'daemon/terminals',
        error: error,
        stackTrace: stackTrace,
      );
      return const TerminalHtmlFile();
    }
  }

  Future<TerminalFileContent> download(TerminalPath request) async {
    final file = await _inItsSession(
      request.handle,
      (h) => _service().downloadFile(
        h.server,
        request.path,
        sessionScopeId: h.scopeId,
      ),
    );
    return TerminalFileContent(
      name: file.fileName,
      contentType: file.contentType,
      base64: base64Encode(file.bytes),
    );
  }

  Future<void> fileAction(TerminalFileAction action) async {
    await _inItsSession(action.handle, (h) async {
      final service = _service();
      switch (action.op) {
        case TerminalFileOp.mkdir:
          await service.createDirectory(
            h.server,
            action.path,
            sessionScopeId: h.scopeId,
          );
        case TerminalFileOp.delete:
          await service.deleteEntry(
            h.server,
            action.path,
            sessionScopeId: h.scopeId,
          );
        case TerminalFileOp.move:
          final destination = action.destination ?? '';
          if (destination.trim().isEmpty) {
            throw const RpcError(
              code: ConduitErrorCodes.invalidParams,
              debugMessage: 'a move needs a destination',
            );
          }
          await service.moveEntry(
            h.server,
            action.path,
            destination,
            sessionScopeId: h.scopeId,
          );
      }
    });
  }

  Future<TerminalPorts> ports(String handle) async {
    final h = _handle(handle);
    final ports = await _guard(
      () => _service().getListeningPorts(h.server, sessionScopeId: h.scopeId),
    );
    return TerminalPorts(
      ports: <TerminalPort>[
        for (final port in ports)
          TerminalPort(port: port.port, pid: port.pid, process: port.process),
      ],
    );
  }

  /// Keeps [TerminalWatch.path] and the ports live through the terminal's
  /// events sockets, as mobile's terminal does, publishing
  /// `terminal.changed`. A server without the `events` feature is never
  /// asked; the window then refreshes on demand.
  TerminalWatching watch(TerminalWatch request) {
    // A read tells the listeners of a change at once: an account that changed
    // just now takes its handles, and new settings start the watches anew,
    // here and not further down.
    _session();
    _container.read(terminalServiceProvider);
    final h = _handle(request.handle);
    final path = ensureTerminalDirectoryPath(request.path);
    if (!h.features.events) return const TerminalWatching();
    h.watched = path;
    _serviceWatch ??= _container.listen<TerminalService?>(
      terminalServiceProvider,
      (_, service) => _watchAnew(service),
    );
    if (h.watchers.isNotEmpty) {
      h.watchers.first.watchPath(path);
      return TerminalWatching(live: h.watchers.any((w) => w.active));
    }
    return TerminalWatching(live: _startWatching(request.handle, h, path));
  }

  /// The server's settings changed: every watch ends, and goes on with
  /// [service], which the terminal itself connects with from now on.
  void _watchAnew(TerminalService? service) {
    // Before the loop: an account that changed just now takes its handles.
    final session = _session();
    for (final MapEntry(key: handle, value: h) in _handles.entries) {
      h.stopWatching();
      final path = h.watched;
      if (service == null || path == null) continue;
      // Another account's: it goes with its own ([_closeHandles]).
      if (identical(h.account, session)) _startWatching(handle, h, path);
    }
  }

  /// Opens [h]'s watches with the service in use now, and says whether one
  /// could be.
  bool _startWatching(String handle, _Handle h, String path) {
    final link = _link();
    final token = _token(h.server);
    if (token == null && h.server.isSystem) return false;
    // Read at each connection: a reconnect after a renewal signs in with it.
    Map<String, dynamic> auth() => buildTerminalWebSocketAuthPayload(
      h.server,
      token: latestOfSession(token, _token(h.server)) ?? '',
      sessionScopeId: h.scopeId,
    );
    final uri = link.service.buildEventsWebSocketUri(h.server);
    // Every reconnect goes with this link: after an account change it is
    // refused (and the watch stops) rather than sent with another account's
    // credentials.
    WebSocketChannel open(Uri uri, {required TerminalServerKind kind}) =>
        _connect(h.server, uri, link);
    TerminalEventsWatcher watcher({String? path, bool ports = false}) =>
        TerminalEventsWatcher(
          openChannel: open,
          uri: uri,
          kind: h.server.kind,
          authPayload: auth,
          path: path,
          ports: ports,
          onEvent: (event) => _changed(handle, event),
        );
    h.watchers
      ..add(watcher(path: path))
      ..add(watcher(ports: true));
    for (final w in h.watchers) {
      w.start();
    }
    final live = h.watchers.any((w) => w.active);
    // Neither could be opened at all (an unreadable client certificate): the
    // next watch starts over.
    if (!live) h.watchers.clear();
    return live;
  }

  void _changed(String handle, TerminalEvent event) {
    if (!_handles.containsKey(handle)) return;
    final payload = switch (event) {
      TerminalFilesChanged() => TerminalChanged(handle: handle, files: true),
      TerminalPortsChanged(:final ports) => TerminalChanged(
        handle: handle,
        ports: <TerminalPort>[
          for (final port in ports)
            TerminalPort(port: port.port, pid: port.pid, process: port.process),
        ],
      ),
    };
    _events?.emit(ConduitEventSpecs.terminalChanged, payload);
  }

  /// Lets [handle] go: its watch stops and its previews close. Unknown
  /// handles are fine (a window may detach twice).
  Future<void> detach(String handle) async {
    await _handles.remove(handle)?.close();
  }

  /// The [_Link] for an operation, read now.
  _Link _link() => _Link(_session(), _service());

  /// A socket to [server] at [uri], which [link]'s service gave
  /// ([terminalChannelConnectorProvider]). Refused once another account
  /// session is in use than [link]'s.
  WebSocketChannel _connect(TerminalServerInfo server, Uri uri, _Link link) {
    _requireSession(link.account);
    return _container.read(terminalChannelConnectorProvider)(
      uri,
      kind: server.kind,
      service: link.service,
    );
  }

  /// The credential the daemon adds for [server]: Open WebUI's token for
  /// its own terminals, a direct terminal's key.
  String? _token(TerminalServerInfo server) => server.isSystem
      ? _container.read(apiServiceProvider)?.authToken
      : server.apiKey;

  /// Puts [bytes] into [directory] on the terminal's machine.
  Future<void> upload({
    required String handle,
    required String directory,
    required String name,
    required List<int> bytes,
  }) async {
    await _inItsSession(handle, (h) {
      Future<void> send() => _service().uploadBytes(
        h.server,
        directory,
        bytes,
        name,
        sessionScopeId: h.scopeId,
      );
      // A terminal of its own has no address among the accounts'.
      return h.server.isSystem ? sendingFile(send) : send();
    });
  }

  // ---------------------------------------------------------------------------
  // The shell
  // ---------------------------------------------------------------------------

  /// The live shells of the handle's page, then the account's others. A server
  /// whose list may not be the account's own isn't asked.
  Future<TerminalShells> shells(String handle) =>
      _inItsSession(handle, (h) async {
        if (!h.server.listsOwnShells(h.features)) {
          return const TerminalShells();
        }
        final live = await listTerminalShells(
          _container.read,
          _service(),
          h.server,
          sessionScopeId: h.scopeId,
        );
        return TerminalShells(
          onlyBegunHere: h.server.isDirect,
          shells: <TerminalShellDto>[
            for (final TerminalListedShell(:shell, :origin, :title) in live)
              TerminalShellDto(
                id: shell.id,
                startedAtMs: shell.startedAt?.millisecondsSinceEpoch,
                program: shell.program,
                shown: shell.id == h.shell?.session.sessionId,
                chatId: shell.chatId,
                chatTitle: title,
                chatKind: switch (origin) {
                  null => null,
                  TerminalShellOrigin.chat => TerminalShellChat.saved,
                  TerminalShellOrigin.deletedChat => TerminalShellChat.deleted,
                  TerminalShellOrigin.temporaryChat =>
                    TerminalShellChat.temporary,
                  TerminalShellOrigin.noChat => TerminalShellChat.none,
                  TerminalShellOrigin.other => TerminalShellChat.other,
                },
              ),
          ],
        );
      });

  /// Ends a shell the server lists for the account; one it doesn't is gone
  /// already, or not the account's.
  Future<void> endShell(TerminalShellRef request) =>
      _inItsSession(request.handle, (h) async {
        if (!h.server.listsOwnShells(h.features)) return;
        final service = _service();
        final scope = await service.scopeOfShell(
          h.server,
          request.shellId,
          sessionScopeId: h.scopeId,
        );
        _requireSession(h.account);
        if (scope == null) return;
        await service.endShell(
          h.server,
          request.shellId,
          sessionScopeId: h.scopeId,
          elsewhere: scope != h.scopeId,
        );
      });

  /// Whether [handle] names a terminal, so the tunnel route can refuse
  /// before upgrading.
  bool knows(String handle) => _handles.containsKey(handle);

  /// Joins [window] to the shell of the handle's server that was [chosen], or
  /// closes it; with none chosen, to the page's [last] or newest one, or a new
  /// one ([TerminalShell]). `{"type":"shell","id":"…","keeps":true}` names it,
  /// and says whether it goes on without the window, before the first that is
  /// heard of it.
  ///
  /// The daemon opens the session, connects, and sends the credential as
  /// the first frame. After that it is a pipe: the window's keystrokes go
  /// up as binary frames, its `resize` and `ping` messages as text, and
  /// the shell's output comes back unchanged. What a joined shell said before
  /// comes between `{"type":"replay","on":true}` and the same with false.
  /// Either end closing closes the other.
  Future<void> tunnel(
    String handle,
    StreamChannel<dynamic> window, {
    String? chosen,
    String? last,
  }) async {
    final h = _handles[handle];
    if (h == null) {
      await _closeWith(window, 4404, 'no such terminal');
      return;
    }
    // The credentials are the account's in use now, read before any await
    // with the service that gives the address: after a switch they are
    // another account's, for another server.
    final opened = _token(h.server);
    final TerminalShell shell;
    try {
      final link = _link();
      shell = await TerminalShell.open(
        service: link.service,
        server: h.server,
        sessionScopeId: h.scopeId,
        mayJoin: h.server.listsOwnShells(h.features),
        openChannel: (uri) => _connect(h.server, uri, link),
        // A renewal of that session may have landed during the waits.
        token: () => latestOfSession(opened, _token(h.server)),
        requireCurrent: () => _requireSession(link.account),
        chosen: chosen,
        last: last,
      );
      h.shell = shell;
    } on Object catch (error) {
      DebugLogger.warning(
        'terminal connect failed: $error',
        scope: 'daemon/terminals',
      );
      await _closeWith(window, 4502, 'could not reach the terminal');
      return;
    }
    // The handle was let go meanwhile.
    if (!identical(_handles[handle], h)) {
      unawaited(shell.close());
      await _closeWith(window, 4404, 'no such terminal');
      return;
    }
    final done = Completer<void>();
    void finish({bool taken = false}) {
      if (done.isCompleted) return;
      done.complete();
      if (identical(h.shell, shell)) h.shell = null;
      unawaited(shell.close());
      unawaited(
        taken
            ? _closeWith(window, 4404, 'no such terminal')
            : window.sink.close(),
      );
    }

    h.shells.add(finish);
    final fromWindow = window.stream.listen(
      (message) {
        // Keystrokes are bytes; `resize` and `ping` are JSON text. Both
        // are passed on as they came.
        if (message is String || message is List<int>) {
          shell.send(message as Object);
        }
      },
      onDone: finish,
      onError: (Object _) => finish(),
      cancelOnError: true,
    );
    var replay = false;
    String? named;
    final fromShell = shell.output.listen(
      (output) {
        final id = shell.session.sessionId;
        if (id != named) {
          named = id;
          window.sink.add(
            jsonEncode(<String, Object>{
              'type': 'shell',
              'id': id,
              'keeps': shell.goesOn,
            }),
          );
        }
        if (output.replay != replay) {
          replay = output.replay;
          window.sink.add(
            jsonEncode(<String, Object>{'type': 'replay', 'on': replay}),
          );
        }
        window.sink.add(output.data);
      },
      onDone: finish,
      onError: (Object _) => finish(),
      cancelOnError: true,
    );
    await done.future;
    h.shells.remove(finish);
    await fromWindow.cancel();
    await fromShell.cancel();
  }

  /// Closes [channel] with [code] where it is a WebSocket; any other
  /// channel only closes.
  static Future<void> _closeWith(
    StreamChannel<dynamic> channel,
    int code,
    String reason,
  ) {
    final sink = channel.sink;
    return sink is WebSocketSink ? sink.close(code, reason) : sink.close();
  }

  // ---------------------------------------------------------------------------
  // Port previews
  // ---------------------------------------------------------------------------

  /// An address for the system browser that shows [port] of the
  /// terminal's machine, through the server's proxy.
  ///
  /// Served from a listener of its own, not the daemon's port: a page being
  /// previewed is whatever the user is developing, and it must not share an
  /// origin with the routes that honour the daemon's token. The address
  /// carries a key; the first visit swaps it for a cookie and every later
  /// request must bring it back.
  ///
  /// Behind a sign-in proxy in front of Open WebUI, its own terminals'
  /// previews carry the proxy's cookies and headers as every other request
  /// to the server does (never Open WebUI's own cookies), and use the
  /// server's TLS settings.
  Future<TerminalPreview> previewPort(TerminalPortRef request) async {
    final session = _session();
    final h = _handle(request.handle);
    TerminalPreview shown(PortPreview preview) => TerminalPreview(
      url: preview.entryUrl,
      scripts: const [terminalPreviewNavigationScript],
      server: '${h.server.baseUrl}',
    );
    // Before a preview already open: one opened while the server's version
    // was unknown, or before its upgrade, would show the refusal as a page.
    if (h.server.isSystem &&
        !_container.read(systemTerminalPortProxyProvider)) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'the server opens a machine\'s ports only in its browser',
      );
    }
    final existing = h.previews[request.port];
    if (existing != null) return shown(existing);
    // The port proxy's root for this port: `{terminal}/proxy/{port}/`.
    final base = TerminalPreviewNavigator.proxy(
      terminalBaseUri: h.server.baseUrl,
    ).pageUri(Uri(scheme: 'http', host: 'localhost', port: request.port));
    final service = _service();
    final opened = _token(h.server);
    final preview = await PortPreview.start(
      upstream: base,
      token: () => latestOfSession(opened, _token(h.server)),
      key: _newKey(),
      cookies: service.proxyCookiesForServer(h.server),
      // Every page, script and socket of the preview names the instance, as
      // the terminal's other calls do: a machine made per model or per chat
      // answers 409 without it.
      headers: {
        ...service.computerProxyHeadersForServer(h.server),
        if (h.server.isSystem)
          ...service.machineContextHeaders(h.server, sessionScopeId: h.scopeId),
      },
      client: h.server.isSystem
          ? ServerTlsHttpClientFactory.createHttpClient(
              service.api.serverConfig,
            )
          : null,
    );
    if (!identical(session, _session()) ||
        !identical(_handles[request.handle], h)) {
      await preview.close();
      _requireSession(session);
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no such terminal',
      );
    }
    h.previews[request.port] = preview;
    return shown(preview);
  }

  bool _disposed = false;

  Future<void> dispose() async {
    _disposed = true;
    _accountWatch.close();
    _serviceWatch?.close();
    await _closeHandles();
  }

  /// The account session now in use.
  Object _session() => _container.read(openWebUiAuthSessionEpochProvider);

  void _requireSession(Object session) {
    if (!identical(session, _session())) _sessionEnded();
  }

  static Never _sessionEnded() => throw const RpcError(
    code: ConduitErrorCodes.sessionExpired,
    debugMessage: 'the account changed',
  );

  Future<void> _closeHandles() async {
    final handles = _handles.values.toList();
    _handles.clear();
    // First, and all of them: nothing more is typed into the last account's
    // shells while the rest ends.
    for (final h in handles) {
      h.endShells(taken: true);
    }
    for (final h in handles) {
      await h.close();
    }
  }

  String _newKey() {
    final bytes = List<int>.generate(24, (_) => _random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// The server's failures as the protocol's errors.
  static Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on RpcError {
      rethrow;
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      throw RpcError(
        code: switch (status) {
          401 || 403 => ConduitErrorCodes.unauthorized,
          404 => ConduitErrorCodes.notFound,
          400 || 409 || 422 => ConduitErrorCodes.conflict,
          null => ConduitErrorCodes.connectionFailed,
          _ => ConduitErrorCodes.serverError,
        },
        args: <String, String>{'status': '${status ?? ''}'},
        debugMessage: 'terminal request failed ($status)',
        retryable: status == null || status >= 500,
      );
    }
  }
}

/// A loopback listener that forwards to one port behind a terminal
/// server's proxy, with the credential added: its pages, and the
/// WebSockets they open (a dev server's live reload), both ways.
///
/// The page it serves is untrusted: it may only reach its own port. So a
/// path that could climb out of the port's proxy is refused, a redirect is
/// handed to the browser rather than followed with the credential (one in
/// answer to a WebSocket is refused), and a state-changing request or a
/// WebSocket from another page on this computer is refused.
final class PortPreview {
  PortPreview._(
    this._server,
    this._key,
    this._upstream,
    this._token,
    this._cookies,
    this._headers,
    HttpClient? client,
  ) : _client = (client ?? HttpClient())
        ..userAgent = ConduitUserAgent.value
        ..autoUncompress = false;

  /// Named for this listener: cookies are kept per host, not per port,
  /// so two previews must not share a name.
  String get _cookie => 'conduit_preview_${_server.port}';

  final HttpServer _server;
  final String _key;
  final Uri _upstream;

  /// Read for each request: the session's token as it is then.
  final String? Function() _token;

  /// A sign-in proxy's cookies (by name) and headers, for Open WebUI's own
  /// terminals behind one; empty otherwise.
  final Map<String, String> _cookies;
  final Map<String, String> _headers;
  final HttpClient _client;

  /// The upstream's path prefix (`{terminal}/proxy/{port}`),
  /// without its trailing slash.
  String get _prefix => _upstream.path.replaceFirst(RegExp(r'/+$'), '');

  String get entryUrl =>
      'http://127.0.0.1:${_server.port}/.conduit-preview/$_key';

  static Future<PortPreview> start({
    required Uri upstream,
    required String? Function() token,
    required String key,
    Map<String, String> cookies = const <String, String>{},
    Map<String, String> headers = const <String, String>{},
    HttpClient? client,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final preview = PortPreview._(
      server,
      key,
      upstream,
      token,
      cookies,
      headers,
      client,
    );
    server.listen((request) => unawaited(preview._handle(request)));
    return preview;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.uri.path == '/.conduit-preview/$_key') {
        // The key, once per visit, for a cookie the rest of the visit
        // carries; `to` (a path on the port) is where the visit lands.
        response.cookies.add(
          Cookie(_cookie, _key)
            ..httpOnly = true
            ..path = '/'
            ..sameSite = SameSite.strict,
        );
        response
          ..statusCode = HttpStatus.found
          ..headers.set(
            HttpHeaders.locationHeader,
            previewLanding(request.uri.queryParameters['to']),
          );
        await response.close();
        return;
      }
      final presented = request.cookies
          .where((c) => c.name == _cookie)
          .map((c) => c.value)
          .firstOrNull;
      if (presented != _key) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }
      if (!previewPathAllowed(request.uri)) {
        response.statusCode = HttpStatus.badRequest;
        await response.close();
        return;
      }
      // A WebSocket is not held to the same-origin rule by the browser, so
      // it must come from the preview's own page too.
      if (!_safeMethods.contains(request.method) ||
          WebSocketTransformer.isUpgradeRequest(request)) {
        final origin = request.headers.value('origin');
        if (origin != null && origin != _origin) {
          response.statusCode = HttpStatus.forbidden;
          await response.close();
          return;
        }
      }
      final target = _upstream.replace(
        path: '$_prefix${previewUpstreamPath(request.uri.path, _prefix)}',
        query: request.uri.hasQuery ? request.uri.query : null,
      );
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        await _tunnel(request, target);
        return;
      }
      final forward = await _client.openUrl(request.method, target);
      // A redirect goes to the browser: followed here, the credential would
      // go along to wherever it points.
      forward.followRedirects = false;
      request.headers.forEach((name, values) {
        if (_hopByHop.contains(name) ||
            name == 'cookie' ||
            name == 'host' ||
            name == 'origin' ||
            name == 'referer') {
          return;
        }
        for (final value in values) {
          forward.headers.add(name, value, preserveHeaderCase: true);
        }
      });
      _headers.forEach(forward.headers.set);
      if (_cookies.isNotEmpty) {
        forward.headers.set(
          HttpHeaders.cookieHeader,
          [for (final e in _cookies.entries) '${e.key}=${e.value}'].join('; '),
        );
      }
      final token = _token();
      if (token != null && token.isNotEmpty) {
        forward.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      await forward.addStream(request);
      final answer = await forward.close();
      response.statusCode = answer.statusCode;
      answer.headers.forEach((name, values) {
        if (_hopByHop.contains(name) || name == 'set-cookie') return;
        for (final value in values) {
          response.headers.add(
            name,
            name == 'location'
                ? previewLocation(value, _upstream, _prefix)
                : value,
            preserveHeaderCase: true,
          );
        }
      });
      await response.addStream(answer);
      await response.close();
    } on Object catch (error) {
      DebugLogger.warning(
        'port preview failed: $error',
        scope: 'daemon/terminals',
      );
      try {
        response.statusCode = HttpStatus.badGateway;
        await response.close();
      } on Object {
        // The response had already started; nothing more to say.
      }
    }
  }

  String get _origin => 'http://127.0.0.1:${_server.port}';

  static const Set<String> _safeMethods = <String>{'GET', 'HEAD', 'OPTIONS'};

  /// The page's WebSockets open now, closed with the preview.
  final Set<WebSocket> _sockets = <WebSocket>{};

  /// A WebSocket the page opens (a dev server's live reload), passed to the
  /// port as its other requests are: the same credential, a sign-in
  /// proxy's cookies and headers, and the server's TLS settings, never the
  /// page's own cookie. The port answers first: refused there, it is
  /// refused here (502), and each side's close reaches the other.
  Future<void> _tunnel(HttpRequest request, Uri target) async {
    final offered = <String>[
      for (final value in request.headers['sec-websocket-protocol'] ?? [])
        for (final p in value.split(','))
          if (p.trim().isNotEmpty) p.trim(),
    ];
    final headers = <String, String>{..._headers};
    if (_cookies.isNotEmpty) {
      headers[HttpHeaders.cookieHeader] = [
        for (final e in _cookies.entries) '${e.key}=${e.value}',
      ].join('; ');
    }
    final token = _token();
    if (token != null && token.isNotEmpty) {
      headers[HttpHeaders.authorizationHeader] = 'Bearer $token';
    }
    final WebSocket upstream;
    try {
      upstream = await _connectUpstream(target, offered, headers);
    } on Object catch (error) {
      DebugLogger.warning(
        'port preview socket refused: $error',
        scope: 'daemon/terminals',
      );
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      return;
    }
    final chosen = upstream.protocol;
    final WebSocket page;
    try {
      page = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: chosen != null && offered.contains(chosen)
            ? (_) => chosen
            : null,
      );
    } on Object catch (error) {
      DebugLogger.warning(
        'port preview socket upgrade failed: $error',
        scope: 'daemon/terminals',
      );
      await upstream.close();
      return;
    }
    _sockets
      ..add(page)
      ..add(upstream);
    void ended() {
      _sockets
        ..remove(page)
        ..remove(upstream);
    }

    page.listen(
      upstream.add,
      onDone: () {
        unawaited(_closeSocket(upstream, page.closeCode, page.closeReason));
        ended();
      },
      onError: (Object _) => unawaited(upstream.close()),
      cancelOnError: true,
    );
    upstream.listen(
      page.add,
      onDone: () {
        unawaited(_closeSocket(page, upstream.closeCode, upstream.closeReason));
        ended();
      },
      onError: (Object _) => unawaited(page.close()),
      cancelOnError: true,
    );
  }

  /// Opens the port's side of a WebSocket. By hand rather than with
  /// [WebSocket.connect], which follows a redirect: the credential, or a
  /// sign-in proxy's headers, would go along to wherever it points (the
  /// terminal's own API, on its host). Here anything but the switch to a
  /// WebSocket is refused.
  Future<WebSocket> _connectUpstream(
    Uri target,
    List<String> offered,
    Map<String, String> headers,
  ) async {
    final nonce = base64.encode(
      List<int>.generate(16, (_) => _nonces.nextInt(256)),
    );
    final request = await _client.openUrl('GET', target);
    request.followRedirects = false;
    headers.forEach(request.headers.set);
    request.headers
      ..set(HttpHeaders.connectionHeader, 'Upgrade')
      ..set(HttpHeaders.upgradeHeader, 'websocket')
      ..set('sec-websocket-key', nonce)
      ..set('sec-websocket-version', '13');
    if (offered.isNotEmpty) {
      request.headers.set('sec-websocket-protocol', offered.join(', '));
    }
    final response = await request.close();
    final accept = base64.encode(
      sha1.convert(utf8.encode('$nonce$_webSocketGuid')).bytes,
    );
    if (response.statusCode != HttpStatus.switchingProtocols ||
        response.headers.value('sec-websocket-accept') != accept) {
      await response.drain<void>().catchError((Object _) {});
      throw WebSocketException('the port answered ${response.statusCode}');
    }
    final protocol = response.headers.value('sec-websocket-protocol');
    final socket = await response.detachSocket();
    return WebSocket.fromUpgradedSocket(
      socket,
      protocol: protocol,
      serverSide: false,
    );
  }

  static final Random _nonces = Random.secure();

  /// RFC 6455's key suffix for `Sec-WebSocket-Accept`.
  static const String _webSocketGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

  /// Closes [socket] with [code] when it is one a peer may send, else
  /// plainly (1005 and 1006 only describe a close).
  static Future<void> _closeSocket(
    WebSocket socket,
    int? code,
    String? reason,
  ) async {
    final sendable =
        code != null &&
        (code == WebSocketStatus.normalClosure ||
            code == WebSocketStatus.goingAway ||
            (code >= 3000 && code <= 4999));
    try {
      await (sendable ? socket.close(code, reason) : socket.close());
    } on Object {
      // Already closed.
    }
  }

  static const Set<String> _hopByHop = <String>{
    'connection',
    'keep-alive',
    'proxy-authenticate',
    'proxy-authorization',
    'te',
    'trailer',
    'transfer-encoding',
    'upgrade',
    'content-length',
  };

  Future<void> close() async {
    for (final socket in _sockets.toList()) {
      unawaited(socket.close(WebSocketStatus.goingAway));
    }
    _sockets.clear();
    _client.close(force: true);
    await _server.close(force: true);
  }
}

/// Whether a preview may ask for [uri]'s path.
///
/// The terminal's proxy decodes the path it is given, perhaps more than
/// once, and then resolves `.` and `..`, so `/..%2F..%2Ffiles/read`, or the
/// same with `%25` in front of each escape as many times as it likes, would
/// leave the port for the terminal's own API with the credential. So the
/// path is decoded until it settles (refused if it has not within a few
/// rounds, or holds a malformed escape), split on `/` and `\`, and refused
/// when any part is `.` or `..`.
bool previewPathAllowed(Uri uri) {
  var path = uri.path;
  for (var round = 0; round < 8; round++) {
    final String decoded;
    try {
      decoded = Uri.decodeComponent(path);
    } on Object {
      return false;
    }
    if (decoded == path) {
      return !path
          .split(RegExp(r'[/\\]'))
          .any((part) => part == '.' || part == '..');
    }
    path = decoded;
  }
  return false;
}

/// Where a preview's first visit lands: [to] when it is a path on the
/// port (`/docs?page=2`), else the port's root. Never another host.
String previewLanding(String? to) {
  final path = to?.trim() ?? '';
  if (!path.startsWith('/') || path.startsWith('//') || path.contains('\\')) {
    return '/';
  }
  return path;
}

/// The path to ask the terminal's proxy for, given the [path] the preview
/// was asked for. Open WebUI rewrites a port page's root-relative links to
/// its own proxy path (`/api/v1/terminals/{id}/proxy/{port}/...`, [prefix]),
/// and the page's scripts send requests there too: those reach the preview
/// already prefixed, and lose the prefix here so it is not sent twice.
String previewUpstreamPath(String path, String prefix) {
  if (prefix.isNotEmpty && (path == prefix || path.startsWith('$prefix/'))) {
    final rest = path.substring(prefix.length);
    return rest.isEmpty ? '/' : rest;
  }
  return path;
}

/// A redirect's [location] as the preview serves it: one into the port's
/// proxy ([upstream], [prefix]) becomes a path on the preview, anything
/// else stays as it is.
String previewLocation(String location, Uri upstream, String prefix) {
  final target = upstream.resolve(location);
  final sameOrigin =
      target.scheme == upstream.scheme &&
      target.host == upstream.host &&
      target.port == upstream.port;
  if (!sameOrigin ||
      prefix.isEmpty ||
      !(target.path == prefix || target.path.startsWith('$prefix/'))) {
    return location;
  }
  final rest = target.path.substring(prefix.length);
  return '${rest.isEmpty ? '/' : rest}'
      '${target.hasQuery ? '?${target.query}' : ''}'
      '${target.hasFragment ? '#${target.fragment}' : ''}';
}
