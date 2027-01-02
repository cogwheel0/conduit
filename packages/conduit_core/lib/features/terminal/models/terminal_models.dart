import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'package:conduit_core/features/tether/tether_offers.dart';
import 'package:conduit_core/utils/undisguised_name.dart';
import 'package:conduit_core/utils/utf16_sanitizer.dart';

/// A pending probe, including an offline failure, keeps an existing route
/// or a request to display a file until discovery gives a definite answer.
enum TerminalAvailability { unavailable, pending, available }

TerminalAvailability terminalAvailability({
  required bool hermesOnly,
  required bool hasAccount,
  required int? serverCount,
}) {
  if (hermesOnly || !hasAccount) return TerminalAvailability.unavailable;
  if (serverCount == null) return TerminalAvailability.pending;
  return serverCount > 0
      ? TerminalAvailability.available
      : TerminalAvailability.unavailable;
}

/// Only one current machine may match a returned menu action.
TerminalServerInfo? terminalForAction(
  Iterable<TerminalServerInfo> servers,
  String token,
) => servers.where((server) => server.actionToken == token).singleOrNull;

enum TerminalServerKind { direct, system }

enum TerminalConnectionStatus { disconnected, connecting, connected, error }

/// Console vs file browser within the sidebar Terminal tab (driven from the
/// sidebar app bar).
enum TerminalSidebarPanel { console, files }

class TerminalServerInfo {
  const TerminalServerInfo({
    required this.kind,
    required this.selectionId,
    required this.baseUrl,
    this.systemServerId,
    this.systemRoot = '/api/v1/terminals',
    this.apiKey,
    this.name = '',
    this.raw = const <String, dynamic>{},
    this.selectedEnabled = false,
    this.chatContextAvailable = true,
    this.requiresSavedChatContext = false,
    this.requiresModelContext = false,
    this.modelId,
  });

  final TerminalServerKind kind;
  final String selectionId;
  final Uri baseUrl;
  final String? systemServerId;

  /// Where Open WebUI serves its own terminals: `/api/v1/machines` from
  /// 0.13.5, `/api/v1/terminals` before.
  final String systemRoot;
  final String? apiKey;
  final String name;
  final Map<String, dynamic> raw;
  final bool selectedEnabled;
  final bool chatContextAvailable;
  final bool requiresSavedChatContext;

  /// An Open WebUI 0.13.4 template that makes a machine per model (`scope:
  /// 'model'`): usable only for a model, which every call to it names.
  final bool requiresModelContext;

  /// The model a [requiresModelContext] terminal is used for ([forModel]).
  final String? modelId;

  /// Direct machines use a URL for selection. Keep it out of menu action ids,
  /// but digest it exactly as it is: two entries whose URLs differ only by a
  /// trailing slash are separate selections.
  String get actionToken {
    // 32-bit FNV-1a, a stable cheap digest with no secret in the id.
    var hash = 0x811c9dc5;
    for (final byte in utf8.encode(selectionId)) {
      hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  bool get isDirect => kind == TerminalServerKind.direct;

  /// Whether the account's own live shells can be listed. Open Terminal 0.15.0,
  /// the first with [TerminalServerFeatures.events], lists them by user (one
  /// before 0.12.4 lists everyone's). Only Open WebUI names the user: of a
  /// direct terminal's list, which is everybody's, `BegunShells` says which are
  /// the account's.
  bool listsOwnShells(TerminalServerFeatures features) => features.events;

  bool get isSystem => kind == TerminalServerKind.system;

  /// One of the user's own devices, which the server reaches through Tether.
  bool get isTetherDevice => isSystem && isTetherTerminalId(systemServerId);

  /// This terminal used for [model], the chat's model: only one made per
  /// model keeps it.
  TerminalServerInfo forModel(String? model) {
    if (!requiresModelContext) return this;
    return TerminalServerInfo(
      kind: kind,
      selectionId: selectionId,
      baseUrl: baseUrl,
      systemServerId: systemServerId,
      systemRoot: systemRoot,
      apiKey: apiKey,
      name: name,
      raw: raw,
      selectedEnabled: selectedEnabled,
      chatContextAvailable: chatContextAvailable,
      requiresSavedChatContext: requiresSavedChatContext,
      requiresModelContext: true,
      modelId: terminalModelId(model),
    );
  }

  /// A terminal made per model with no model to use: Open WebUI refuses it
  /// (409 "This terminal requires a model").
  bool get needsModel => requiresModelContext && modelId == null;

  /// Whether [id], as a choice or a chat names a terminal, is this one's.
  bool isNamed(String? id) => selectionId == id || systemServerId == id;

  bool isAvailableForChatScope(String sessionScopeId) {
    if (!chatContextAvailable) return false;
    return !requiresSavedChatContext ||
        isSavedTerminalChatScopeId(sessionScopeId);
  }

  String get displayName {
    final trimmedName = name.trim();
    if (trimmedName.isNotEmpty) {
      return sanitizeUtf16(trimmedName);
    }

    if (isSystem &&
        systemServerId != null &&
        systemServerId!.trim().isNotEmpty) {
      return sanitizeUtf16(systemServerId!.trim());
    }

    final host = baseUrl.host.trim();
    if (host.isNotEmpty) {
      return sanitizeUtf16(host);
    }

    return sanitizeUtf16(selectionId);
  }

  String get subtitle {
    final host = baseUrl.host.trim();
    if (host.isEmpty) {
      return sanitizeUtf16(selectionId);
    }

    final port = baseUrl.hasPort ? ':${baseUrl.port}' : '';
    final path = baseUrl.path == '/' ? '' : baseUrl.path;
    return sanitizeUtf16('$host$port$path');
  }
}

/// What Open WebUI's chat ids start with when no saved chat stands behind
/// them (`utils/chat_id.py`).
const _unsavedChatIdPrefixes = ['local:', 'temporary:', 'channel:'];

/// The model a terminal made per model is used for, as [model] names it:
/// none when it names none.
String? terminalModelId(String? model) {
  final id = model?.trim();
  return id == null || id.isEmpty ? null : id;
}

/// The scope of a terminal used outside any chat, which no chat's browser
/// or session is.
const terminalPageScopeId = 'sidebar-terminal';

bool isSavedTerminalChatScopeId(String value) {
  final id = value.trim();
  return id.isNotEmpty &&
      id != terminalPageScopeId &&
      !_unsavedChatIdPrefixes.any(id.startsWith);
}

/// [value] as Open WebUI's terminal proxy reads it in `X-Session-Id`.
///
/// Open WebUI 0.13.4 takes any id without one of [_unsavedChatIdPrefixes]
/// for a saved chat, and refuses one it cannot find, as it would the
/// `sidebar-terminal` scope of a terminal used outside any chat. Such a scope
/// goes as a `local:` id, which no release reads as a chat.
String terminalProxySessionId(String value) {
  final id = value.trim();
  if (id.isEmpty ||
      isSavedTerminalChatScopeId(id) ||
      _unsavedChatIdPrefixes.any(id.startsWith)) {
    return id;
  }
  return 'local:$id';
}

/// The account's terminals where Open WebUI's own could not be read: only those
/// it connects to itself, which may be none.
final class HalfReadTerminalServers
    extends UnmodifiableListView<TerminalServerInfo> {
  HalfReadTerminalServers(
    super.source,
    this.failure, {
    this.error = 'terminals unread',
  });

  /// Where the other half failed.
  final StackTrace failure;

  /// What it failed with.
  final Object error;
}

class TerminalFileEntry {
  const TerminalFileEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.size,
    this.modifiedAt,
  });

  final String name;
  final String path;
  final bool isDirectory;
  final int? size;
  final DateTime? modifiedAt;

  /// [name] as it is shown ([undisguisedName]).
  String get displayName =>
      undisguisedName(sanitizeUtf16(name.trim().isEmpty ? path : name));
}

class TerminalListeningPort {
  const TerminalListeningPort({required this.port, this.pid, this.process});

  final int port;
  final int? pid;
  final String? process;
}

/// A shell that runs on a terminal server, whether or not a page shows it.
class TerminalLiveShell {
  const TerminalLiveShell({
    required this.id,
    this.startedAt,
    this.program,
    this.chatId,
  });

  final String id;
  final DateTime? startedAt;

  /// What runs in it now, such as `vim`, where the server says (Open
  /// Terminal 0.18.8).
  final String? program;

  /// The session it was made in, as the server names it, where that isn't the
  /// page's that asked; empty for none.
  final String? chatId;
}

/// What a terminal server says it can do, from its `/api/config`.
///
/// A flag the server leaves out is off, so an older server is never sent to
/// an endpoint it does not have. Only [terminal] defaults on: servers that
/// predate the flag all had an interactive terminal.
class TerminalServerFeatures {
  const TerminalServerFeatures({
    this.terminal = true,
    this.events = false,
    this.browser = false,
  });

  /// Whether the server opens interactive terminal sessions.
  final bool terminal;

  /// Whether the server has the `/events` socket that reports file and port
  /// changes as they happen.
  final bool events;

  /// Whether the server opens browser sessions, whose pages load from a
  /// signed link without credentials.
  final bool browser;
}

/// A message from a terminal's `/events` socket.
sealed class TerminalEvent {
  const TerminalEvent();
}

/// The watched directory is being watched (`fs:ready`) or changed
/// (`fs:change`). The server names no files: the listing must be read again.
final class TerminalFilesChanged extends TerminalEvent {
  const TerminalFilesChanged();
}

/// The listening ports changed; [ports] is the whole new list.
final class TerminalPortsChanged extends TerminalEvent {
  const TerminalPortsChanged(this.ports);

  final List<TerminalListeningPort> ports;
}

class TerminalSessionInfo {
  const TerminalSessionInfo({
    required this.serverSelectionId,
    required this.sessionId,
    required this.sessionScopeId,
  });

  final String serverSelectionId;
  final String sessionId;
  final String sessionScopeId;
}

class TerminalConnectionState {
  const TerminalConnectionState({required this.status, this.message});

  const TerminalConnectionState.disconnected({this.message})
    : status = TerminalConnectionStatus.disconnected;

  const TerminalConnectionState.connecting({this.message})
    : status = TerminalConnectionStatus.connecting;

  const TerminalConnectionState.connected({this.message})
    : status = TerminalConnectionStatus.connected;

  const TerminalConnectionState.error({this.message})
    : status = TerminalConnectionStatus.error;

  final TerminalConnectionStatus status;
  final String? message;

  bool get isConnected => status == TerminalConnectionStatus.connected;

  bool get isConnecting => status == TerminalConnectionStatus.connecting;
}

class TerminalFileReadResult {
  const TerminalFileReadResult({
    required this.fileName,
    required this.contentType,
    this.path,
    this.text,
    this.bytes,
  });

  final String fileName;

  /// The file that was read, by its full path, also where a relative one was
  /// asked for: what that names changes with the session's folder. Null when
  /// the folder wasn't known.
  final String? path;
  final String contentType;
  final String? text;
  final Uint8List? bytes;

  bool get isImage => contentType.startsWith('image/');

  bool get isText => text != null;
}

class TerminalDownloadedFile {
  const TerminalDownloadedFile({
    required this.fileName,
    required this.contentType,
    required this.bytes,
  });

  final String fileName;
  final String contentType;
  final Uint8List bytes;
}

/// What is known of a list of the terminal's, for the place shown now.
enum TerminalListState {
  /// Nobody has asked for it.
  unread,
  loading,

  /// It could not be read, so there is no list to show.
  failed,

  /// It was read. A list with something in it stays when reading it again
  /// fails.
  read,
}

/// The terminal's files or ports, with the place and the request they were
/// read for: who clears the list clears what is known of it.
@immutable
final class TerminalList<T> {
  const TerminalList()
    : _place = null,
      _asked = 0,
      _items = null,
      _changedHere = false;
  const TerminalList._(
    this._place,
    this._asked,
    this._items, {
    bool changedHere = false,
  }) : _changedHere = changedHere;

  final Object? _place;
  final int _asked;

  /// Null where they could not be read.
  final List<T>? _items;

  /// Whether [items] are not as they were read: none left is known then, too.
  final bool _changedHere;

  List<T> get items => _items ?? const <Never>[];

  TerminalListState stateFor(Object? place) => place == null || place != _place
      ? TerminalListState.unread
      : _items == null
      ? TerminalListState.failed
      : TerminalListState.read;

  /// This list after request [asked] for [place] brought [items], or null
  /// where it failed: itself where a newer one was answered before.
  TerminalList<T> answered(Object place, int asked, List<T>? items) {
    final again = place == _place;
    if (again && asked < _asked) return this;
    if (items != null) return TerminalList._(place, asked, items);
    final keeps = again && (this.items.isNotEmpty || _changedHere);
    return TerminalList._(
      place,
      asked,
      keeps ? _items : null,
      changedHere: keeps && _changedHere,
    );
  }

  /// This list with [items] in place of its own, for what the user changed.
  TerminalList<T> showing(List<T> items) =>
      TerminalList._(_place, _asked, items, changedHere: true);
}
