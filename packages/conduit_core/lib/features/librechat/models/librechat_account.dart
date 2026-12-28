import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';

/// One LibreChat user on one server, saved on this device.
///
/// The session (token and cookies) is kept apart, per account, in secure
/// storage; this is what the Accounts page shows and switches between, and
/// it outlives a session that ended.
@immutable
final class LibreChatAccount {
  const LibreChatAccount({
    required this.id,
    required this.server,
    required this.userId,
    this.serverTitle,
    this.name,
    this.username,
    this.email,
    this.avatar,
    this.role,
    this.lastUsedAt,
    String? sessionId,
  }) : sessionId = sessionId ?? id;

  /// Builds the account [user] signed in as on [server].
  factory LibreChatAccount.forUser(
    LibreChatServer server,
    LibreChatUser user, {
    String? id,
    String? serverTitle,
    DateTime? lastUsedAt,
  }) => LibreChatAccount(
    id: id ?? idFor(server.baseUrl, user.id),
    server: server,
    userId: user.id,
    serverTitle: serverTitle,
    name: user.name,
    username: user.username,
    email: user.email,
    avatar: user.avatar,
    role: user.role,
    lastUsedAt: lastUsedAt,
  );

  /// `librechat:` and a digest of the server and user, so the same user on
  /// the same server is one account however often they sign in, and the id
  /// says nothing about either.
  ///
  /// The prefix keeps LibreChat ids apart from Open WebUI account ids in the
  /// stores both use (summaries, account-scoped preferences).
  static String idFor(String baseUrl, String userId) {
    final digest = sha256.convert(utf8.encode('$baseUrl\u0000$userId'));
    return '$idPrefix${digest.toString().substring(0, 32)}';
  }

  static const String idPrefix = 'librechat:';

  /// Whether [id] names a LibreChat account.
  static bool isLibreChatAccountId(String? id) =>
      id != null && id.startsWith(idPrefix);

  final String id;

  /// What its session is stored by: [id], until the account moves to another
  /// address. A session is only good at the address it was given at, so this
  /// changes with [server], in the one write that moves the account.
  final String sessionId;

  /// The other name this account's session can be stored by. What is there is
  /// from a move that was not finished, and nobody's.
  String get otherSessionId => sessionId == id ? _movedSessionId(id) : id;

  static String _movedSessionId(String id) => '$id:moved';

  /// Every name the session of account [id] can be stored by.
  static List<String> sessionIdsOf(String id) => [id, _movedSessionId(id)];

  final LibreChatServer server;
  final String userId;

  /// The server's name for itself (its `appTitle`), when it has one.
  final String? serverTitle;

  final String? name;
  final String? username;
  final String? email;
  final String? avatar;
  final String? role;
  final DateTime? lastUsedAt;

  /// What to call the account.
  String get displayName =>
      [name, username, email].firstWhere(
        (value) => value != null && value.trim().isNotEmpty,
        orElse: () => null,
      ) ??
      userId;

  /// The server's host, for a subtitle.
  String get host => Uri.parse(server.baseUrl).host;

  LibreChatAccount copyWith({
    LibreChatServer? server,
    String? serverTitle,
    String? name,
    String? username,
    String? email,
    String? avatar,
    String? role,
    DateTime? lastUsedAt,
  }) => LibreChatAccount(
    id: id,
    sessionId: sessionId,
    server: server ?? this.server,
    userId: userId,
    serverTitle: serverTitle ?? this.serverTitle,
    name: name ?? this.name,
    username: username ?? this.username,
    email: email ?? this.email,
    avatar: avatar ?? this.avatar,
    role: role ?? this.role,
    lastUsedAt: lastUsedAt ?? this.lastUsedAt,
  );

  /// This account at [address], where its session is stored by
  /// [otherSessionId].
  LibreChatAccount movedTo(String address) => LibreChatAccount(
    id: id,
    sessionId: otherSessionId,
    server: server.at(address),
    userId: userId,
    serverTitle: serverTitle,
    name: name,
    username: username,
    email: email,
    avatar: avatar,
    role: role,
    lastUsedAt: lastUsedAt,
  );

  /// This account with the profile [user] now has. The server sends the
  /// whole profile, so a field it no longer has is cleared here too.
  LibreChatAccount withUser(LibreChatUser user) => LibreChatAccount(
    id: id,
    sessionId: sessionId,
    server: server,
    userId: userId,
    serverTitle: serverTitle,
    name: user.name,
    username: user.username,
    email: user.email,
    avatar: user.avatar,
    role: user.role,
    lastUsedAt: lastUsedAt,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    if (sessionId != id) 'sessionId': sessionId,
    'server': server.toJson(),
    'userId': userId,
    'serverTitle': ?serverTitle,
    'name': ?name,
    'username': ?username,
    'email': ?email,
    'avatar': ?avatar,
    'role': ?role,
    if (lastUsedAt != null) 'lastUsedAt': lastUsedAt!.toUtc().toIso8601String(),
  };

  static LibreChatAccount? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final userId = json['userId'];
    final server = LibreChatServer.fromJson(json['server']);
    final sessionId = json['sessionId'] ?? id;
    if (id is! String ||
        !isLibreChatAccountId(id) ||
        sessionId is! String ||
        !sessionIdsOf(id).contains(sessionId) ||
        userId is! String ||
        userId.isEmpty ||
        server == null) {
      return null;
    }
    String? text(String key) => json[key] is String ? json[key] as String : null;
    final lastUsed = text('lastUsedAt');
    return LibreChatAccount(
      id: id,
      sessionId: sessionId,
      server: server,
      userId: userId,
      serverTitle: text('serverTitle'),
      name: text('name'),
      username: text('username'),
      email: text('email'),
      avatar: text('avatar'),
      role: text('role'),
      lastUsedAt: lastUsed == null ? null : DateTime.tryParse(lastUsed),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LibreChatAccount &&
      jsonEncode(other.toJson()) == jsonEncode(toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

/// A saved entry of the accounts that this build cannot read, kept as it is
/// stored: its server may be set to Always, and routing goes on counting it.
@immutable
final class LibreChatUnreadAccount {
  LibreChatUnreadAccount(this.stored)
    : id = '$_prefix${sha256.convert(utf8.encode(jsonEncode(stored)))}';

  static const String _prefix = 'librechat-unread:';

  /// Whether [id] names an account that could not be read.
  static bool isUnreadId(String id) => id.startsWith(_prefix);

  /// The entry, decoded from JSON.
  final Object? stored;

  /// Names the entry here, whatever it holds: a digest of it.
  final String id;

  /// The account it was, when it still says so.
  String? get accountId => switch (stored) {
    {'id': final String id} when LibreChatAccount.isLibreChatAccountId(id) =>
      id,
    _ => null,
  };

  /// Its server, when that can still be read.
  LibreChatServer? get server => switch (stored) {
    {'server': final server} => LibreChatServer.fromJson(server),
    _ => null,
  };

  /// This entry, reaching its server by [routing] when that is the one at
  /// [baseUrl].
  LibreChatUnreadAccount withRouting(
    String baseUrl,
    ServerTailscaleRouting routing,
  ) => switch (stored) {
    final Map<Object?, Object?> entry when entry['server'] is Map =>
      (entry['server'] as Map)['baseUrl'] == baseUrl
          ? LibreChatUnreadAccount({
              ...entry,
              'server': {
                ...entry['server'] as Map,
                'tailscaleRouting': routing.storageValue,
              },
            })
          : this,
    _ => this,
  };

  /// Its server's host, when it still says so.
  String? get host {
    final host = switch (stored) {
      {'server': {'baseUrl': final String url}} => Uri.tryParse(url)?.host,
      _ => null,
    };
    return host == null || host.isEmpty ? null : host;
  }
}

/// Every LibreChat account saved on this device, and which is in use.
@immutable
final class LibreChatRegistry {
  const LibreChatRegistry({
    this.accounts = const <LibreChatAccount>[],
    this.unread = const <LibreChatUnreadAccount>[],
    this.activeId,
  });

  static const int version = 1;

  final List<LibreChatAccount> accounts;

  /// Entries that could not be read, stored again with every change.
  final List<LibreChatUnreadAccount> unread;

  /// The account LibreChat chats use when LibreChat is the primary backend.
  /// It stays set while another backend is primary, so switching back
  /// returns to it.
  final String? activeId;

  LibreChatAccount? get active =>
      accounts.where((account) => account.id == activeId).firstOrNull;

  LibreChatAccount? byId(String id) =>
      accounts.where((account) => account.id == id).firstOrNull;

  /// The account of [userId] on the server at [baseUrl], as it is saved there:
  /// one whose server moved keeps its id, which says nothing of the address.
  LibreChatAccount? of(String userId, String baseUrl) => accounts
      .where(
        (account) =>
            account.userId == userId && account.server.baseUrl == baseUrl,
      )
      .firstOrNull;

  /// The id of a new account of [userId] on the server at [baseUrl]:
  /// [LibreChatAccount.idFor], or another where an account that moved away
  /// keeps that one.
  String newIdFor(String userId, String baseUrl) {
    var id = LibreChatAccount.idFor(baseUrl, userId);
    for (var next = 2; byId(id) != null; next++) {
      id = LibreChatAccount.idFor('$baseUrl#$next', userId);
    }
    return id;
  }

  /// The server at [baseUrl] with the settings its saved accounts reach it
  /// by, those that cannot be read last; null when no account is on it.
  LibreChatServer? savedServerAt(String baseUrl) => [
    for (final account in accounts) account.server,
    for (final entry in unread) ?entry.server,
  ].where((server) => server.baseUrl == baseUrl).firstOrNull;

  /// The routing saved for the server a sign-in at [baseUrl] goes to: the one
  /// at that address, else, for an http address on the default port, the one at
  /// https on the same host, where it is sent on to (`probeLibreChatServer`).
  /// Null when neither is saved.
  ServerTailscaleRouting? savedRoutingAt(String baseUrl) {
    final address = Uri.parse(baseUrl);
    final server =
        savedServerAt(baseUrl) ??
        (address.isScheme('http') && !address.hasPort
            ? savedServerAt(address.replace(scheme: 'https').toString())
            : null);
    return server?.tailscaleRouting;
  }

  /// [account] added, or replacing the saved one with its id, read or not.
  LibreChatRegistry upsert(LibreChatAccount account, {bool activate = false}) {
    final index = accounts.indexWhere((saved) => saved.id == account.id);
    final next = [...accounts];
    if (index < 0) {
      next.add(account);
    } else {
      next[index] = account;
    }
    return LibreChatRegistry(
      accounts: List.unmodifiable(next),
      unread: List.unmodifiable(
        unread.where((entry) => entry.accountId != account.id),
      ),
      activeId: activate ? account.id : activeId,
    );
  }

  /// The server a sign-in at [asked] goes to: the one saved at that address,
  /// with every setting its accounts reach it by, else [asked] itself. Read
  /// for each step, so a step goes by what is saved then; only the server's
  /// own page changes that. One saved at https is reached by its routing at
  /// http as well ([savedRoutingAt]), before it sends the sign-in on.
  LibreChatServer asSaved(LibreChatServer asked) =>
      savedServerAt(asked.baseUrl) ??
      switch (savedRoutingAt(asked.baseUrl)) {
        final routing? => asked.withRouting(routing),
        null => asked,
      };

  /// With every account on the server at [baseUrl], read or not, reaching it
  /// by [routing].
  /// The accounts of one server share it: one left at Always would keep the
  /// others from leaving Tailscale.
  LibreChatRegistry withRouting(
    String baseUrl,
    ServerTailscaleRouting routing,
  ) => LibreChatRegistry(
    accounts: List.unmodifiable([
      for (final account in accounts)
        account.server.baseUrl == baseUrl
            ? account.copyWith(server: account.server.withRouting(routing))
            : account,
    ]),
    unread: List.unmodifiable([
      for (final entry in unread) entry.withRouting(baseUrl, routing),
    ]),
    activeId: activeId,
  );

  /// Without account [id]. Its being active passes to no account.
  LibreChatRegistry remove(String id) => LibreChatRegistry(
    accounts: List.unmodifiable(accounts.where((account) => account.id != id)),
    unread: unread,
    activeId: activeId == id ? null : activeId,
  );

  /// Without the unread entry [id] ([LibreChatUnreadAccount.id]).
  LibreChatRegistry removeUnread(String id) => LibreChatRegistry(
    accounts: accounts,
    unread: List.unmodifiable(unread.where((entry) => entry.id != id)),
    activeId: activeId,
  );

  LibreChatRegistry withActive(String? id) => LibreChatRegistry(
    accounts: accounts,
    unread: unread,
    activeId: id != null && byId(id) == null ? activeId : id,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'version': version,
    'accounts': [
      for (final account in accounts) account.toJson(),
      for (final entry in unread) entry.stored,
    ],
    'activeId': ?activeId,
  };

  /// The registry in [json]; empty when it is missing or from a version
  /// this build cannot read.
  static LibreChatRegistry fromJson(Object? json) {
    if (json is! Map || json['version'] != version) {
      return const LibreChatRegistry();
    }
    final list = json['accounts'];
    final accounts = <LibreChatAccount>[];
    final unread = <LibreChatUnreadAccount>[];
    for (final item in list is List ? list : const <Object?>[]) {
      final account = LibreChatAccount.fromJson(item);
      account == null
          ? unread.add(LibreChatUnreadAccount(item))
          : accounts.add(account);
    }
    final activeId = json['activeId'];
    return LibreChatRegistry(
      accounts: List.unmodifiable(accounts),
      unread: List.unmodifiable(unread),
      activeId:
          activeId is String && accounts.any((account) => account.id == activeId)
          ? activeId
          : null,
    );
  }
}
