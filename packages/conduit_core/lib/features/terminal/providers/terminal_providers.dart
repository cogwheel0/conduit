import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken, DioException;
import 'package:riverpod/misc.dart' show Override, ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'package:conduit_core/network/conduit_user_agent.dart';
import 'package:conduit_core/network/no_redirect_web_socket.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show isAuthenticatedProvider2;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesOnlyModeProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/machine_id.dart'
    show kChatMachineMetadataKey;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/services/server_tls_http_client_factory.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/list_loads.dart';
import 'package:conduit_core/utils/server_version_compat.dart';

import '../models/terminal_agent_model.dart' show terminalAgentTerminalId;
import '../models/terminal_models.dart';
import '../services/terminal_list_standing.dart';
import '../services/terminal_service.dart';
import 'chat_terminals.dart' show isOwnTerminalId;

/// Opens a socket to a terminal at `uri`, an address `service` gave. For
/// Open WebUI's own terminals the handshake goes as that service's other
/// requests do, with its server's sign-in proxy headers and TLS settings.
typedef TerminalChannelConnector = WebSocketChannel Function(
  Uri uri, {
  required TerminalServerKind kind,
  required TerminalService service,
});

final terminalServiceProvider = Provider<TerminalService?>((ref) {
  final api = ref.watch(apiServiceProvider);
  if (api == null) {
    return null;
  }

  return TerminalService(api);
});

final terminalAvailableServersProvider =
    FutureProvider<List<TerminalServerInfo>>(_terminalAvailableServers);

/// Moves on when the server's terminals may have changed while nothing a
/// terminal list watches did, as when one of the user's Tether devices
/// connects or leaves. Every [terminalAvailableServersProvider] watches it,
/// a chat session scope's included, so each is read again.
final terminalsChangedProvider = NotifierProvider<TerminalsChanged, int>(
  TerminalsChanged.new,
);

class TerminalsChanged extends Notifier<int> {
  @override
  int build() => 0;

  void changed() => state++;
}

/// Reads the account's terminals again while they can't be, whoever was told so: as
/// any list that failed, after a while and once the server answers again
/// (`UnansweredReads`). Another value each time they could be read again
/// ([TerminalListStanding.cameBack]), whoever read them.
///
/// A list that failed as a whole is tried again by Riverpod, at the same pace: what
/// that reads is as good here, and the server is asked once: a try that comes after it
/// ends as it did, and one that comes before waits for it a little.
final terminalListReadAgainProvider = FutureProvider<Object?>((ref) async {
  final service = ref.watch(terminalServiceProvider);
  if (service == null) return null;
  final standing = TerminalListStanding.of(service);
  ref.onDispose(standing.changes.listen((_) => ref.invalidateSelf()).cancel);
  if (standing.failure case final failure?) {
    // Read since the last try, or for the first time: that was this one.
    if (!identical(standing.told, failure)) {
      (standing.told = failure).rethrowIt();
    }
    if (!failure.half && standing.underWay == null) {
      await Future<void>.delayed(_listTriesWithin);
      if (!ref.mounted) return null;
    }
    try {
      if (identical(standing.failure, failure)) {
        await (standing.underWay ?? service.getAvailableServers());
      }
      standing.failure?.rethrowIt();
    } finally {
      standing.told = standing.failure;
    }
  }
  return standing.cameBack;
});

/// How far apart two tries of the same pace can be that began with one failure.
const _listTriesWithin = Duration(milliseconds: 250);

/// Whose a list of terminals is: the session's, by its client, and the chat's it was
/// read for. Riverpod keeps the last list while the next is read, and when that
/// fails, whoever it was for.
final _listOwners = Expando<(TerminalService, String)>('terminal-list-owner');

/// The reads of [terminalAvailableServersProvider], one per build. Each chat
/// session scope has its own ([chatSessionScopedTerminalOverrides]).
final _terminalListLoadsProvider = Provider<ListLoads>((ref) => ListLoads());

Future<List<TerminalServerInfo>> _terminalAvailableServers(Ref ref) {
  ref.watch(terminalsChangedProvider);
  final service = ref.watch(terminalServiceProvider);
  final sessionScopeId = ref.watch(terminalSessionScopeIdProvider);
  if (service == null) {
    // No API/service yet (startup, auth/active-server rebuild). There is no
    // real probe to report: stay UNRESOLVED (loading) rather than resolving
    // to an empty list, so consumers fall back to their cached/last-known
    // state (e.g. terminalTabVisibleProvider keeps the cached flag) instead
    // of treating "no service" as "terminal disabled" — which would poison
    // the cache and hide the tab offline for a terminal-enabled server. The
    // future is abandoned (replaced) as soon as the service becomes
    // available and this provider recomputes.
    return Completer<List<TerminalServerInfo>>().future;
  }

  // Only the newest build publishes: Riverpod drops an earlier one's result.
  final load = ref.read(_terminalListLoadsProvider).start();
  return _followTerminalList(
    ref,
    service,
    _probeTerminalServers(ref, service, sessionScopeId, load),
  ).whenComplete(load.finish);
}

/// [read], made once more where it has failed, or half of it, as soon as anyone
/// could read the list. Not while a terminal runs, or is being connected to: its
/// connection would go with the list.
Future<List<TerminalServerInfo>> _followTerminalList(
  Ref ref,
  TerminalService service,
  Future<List<TerminalServerInfo>> read,
) async {
  var failed = false;
  final standing = TerminalListStanding.of(service);
  void readAgain() {
    if (!failed || standing.failure != null) return;
    final terminal = ref.read(terminalConnectionStateProvider);
    if (terminal.isConnected || terminal.isConnecting) return;
    ref.invalidateSelf();
  }

  void hasFailed() {
    failed = true;
    if (!ref.mounted) return;
    ref.listen(terminalConnectionStateProvider, (_, _) => readAgain());
  }

  ref.onDispose(standing.changes.listen((_) => readAgain()).cancel);
  try {
    final servers = await read;
    if (servers is HalfReadTerminalServers) {
      hasFailed();
      // It is no failure to Riverpod, which would try it again.
      if (ref.mounted) ref.listen(terminalListReadAgainProvider, (_, _) {});
    }
    return servers;
  } catch (_) {
    hasFailed();
    rethrow;
  }
}

Future<List<TerminalServerInfo>> _probeTerminalServers(
  Ref ref,
  TerminalService service,
  String sessionScopeId,
  ListLoad load,
) async {
  final listed = await service.getAvailableServers();
  // A terminal made per model is offered while the chat has a model. Which
  // model is the selected terminal's to follow ([_terminalSelectedServer]):
  // a change of model reads nothing here, so no other terminal reconnects.
  final hasModel =
      listed.any((server) => server.requiresModelContext) &&
      ref.watch(selectedModelProvider.select((model) => model != null));
  final offered = listed
      .where(
        (server) =>
            server.isAvailableForChatScope(sessionScopeId) &&
            (!server.requiresModelContext || hasModel),
      )
      .toList(growable: false);
  final servers = listed is HalfReadTerminalServers
      ? HalfReadTerminalServers(offered, listed.failure, error: listed.error)
      : offered;
  _listOwners[servers] = (service, sessionScopeId);
  // Nobody knows whether the other half has any.
  if (servers is HalfReadTerminalServers && servers.isEmpty) return servers;
  // A real probe succeeded for the current API/session: persist whether
  // terminal is enabled so the offline/error fallback reflects the true
  // last-known state. Deferred — can't mutate a provider during build.
  unawaited(
    load.write(() async {
      if (!ref.mounted ||
          !identical(ref.read(terminalServiceProvider), service) ||
          ref.read(terminalSessionScopeIdProvider) != sessionScopeId) {
        return;
      }
      final enabled = servers.isNotEmpty;
      ref.read(terminalFeatureEnabledProvider.notifier).setEnabled(enabled);
      ref
          .read(_terminalScopedAvailabilityProvider.notifier)
          .setEnabled(service, sessionScopeId, enabled);
    }),
  );
  return servers;
}

/// Reads the server's own terminals offered to a saved chat (a host listing
/// models for a chat it does not hold as the active one, as the desktop
/// daemon does, where [terminalAvailableServersProvider] is the sidebar's
/// list and leaves out a terminal that needs a saved chat). Each call is
/// its own read of the server: nothing is kept between reads, so a terminal
/// granted or taken away since shows at the next one, and two lookups at
/// once never share, or cancel, each other's read.
final terminalSystemServersForChatProvider =
    Provider<Future<List<TerminalServerInfo>> Function(String chatId)>((ref) {
      final service = ref.watch(terminalServiceProvider);
      return (chatId) async {
        if (service == null) {
          return Completer<List<TerminalServerInfo>>().future;
        }
        final servers = await service.getSystemTerminalServers();
        return servers
            .where((server) => server.isAvailableForChatScope(chatId))
            .toList(growable: false);
      };
    });

typedef _TerminalAvailabilityScope = ({
  TerminalService? service,
  String sessionScopeId,
});

final _terminalScopedAvailabilityProvider =
    NotifierProvider<
      _TerminalScopedAvailabilityNotifier,
      Map<_TerminalAvailabilityScope, bool>
    >(_TerminalScopedAvailabilityNotifier.new);

class _TerminalScopedAvailabilityNotifier
    extends Notifier<Map<_TerminalAvailabilityScope, bool>> {
  @override
  Map<_TerminalAvailabilityScope, bool> build() {
    final service = ref.watch(terminalServiceProvider);
    final cached = ref.read(terminalFeatureEnabledProvider);
    final sessionScopeId = ref.read(terminalSessionScopeIdProvider);
    return {(service: service, sessionScopeId: sessionScopeId): cached};
  }

  void setEnabled(
    TerminalService service,
    String sessionScopeId,
    bool enabled,
  ) {
    state = {
      ...state,
      (service: service, sessionScopeId: sessionScopeId): enabled,
    };
  }
}

final terminalRouteAvailabilityProvider = Provider<TerminalAvailability>((ref) {
  final servers = ref.watch(terminalAvailableServersProvider);
  return terminalAvailability(
    hermesOnly: ref.watch(hermesOnlyModeProvider),
    hasAccount: ref.watch(openWebUiAccountAvailableProvider),
    serverCount:
        servers.isLoading || servers.hasError || _isUnknown(servers.value)
        ? null
        : servers.value?.length,
  );
});

/// Whether the Terminal tab should be visible. When the server list resolves,
/// use it live (terminal is enabled iff at least one server exists); while it is
/// loading or errored (e.g. offline), fall back to the cached last-known value
/// (written by [terminalAvailableServersProvider] after a real probe) instead of
/// optimistically showing the tab — so a server with terminal disabled doesn't
/// surface the tab offline (matching notes/channels).
final terminalTabVisibleProvider = Provider<bool>((ref) {
  final service = ref.watch(terminalServiceProvider);
  final sessionScopeId = ref.watch(terminalSessionScopeIdProvider);
  final cached = ref.watch(
    _terminalScopedAvailabilityProvider,
  )[(service: service, sessionScopeId: sessionScopeId)];
  final serversAsync = ref.watch(terminalAvailableServersProvider);
  return serversAsync.maybeWhen(
    data: (servers) =>
        _isUnknown(servers) ? cached ?? false : servers.isNotEmpty,
    orElse: () => cached ?? false,
  );
});

/// Whether [servers] is empty only because half of it could not be read.
bool _isUnknown(List<TerminalServerInfo>? servers) =>
    servers is HalfReadTerminalServers && servers.isEmpty;

/// Where [servers] could not be read, or not the server's own; null where they
/// were, and before.
StackTrace? _failureOf(AsyncValue<List<TerminalServerInfo>> servers) =>
    switch (servers.asData?.value) {
      HalfReadTerminalServers(:final failure) => failure,
      _ => servers.stackTrace,
    };

/// The failure of [terminalAvailableServersProvider], or of half of it, that
/// Retry was asked for, by its stack trace. It stands beside the new try until that has ended.
final terminalServersRetriedProvider =
    NotifierProvider<TerminalServersRetried, StackTrace?>(
      TerminalServersRetried.new,
    );

class TerminalServersRetried extends Notifier<StackTrace?> {
  @override
  StackTrace? build() => null;

  void set(StackTrace? failure) => state = failure;
}

/// How the reading of [servers] stands, all of them: half a list counts as one
/// that failed. [retried] is [terminalServersRetriedProvider]'s.
TerminalListState terminalServerListState(
  AsyncValue<List<TerminalServerInfo>> servers,
  StackTrace? retried,
) {
  final asked = retried != null && identical(_failureOf(servers), retried);
  // Tried again by itself for a while, which nobody should have to wait for,
  // unless they asked for it.
  if (servers.isLoading && asked) return TerminalListState.loading;
  if (servers.asData == null) {
    // Given up as the session settled, a read says nothing of the list yet.
    final error = servers.error;
    final givenUp = error is DioException && CancelToken.isCancel(error);
    return servers.isLoading && (!servers.retrying || givenUp)
        ? TerminalListState.loading
        : TerminalListState.failed;
  }
  return servers.value is HalfReadTerminalServers
      ? TerminalListState.failed
      : TerminalListState.read;
}

/// Whether it is known which terminal is [selected], out of [servers]. Only
/// where it is does no terminal mean that none is: the selected one may be in
/// the half that could not be read.
TerminalListState terminalServersState(
  AsyncValue<List<TerminalServerInfo>> servers,
  AsyncValue<TerminalServerInfo?> selected,
  StackTrace? retried,
) {
  final list = terminalServerListState(servers, retried);
  if (servers.asData == null) return list;
  if (selected.asData == null) return TerminalListState.loading;
  return selected.value == null ? list : TerminalListState.read;
}

/// What a sheet offers to choose a terminal from, and how reading the list
/// stands: loading or failed beside the terminals there are, or in place of
/// them.
({List<TerminalServerInfo> servers, TerminalListState list}) terminalChoices(
  AsyncValue<List<TerminalServerInfo>> servers,
  AsyncValue<TerminalServerInfo?> selected,
  StackTrace? retried,
) {
  final known = servers.asData?.value ?? const <TerminalServerInfo>[];
  return (
    servers: known,
    list: known.isEmpty
        ? terminalServersState(servers, selected, retried)
        : terminalServerListState(servers, retried),
  );
}

final terminalSelectedServerProvider = FutureProvider<TerminalServerInfo?>(
  _terminalSelectedServer,
);

Future<TerminalServerInfo?> _terminalSelectedServer(Ref ref) async {
  final servers = await ref.watch(terminalAvailableServersProvider.future);
  final selectedTerminalId = ref.watch(selectedTerminalIdProvider);
  final server = pickedTerminalServer(
    servers,
    selectedTerminalId,
    letGo: ref.watch(terminalPicksProvider),
  );
  if (server == null || !server.requiresModelContext) return server;
  // The chat's model's own machine: only this terminal follows a change of
  // model.
  return server.forModel(
    ref.watch(selectedModelProvider.select((model) => model?.id)),
  );
}

final terminalSessionScopeIdProvider = Provider<String>(
  _terminalSessionScopeId,
);

/// This library's share of a chat session scope (`ChatSessionScope` in the
/// chat library): the terminal session a chat uses is its own, keyed by the
/// scope's conversation, and so are the terminals the server offers that
/// chat (a saved chat may use some a new one may not) and the server its
/// selected terminal names.
List<Override> chatSessionScopedTerminalOverrides() => <Override>[
  terminalSessionScopeIdProvider.overrideWith(_terminalSessionScopeId),
  _terminalListLoadsProvider.overrideWith((ref) => ListLoads()),
  terminalAvailableServersProvider.overrideWith(_terminalAvailableServers),
  chatOwnTerminalProvider.overrideWith(_chatOwnTerminal),
  terminalSelectedServerProvider.overrideWith(_terminalSelectedServer),
  // A file a chat's terminal tool asked to show belongs to that chat.
  terminalDisplayFileProvider.overrideWith(TerminalDisplayFileNotifier.new),
  chatFolderMachineProvider.overrideWith(ChatFolderMachine.new),
];

/// The machine a chat's folder sets for it (Open WebUI 0.13.5).
final class FolderMachine {
  const FolderMachine({
    required this.machineId,
    required this.selectionId,
    required this.name,
    required this.fixed,
  });

  /// The server's id for the machine.
  final String machineId;

  /// The account's terminal for it. Null when the account cannot use it: the
  /// server then runs the folder's chats on no machine.
  final String? selectionId;

  /// The machine's listed name, else its id.
  final String name;

  /// Whether the server holds every chat in the folder to it. A machine made
  /// per chat or per model (a template's `scope`) is only suggested.
  final bool fixed;

  @override
  bool operator ==(Object other) =>
      other is FolderMachine &&
      other.machineId == machineId &&
      other.selectionId == selectionId &&
      other.name == name &&
      other.fixed == fixed;

  @override
  int get hashCode => Object.hash(machineId, selectionId, name, fixed);
}

/// [folder]'s machine, judged against the account's [servers] (null while
/// they are unknown, when the folder's machine is taken as usable).
FolderMachine? folderMachineFor(
  Folder? folder,
  List<TerminalServerInfo>? servers,
) {
  final machineId = folder?.machineId;
  if (machineId == null) return null;
  // It is one of the server's own.
  if (servers is HalfReadTerminalServers) servers = null;
  final server = servers
      ?.where((s) => s.isSystem && s.systemServerId?.trim() == machineId)
      .firstOrNull;
  // A template's scope says whether the folder fixes it. The list leaves
  // out templates a chat cannot use yet (one per saved chat in a new one,
  // one per model before a model is chosen), so an unlisted template's
  // scope is unknown: it fixes nothing rather than locking the chat to none.
  final template = machineId.startsWith('template:');
  final scope = server?.raw['scope'];
  return FolderMachine(
    machineId: machineId,
    selectionId: servers == null ? machineId : server?.selectionId,
    name: server?.displayName ?? machineId,
    fixed: !template || (server != null && scope != 'chat' && scope != 'model'),
  );
}

/// The one machine a chat's turns run on, so that no terminal can be chosen in it:
/// its coding agent's own, or the one its folder fixes.
final class ChatMachine {
  const ChatMachine({
    required this.selectionId,
    required this.name,
    required this.ofAgent,
  });

  /// The account's terminal for it. Null when the account cannot use it.
  final String? selectionId;

  /// The machine's listed name, else its id.
  final String name;

  /// Whether it is the agent's, which the chat's folder does not change.
  final bool ofAgent;

  /// Where the machine is missing, every row says why none can be chosen.
  bool explainsLockOn(TerminalServerInfo server) =>
      selectionId == null || selectionId == server.selectionId;

  @override
  bool operator ==(Object other) =>
      other is ChatMachine &&
      other.selectionId == selectionId &&
      other.name == name &&
      other.ofAgent == ofAgent;

  @override
  int get hashCode => Object.hash(selectionId, name, ofAgent);
}

/// The machine a chat on [model] in a folder with [folder]'s is held to, judged
/// against the account's [servers] (null while they are unknown); null where a
/// terminal can be chosen.
///
/// In a new chat ([saved] is false) an agent that was picked holds it to nothing
/// yet: another terminal chosen there has its own agents.
ChatMachine? chatMachineFor({
  required Model? model,
  required bool saved,
  required FolderMachine? folder,
  required List<TerminalServerInfo>? servers,
}) {
  final fixed = folder?.fixed ?? false;
  final agent = terminalAgentTerminalId(model);
  if (agent != null && (saved || fixed)) {
    if (servers is HalfReadTerminalServers) servers = null;
    final server = servers
        ?.where((s) => s.isSystem && s.selectionId == agent)
        .firstOrNull;
    return ChatMachine(
      selectionId: servers == null ? agent : server?.selectionId,
      name: server?.displayName ?? agent,
      ofAgent: true,
    );
  }
  if (folder == null || !fixed) return null;
  return ChatMachine(
    selectionId: folder.selectionId,
    name: folder.name,
    ofAgent: false,
  );
}

/// [chatMachineFor] the open chat, or the new one.
final chatMachineProvider = Provider<ChatMachine?>(
  (ref) => chatMachineFor(
    model: ref.watch(selectedModelProvider),
    saved: isSavedTerminalChatScopeId(
      ref.watch(terminalSessionScopeIdProvider),
    ),
    folder: ref.watch(chatFolderMachineProvider),
    servers: ref.watch(terminalAvailableServersProvider).asData?.value,
  ),
);

/// The terminals picked by hand in saved chats (null: none), by the chat's id, where a
/// host shows several chats at once. Each is that chat's alone, until the account's
/// session ends.
final chatTerminalPicksProvider =
    NotifierProvider<ChatTerminalPicks, Map<String, String?>>(
      ChatTerminalPicks.new,
    );

class ChatTerminalPicks extends Notifier<Map<String, String?>> {
  int _presses = 0;

  /// The picks on their way in each chat, oldest first.
  final _out = <String, Map<int, String?>>{};

  /// The newest one that was taken in each.
  var _taken = <String, ({int press, String? id})>{};

  @override
  Map<String, String?> build() {
    ref.watch(openWebUiAuthSessionEpochProvider);
    _out.clear();
    _taken = {};
    return const {};
  }

  /// At once: a message sent right after goes with it. What this returns is told
  /// whether it was taken: a refused one gives way to the last that was, or still
  /// can be.
  void Function({required bool taken}) pick(String chatId, String? terminalId) {
    final press = ++_presses;
    (_out[chatId] ??= {})[press] = terminalId;
    final session = _taken;
    state = {...state, chatId: terminalId};
    return ({required taken}) {
      if (!ref.mounted || !identical(session, _taken)) return;
      if (taken && press > (_taken[chatId]?.press ?? 0)) {
        _taken[chatId] = (press: press, id: terminalId);
      }
      final out = _out[chatId]?..remove(press);
      if (out != null && out.isEmpty) _out.remove(chatId);
      final now = _taken[chatId];
      final next = out?.entries.lastOrNull;
      state = {
        for (final MapEntry(:key, :value) in state.entries)
          if (key != chatId) key: value,
        if (next != null && next.key > (now?.press ?? 0))
          chatId: next.value
        else if (now != null)
          chatId: now.id,
      };
    };
  }
}

/// Whether the server keeps a terminal with each saved chat (Open WebUI 0.13.4 and
/// later), so that one picked there is that chat's alone.
final chatsHaveTheirOwnTerminalProvider = Provider<bool>((ref) {
  if (!ref.watch(isAuthenticatedProvider2)) return false;
  final api = ref.watch(apiServiceProvider);
  // Also while it is read again.
  final config = ref.watch(backendConfigProvider).value;
  return api != null &&
      config != null &&
      config.serverId == api.serverConfig.id &&
      ServerVersionCompat.knownAtLeast(
            config.version,
            ServerVersionCompat.chatTerminalVersion,
          ) ==
          true;
});

/// The terminal that [chat] itself was put on: the one of [picks] made in it, else the
/// one its server keeps with it. Its `id` is null for none. Null where neither says
/// anything.
({String? id})? terminalSaidBy(Map<String, String?> picks, Conversation? chat) {
  if (chat == null) return null;
  if (picks.containsKey(chat.id)) return (id: picks[chat.id]);
  return switch (chat.metadata[kChatMachineMetadataKey]) {
    // One of the account's own: a server that keeps a chat's takes none of those.
    final String own when own.isEmpty || isOwnTerminalId(own) => (id: null),
    final String own => (id: own),
    _ => null,
  };
}

/// [terminalSaidBy] the open chat, as the web page opens it. Its `id` is null, too,
/// where the account can't use that terminal, or nobody knows yet whether it can: no
/// other takes its place.
final chatOwnTerminalProvider = Provider<({String? id})?>(_chatOwnTerminal);

({String? id})? _chatOwnTerminal(Ref ref) => chatOwnTerminal(ref.watch);

/// [chatOwnTerminalProvider]'s answer as it is now.
({String? id})? chatOwnTerminal(
  T Function<T>(ProviderListenable<T> provider) read,
) {
  final picks = read(chatTerminalPicksProvider);
  final (own, picked) = read(
    activeConversationProvider.select(
      (chat) => (terminalSaidBy(picks, chat), picks.containsKey(chat?.id)),
    ),
  );
  final id = own?.id;
  // No list is read for a chat without one.
  if (id == null) return own;
  final servers = read(terminalAvailableServersProvider).value;
  final owner = (
    read(terminalServiceProvider),
    read(terminalSessionScopeIdProvider),
  );
  final isOurs = servers != null && _listOwners[servers] == owner;
  return terminalAsListed(id, isOurs ? servers : null, picked: picked);
}

/// Terminal [id], which a chat is on, as [servers] have it: none where it is not among
/// them. Null or half of them can't say that, and take nothing back that was [picked]
/// here: that one was on a list. Of any other nobody knows yet whether the account can
/// use it.
({String? id}) terminalAsListed(
  String id,
  List<TerminalServerInfo>? servers, {
  required bool picked,
}) {
  final listed = servers?.where((server) => server.isNamed(id)).firstOrNull;
  final unread = servers == null || servers is HalfReadTerminalServers;
  return (id: listed?.selectionId ?? (picked && unread ? id : null));
}

/// The machine the open chat's folder, or the folder a new chat is started
/// in, sets for it. The server's folder list carries no folder settings, so
/// the folder is read again when a chat in it opens.
final chatFolderMachineProvider =
    NotifierProvider<ChatFolderMachine, FolderMachine?>(ChatFolderMachine.new);

class ChatFolderMachine extends Notifier<FolderMachine?> {
  /// The chat (or new chat) and folder whose settings were last asked for.
  String? _asked;

  @override
  FolderMachine? build() {
    final (chatId, chatFolder) = ref.watch(
      activeConversationProvider.select((c) => (c?.id, c?.folderId)),
    );
    final folderId = chatId != null
        ? chatFolder
        : ref.watch(pendingFolderIdProvider);
    if (folderId == null || folderId.isEmpty) {
      _asked = null;
      return null;
    }
    final folder = ref
        .watch(foldersProvider)
        .asData
        ?.value
        .where((f) => f.id == folderId)
        .firstOrNull;
    // Read whenever a chat in the folder opens, as the web does, once the
    // folder is stored here (one still syncing has no row yet). A read that
    // brought no settings is tried again at the next change.
    final key = '${chatId ?? ''}\u0000$folderId';
    if (folder != null && _asked != key) {
      _asked = key;
      Future.microtask(() => _readFromServer(folderId, key));
    }
    return folderMachineFor(
      folder,
      ref.watch(terminalAvailableServersProvider).asData?.value,
    );
  }

  Future<void> _readFromServer(String folderId, String key) async {
    if (!ref.mounted) return;
    try {
      final folders = ref.read(foldersProvider.notifier);
      final owner = folders.captureProjectOwner();
      if (owner == null) {
        if (_asked == key) _asked = null;
        return;
      }
      // Offline or refused, it answers with the cached folder.
      final read = await folders.refreshProjectData(owner, folderId);
      if (read?.data == null && _asked == key) _asked = null;
    } catch (error) {
      if (_asked == key) _asked = null;
      // Offline or refused: the folder's cached settings stand.
      DebugLogger.log(
        'folder-read-failed',
        scope: 'terminal/folder-machine',
        data: {'error': error.runtimeType.toString()},
      );
    }
  }
}

String _terminalSessionScopeId(Ref ref) {
  final activeConversation = ref.watch(activeConversationProvider);
  final conversationId = activeConversation?.id.trim();
  if (conversationId != null && conversationId.isNotEmpty) {
    return conversationId;
  }

  return terminalPageScopeId;
}

final terminalCurrentPathProvider =
    NotifierProvider<TerminalCurrentPathNotifier, String>(
      TerminalCurrentPathNotifier.new,
    );

final terminalEntriesProvider =
    NotifierProvider<TerminalEntriesNotifier, TerminalList<TerminalFileEntry>>(
      TerminalEntriesNotifier.new,
    );

final terminalListeningPortsProvider =
    NotifierProvider<
      TerminalListeningPortsNotifier,
      TerminalList<TerminalListeningPort>
    >(TerminalListeningPortsNotifier.new);

final terminalConnectionStateProvider =
    NotifierProvider<TerminalConnectionStateNotifier, TerminalConnectionState>(
      TerminalConnectionStateNotifier.new,
    );

final terminalActiveSessionProvider =
    NotifierProvider<TerminalActiveSessionNotifier, TerminalSessionInfo?>(
      TerminalActiveSessionNotifier.new,
    );

final terminalBrowserRefreshTokenProvider =
    NotifierProvider<TerminalBrowserRefreshTokenNotifier, int>(
      TerminalBrowserRefreshTokenNotifier.new,
    );

final terminalChannelConnectorProvider = Provider<TerminalChannelConnector>((
  ref,
) {
  // One client per handshake, which ends with it: none is shared, so none
  // is replaced under a socket still opening.
  final opening = <HttpClient>{};
  ref.onDispose(() {
    for (final client in opening) {
      client.close(force: true);
    }
  });

  return (uri, {required kind, required service}) {
    final direct = kind == TerminalServerKind.direct;
    final client = direct
        ? HttpClient()
        : (ServerTlsHttpClientFactory.createHttpClient(service.api.serverConfig)
            ..userAgent = ConduitUserAgent.value);
    opening.add(client);
    // Never follows a redirect, which would take the headers, and the
    // credential in the socket's first frame, to another host.
    final channel = connectNoRedirectWebSocket(
      uri,
      direct ? const {} : service.systemSocketHeaders,
      httpClient: client,
      connectTimeout: const Duration(seconds: 30),
      // The terminal and its watchers keep their sockets alive themselves.
      pingInterval: null,
    );
    void opened([Object? _]) => opening.remove(client);
    channel.ready.then(opened, onError: opened);
    return channel;
  };
});

final terminalAutoConnectProvider = Provider<bool>((ref) => true);

final terminalSelectionControllerProvider =
    Provider<TerminalSelectionController>(TerminalSelectionController.new);

/// The terminal picks of the account in use, and whether none was picked while the
/// account's settings, as they were read, can still name a direct one.
final terminalPicksProvider = NotifierProvider<TerminalPicks, bool>(
  TerminalPicks.new,
);

/// The terminal in force, of [servers]: [selectedId]'s, else the one the account's
/// settings name, unless that is [letGo] of ([terminalPicksProvider]).
TerminalServerInfo? pickedTerminalServer(
  List<TerminalServerInfo> servers,
  String? selectedId, {
  required bool letGo,
}) => selectedId == null && letGo
    ? null
    : resolveSelectedTerminalServerForTest(servers, selectedId);

/// Picks a terminal: shown at once, then marked in the account's settings, where the
/// web page reads the choice of a direct one.
///
/// While a pick is out, the last one counts. Once none is, it is what the server took
/// last: a refused pick is taken back, and the terminals are read anew if any pick was
/// taken since. All of it ends with the account, as [selectedTerminalIdProvider] does.
class TerminalPicks extends Notifier<bool> {
  var _picks = _AccountPicks();

  @override
  bool build() {
    // At once as the account changes, not only as the picks are read again.
    ref.onDispose(() => _picks = _AccountPicks());
    return false;
  }

  /// The direct terminal, or none, that the server was last told to mark. Null where
  /// it was told nothing: the settings say.
  ({String? id})? get marked => _picks.marked;

  /// Has [show] show [picked], or none, then saves what [find] has for it. Refused,
  /// or not found, it shows what the server took last, and this throws: unless
  /// something else was picked since, or another chat was opened, which has a
  /// terminal of its own.
  Future<void> pick(
    String? picked, {
    required void Function(String? selectionId) show,
    required FutureOr<TerminalServerInfo?> Function() find,
  }) async {
    final picks = _picks;
    final service = ref.read(terminalServiceProvider);
    Object chat() => ref.read(chatPicksSessionProvider.notifier).conversation;
    final conversation = chat();
    if (picks.out == 0 || !identical(conversation, picks.conversation)) {
      picks
        ..conversation = conversation
        ..taken = ref.read(selectedTerminalIdProvider)
        ..standing = ref.read(terminalChoiceProvider).standing;
    }
    final before = picks.last;
    final answered = Completer<void>();
    picks
      ..last = answered.future
      ..out += 1;
    state = picked == null;
    show(picked);
    bool current() => ref.mounted && identical(picks, _picks);
    try {
      await before;
      final server = await find();
      // Never saved for the next account.
      if (!current()) return;
      final direct = server != null && server.isDirect
          ? server.selectionId
          : null;
      await service?.updateDirectTerminalSelection(direct);
      picks
        ..marked = (id: direct)
        ..unread = true;
      if (identical(conversation, picks.conversation)) {
        picks
          ..taken = picked
          ..standing = null;
      }
    } catch (_) {
      if (current() &&
          picks.out == 1 &&
          identical(conversation, chat()) &&
          ref.read(selectedTerminalIdProvider) == picked) {
        show(picks.taken);
        if (picks.standing case final standing?) {
          ref.read(terminalChoiceProvider).back(standing);
        }
      }
      rethrow;
    } finally {
      picks.out -= 1;
      answered.complete();
      if (current() && picks.out == 0) {
        if (picks.unread) {
          picks.unread = false;
          ref.invalidate(terminalAvailableServersProvider);
        }
        state = false;
      }
    }
  }
}

/// The picks of one account.
final class _AccountPicks {
  /// How many the server has not answered yet: they are saved in order.
  int out = 0;

  /// Done once the last of them was answered.
  Future<void> last = Future.value();

  /// What was picked in [conversation] as the server last answered.
  String? taken;
  Object? conversation;

  /// Whose [taken] was there before any pick; null where it is one.
  TerminalStanding? standing;

  ({String? id})? marked;

  /// Whether one was taken since the terminals were read for it.
  bool unread = false;
}

class TerminalSelectionController {
  TerminalSelectionController(this.ref);

  final Ref ref;

  /// Picks [server], or none, as [TerminalPicks.pick] does.
  Future<void> select(TerminalServerInfo? server) async {
    // The chat's turns run on no other.
    bool refused() {
      final held = ref.read(chatMachineProvider);
      return held != null && server?.selectionId != held.selectionId;
    }

    if (refused()) return;
    await ref
        .read(terminalPicksProvider.notifier)
        .pick(server?.selectionId, show: _show, find: () => server);
  }

  void _show(String? selectionId) {
    ref.read(selectedTerminalIdProvider.notifier).set(selectionId);
    _resetTerminalState();
  }

  Future<void> toggle(TerminalServerInfo server) async {
    final selectedTerminalId = ref.read(selectedTerminalIdProvider);
    if (selectedTerminalId == server.selectionId) {
      await select(null);
      return;
    }

    await select(server);
  }

  void refreshAvailableServers() {
    ref.invalidate(terminalAvailableServersProvider);
    ref.invalidate(terminalSelectedServerProvider);
  }

  /// Retry, for a list that could not be read. One read since stays: reading
  /// it again would take a running terminal's connection.
  void retryAvailableServers() {
    final servers = ref.read(terminalAvailableServersProvider);
    final retried = ref.read(terminalServersRetriedProvider);
    if (terminalServerListState(servers, retried) != TerminalListState.failed) {
      return;
    }
    ref.read(terminalServersRetriedProvider.notifier).set(_failureOf(servers));
    refreshAvailableServers();
  }

  void requestTerminalRefresh() {
    ref.read(terminalBrowserRefreshTokenProvider.notifier).increment();
  }

  void _resetTerminalState() {
    ref.read(terminalCurrentPathProvider.notifier).set('/');
    ref.read(terminalEntriesProvider.notifier).set(const TerminalList());
    ref.read(terminalListeningPortsProvider.notifier).set(const TerminalList());
    ref.read(terminalActiveSessionProvider.notifier).clear();
    ref
        .read(terminalConnectionStateProvider.notifier)
        .set(const TerminalConnectionState.disconnected());
    requestTerminalRefresh();
  }
}

class TerminalCurrentPathNotifier extends Notifier<String> {
  @override
  String build() => '/';

  /// Whether the user or a chat went to the directory. Otherwise it is only
  /// where the terminal began.
  bool chosen = false;

  void set(String path, {bool chosen = false}) {
    this.chosen = chosen;
    state = path;
  }
}

class TerminalEntriesNotifier
    extends Notifier<TerminalList<TerminalFileEntry>> {
  @override
  TerminalList<TerminalFileEntry> build() => const TerminalList();

  void set(TerminalList<TerminalFileEntry> entries) => state = entries;
}

class TerminalListeningPortsNotifier
    extends Notifier<TerminalList<TerminalListeningPort>> {
  @override
  TerminalList<TerminalListeningPort> build() => const TerminalList();

  void set(TerminalList<TerminalListeningPort> ports) => state = ports;
}

class TerminalConnectionStateNotifier
    extends Notifier<TerminalConnectionState> {
  @override
  TerminalConnectionState build() =>
      const TerminalConnectionState.disconnected();

  void set(TerminalConnectionState value) => state = value;
}

class TerminalActiveSessionNotifier extends Notifier<TerminalSessionInfo?> {
  @override
  TerminalSessionInfo? build() => null;

  void set(TerminalSessionInfo? session) => state = session;

  void clear() => state = null;
}

class TerminalBrowserRefreshTokenNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void increment() => state++;
}

class TerminalSidebarPanelNotifier extends Notifier<TerminalSidebarPanel> {
  @override
  TerminalSidebarPanel build() => TerminalSidebarPanel.console;

  void setPanel(TerminalSidebarPanel panel) => state = panel;
}

final terminalSidebarPanelProvider =
    NotifierProvider<TerminalSidebarPanelNotifier, TerminalSidebarPanel>(
      TerminalSidebarPanelNotifier.new,
    );

final class TerminalFileRequest {
  const TerminalFileRequest(this.path, {this.page, this.modelId});

  final String path;
  final int? page;

  /// The model its answer was asked of, whose machine it is on. Null when
  /// it is not known, never an empty name.
  final String? modelId;
}

class TerminalDisplayFileNotifier extends Notifier<TerminalFileRequest?> {
  @override
  TerminalFileRequest? build() {
    ref.watch(terminalSessionScopeIdProvider);
    ref.watch(terminalServiceProvider);
    return null;
  }

  void show(String path, {int? page, String? modelId}) {
    state = TerminalFileRequest(
      path,
      page: page != null && page > 0 ? page : null,
      modelId: (modelId ?? '').trim().isEmpty ? null : modelId,
    );
  }

  void handleEvent(
    String type,
    Map<String, dynamic> data, {
    String? modelId,
  }) {
    // As the machine names it: a space at either end is part of the name.
    final named = data['path'];
    final path = named is String && named.trim().isNotEmpty ? named : '';
    if (type == 'terminal:display_file') {
      if (path.isEmpty) return;
      final rawPage = data['page'];
      final page = rawPage is int ? rawPage : int.tryParse('$rawPage');
      show(path, page: page, modelId: modelId);
    } else if (type == 'terminal:write_file' ||
        type == 'terminal:replace_file_content' ||
        type == 'terminal:run_command') {
      if (type != 'terminal:run_command' && path.isEmpty) return;
      ref
          .read(terminalCurrentPathProvider.notifier)
          .set(
            type == 'terminal:run_command' ? '/' : parentTerminalPath(path),
            chosen: type != 'terminal:run_command',
          );
      ref.read(terminalBrowserRefreshTokenProvider.notifier).increment();
    }
  }

  void clear() => state = null;
}

final terminalDisplayFileProvider =
    NotifierProvider<TerminalDisplayFileNotifier, TerminalFileRequest?>(
      TerminalDisplayFileNotifier.new,
    );
