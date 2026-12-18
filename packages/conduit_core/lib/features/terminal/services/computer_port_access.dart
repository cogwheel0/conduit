import 'dart:async';

import '../models/computer_models.dart';
import 'computer_service.dart';

/// A terminal's listening ports in the Computer viewer, for every host that
/// shows them (the daemon's `computer.*`, the phone's Computer page): the
/// tab each port has on the machine's browser, one open of a port at a time,
/// and what the Computer setting allows.
///
/// A terminal is named by the host ([open]'s `terminal`), and its memory
/// is the account's: the host [clear]s it when the account changes.
final class ComputerPortAccess {
  ComputerPortAccess({required bool Function() settingOn})
    : _settingOn = settingOn;

  final bool Function() _settingOn;

  /// The tab committed for each terminal's port.
  final Map<String, String> _tabs = <String, String>{};

  /// The open of each terminal's port under way, which the next one waits
  /// for until it is committed or abandoned.
  final Map<String, Future<void>> _queue = <String, Future<void>>{};

  static String _key(String terminal, int port) => '$terminal|$port';

  /// Opens [port]'s tab on [terminal]'s machine
  /// ([ComputerService.openBrowserAt]): the tab committed for it before,
  /// while it is still on that port, else a new one. An open that starts
  /// while another of the same port is under way waits until that one is
  /// committed or abandoned, so it watches a tab whose owner is settled.
  ///
  /// [proceed] is asked when the open's turn comes and before each later
  /// request: it throws once the work is no longer wanted (another
  /// account, a stopped host, a terminal gone). [mayCleanUp] says whether
  /// what this open made may still be closed on the machine.
  ///
  /// The caller must [ComputerPortOpen.commit] or
  /// [ComputerPortOpen.abandon] what this returns; the next open of the
  /// port waits until it does.
  Future<ComputerPortOpen> open(
    ComputerService service, {
    required String terminal,
    required int port,
    required void Function() proceed,
    required bool Function() mayCleanUp,
  }) async {
    final key = _key(terminal, port);
    final before = _queue[key];
    final turn = Completer<void>();
    _queue[key] = turn.future;
    try {
      await before;
      proceed();
      final known = _tabs[key];
      final connection = await service.openBrowserAt(
        port,
        known: known,
        proceed: proceed,
        mayCleanUp: mayCleanUp,
      );
      final tab = connection.browserSession?.id;
      return ComputerPortOpen._(
        this,
        service,
        key,
        turn,
        connection,
        made: tab != null && tab != known ? tab : null,
      );
    } catch (_) {
      _release(key, turn);
      rethrow;
    }
  }

  void _release(String key, Completer<void> turn) {
    if (!turn.isCompleted) turn.complete();
    if (identical(_queue[key], turn.future)) _queue.remove(key);
  }

  /// Whether [tab] was committed for a port of [terminal].
  bool isPortTab(String terminal, String tab) => _tabs.entries.any(
    (e) => e.key.startsWith('$terminal|') && e.value == tab,
  );

  /// [tab] was closed: no port of [terminal] watches it again.
  void forget(String terminal, String tab) => _tabs.removeWhere(
    (key, value) => key.startsWith('$terminal|') && value == tab,
  );

  /// The account changed: no tab of the last one is watched again.
  void clear() => _tabs.clear();

  // The Computer setting's rule for a terminal's ports (the maintainer's,
  // 2026-12-18): with it off, a terminal shows its ports' tabs only.

  bool get settingOn => _settingOn();

  /// Whether [surface] may be opened through a terminal: the desktop and a
  /// new tab only with the setting on.
  bool allowsSurface(ComputerSurface surface, {required bool newTab}) =>
      settingOn || (surface == ComputerSurface.browser && !newTab);

  /// Whether a terminal's tabs may be listed: with the setting on.
  bool get allowsListing => settingOn;

  /// Whether [tab] may be closed through [terminal]: a port's, or any with
  /// the setting on.
  bool allowsClose(String terminal, String tab) =>
      settingOn || isPortTab(terminal, tab);

  /// Whether [tab], named again through [terminal], may be shown; one that
  /// may not shows an empty browser.
  bool showsTab(String terminal, String tab) =>
      settingOn || isPortTab(terminal, tab);

  /// Whether a terminal offers its machine's desktop.
  bool offersDesktop(bool machineHasDesktop) => machineHasDesktop && settingOn;

  /// Whether a view through [terminal] of [surface] at [tab] needs the
  /// setting, and so ends when it is turned off.
  bool needsSetting(String terminal, ComputerSurface surface, String? tab) =>
      surface == ComputerSurface.desktop ||
      tab == null ||
      !isPortTab(terminal, tab);

  /// Closes [made], a tab an open made whose view is not shown, while
  /// [mayCleanUp] allows; a tab found again is never passed here.
  static Future<void> undo(
    ComputerService service,
    String? made, {
    required bool Function() mayCleanUp,
  }) async {
    if (made == null || !mayCleanUp()) return;
    try {
      await service.closeBrowserTab(made);
    } on Object {
      // The machine keeps it until it closes idle tabs.
    }
  }
}

/// A port's tab, opened and not yet settled: the host shows it and
/// [commit]s, or does not and [abandon]s.
final class ComputerPortOpen {
  ComputerPortOpen._(
    this._access,
    this._service,
    this._key,
    this._turn,
    this.connection, {
    this.made,
  });

  final ComputerPortAccess _access;
  final ComputerService _service;
  final String _key;
  final Completer<void> _turn;
  final ComputerConnection connection;

  /// The tab this open made; null when it found its tab again.
  final String? made;

  bool get settled => _turn.isCompleted;

  /// Its view is shown: the port's tab is this one from now on.
  void commit() {
    if (settled) return;
    final tab = connection.browserSession?.id;
    if (tab != null) _access._tabs[_key] = tab;
    _access._release(_key, _turn);
  }

  /// Its view is not shown: a tab it made is closed while [mayCleanUp]
  /// allows, and is never offered to another open; one it found again
  /// stays, as it may be in use.
  Future<void> abandon({required bool Function() mayCleanUp}) async {
    if (settled) return;
    try {
      await ComputerPortAccess.undo(_service, made, mayCleanUp: mayCleanUp);
    } finally {
      _access._release(_key, _turn);
    }
  }
}
