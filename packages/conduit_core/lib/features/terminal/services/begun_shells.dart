import 'dart:convert';
import 'dart:math' show max;

import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../models/terminal_models.dart';

/// The shells an account began on its direct terminals with this device.
///
/// Everybody who uses such a terminal shares its key, so it can't say whose a
/// shell is. Its ids are eight hex digits and can come again; with the time it
/// began, which the server gives to the microsecond, one is a single shell, also
/// after the app was started anew. Neither the key nor the address is kept.
final class BegunShells {
  BegunShells(String accountId)
    : _key = accountScopedPreferenceKey(
        PreferenceKeys.terminalShellsBegun,
        accountId,
      );

  static const int _most = 50;

  final String _key;

  /// By terminal, oldest first: each shell's id and when it began.
  Map<String, List<(String, String)>> _read() {
    if (!PreferencesStore.isReady) return {};
    try {
      return switch (jsonDecode(PreferencesStore.getString(_key) ?? '{}')) {
        final Map<String, dynamic> kept => {
          for (final MapEntry(:key, :value) in kept.entries)
            if (value is List)
              key: [
                for (final shell in value)
                  if (shell case [final String id, final String at]) (id, at),
              ],
        },
        _ => {},
      };
    } on FormatException {
      return {};
    }
  }

  void _write(TerminalServerInfo server, List<(String, String)> shells) {
    if (isClearedAccountPreferenceKey(_key)) return;
    final kept = _read();
    shells.isEmpty
        ? kept.remove(server.actionToken)
        : kept[server.actionToken] = shells.sublist(
            max(0, shells.length - _most),
          );
    final text = kept.isEmpty
        ? null
        : jsonEncode({
            for (final MapEntry(:key, :value) in kept.entries)
              key: [
                for (final (id, at) in value) [id, at],
              ],
          });
    PreferencesStore.put(_key, text).ignore();
  }

  List<(String, String)> on(TerminalServerInfo server) =>
      _read()[server.actionToken] ?? const [];

  /// [server] made the shell [id] for this account, [at] as it says.
  void add(TerminalServerInfo server, {required String id, required String at}) {
    if (!PreferencesStore.isReady || id.isEmpty || at.isEmpty) {
      DebugLogger.info('a shell is not kept in mind', scope: 'terminal/shell');
      return;
    }
    _write(server, [...on(server), (id, at)]);
  }

  /// Lets go of those of [before] that [server], which lists all it has, has
  /// no longer. One made since is not among them.
  void ended(
    TerminalServerInfo server, {
    required List<(String, String)> before,
    required Set<(String, String)> listed,
  }) {
    final gone = before.where((shell) => !listed.contains(shell)).toSet();
    if (gone.isEmpty) return;
    _write(server, [
      for (final shell in on(server))
        if (!gone.contains(shell)) shell,
    ]);
  }
}
