import 'dart:async';

import '../models/computer_models.dart';
import 'computer_service.dart';

/// A terminal's listening ports in the Computer viewer, for every host that
/// shows them (the daemon's `computer.*`, the phone's Computer page): the
/// tab each port has on the machine's browser, one open of a port at a time,
/// and what the Computer setting allows.
///
/// A terminal is named by the host ([open]'s `terminal`), and its memory
/// is the account's: the host [clear]s it when the account changes. Several
/// terminals can share one browser (a machine's, in one scope); a tab closed
/// in it is gone for all of them.
final class ComputerPortAccess {
  ComputerPortAccess({required bool Function() settingOn})
    : _settingOn = settingOn;

  final bool Function() _settingOn;

  /// The tab committed for each terminal's port, and the browser it is in.
  final Map<_Port, ({String tab, _Browser browser})> _tabs =
      <_Port, ({String tab, _Browser browser})>{};

  /// The open of each terminal's port under way, which the next one waits
  /// for until it is committed or abandoned.
  final Map<_Port, Future<void>> _queue = <_Port, Future<void>>{};

  /// How many opens are under way in each browser of an account, and the
  /// tabs closed in it meanwhile, which none of them commits.
  final Map<_Opening, int> _opening = <_Opening, int>{};
  final Map<_Opening, Set<String>> _closedWhileOpening =
      <_Opening, Set<String>>{};

  /// Counts [clear]s: an open from before the last one commits nothing.
  int _account = 0;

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
    final key = (terminal: terminal, port: port);
    final before = _queue[key];
    final turn = Completer<void>();
    _queue[key] = turn.future;
    final browser = _browserOf(service);
    final opening = (account: _account, browser: browser);
    _opening.update(opening, (count) => count + 1, ifAbsent: () => 1);
    try {
      await before;
      proceed();
      final remembered = _tabs[key];
      final known = remembered?.browser == browser ? remembered!.tab : null;
      final opened = await service.openBrowserAt(
        port,
        known: known,
        proceed: proceed,
        mayCleanUp: mayCleanUp,
      );
      final tab = opened.connection.browserSession?.id;
      return ComputerPortOpen._(
        this,
        service,
        key,
        turn,
        opening,
        opened.connection,
        made: opened.made ? tab : null,
        replaced: opened.made ? known : null,
      );
    } catch (_) {
      _release(key, turn, opening);
      rethrow;
    }
  }

  /// The browser [service] reaches: where its requests go (an Open WebUI
  /// machine by its id; a direct terminal by its address, as requests are
  /// sent to it, so two entries differing by a trailing slash are one), its
  /// model, and the scope the machine sees: a saved chat's, or none for any
  /// other, which therefore share one.
  static _Browser _browserOf(ComputerService service) {
    final server = service.server;
    final address = server.baseUrl.toString().replaceFirst(RegExp(r'/+$'), '');
    return (
      server: server.isSystem
          ? 'machine:${server.systemRoot}/${server.systemServerId}'
          : 'direct:$address',
      model: server.modelId ?? '',
      scope: service.chatId,
    );
  }

  void _release(_Port key, Completer<void> turn, _Opening opening) {
    if (turn.isCompleted) return;
    turn.complete();
    if (identical(_queue[key], turn.future)) _queue.remove(key);
    final left = (_opening[opening] ?? 1) - 1;
    if (left > 0) {
      _opening[opening] = left;
    } else {
      _opening.remove(opening);
      _closedWhileOpening.remove(opening);
    }
  }

  /// Whether [tab] was committed for a port of [terminal].
  bool isPortTab(String terminal, String tab) => _tabs.entries.any(
    (e) => e.key.terminal == terminal && e.value.tab == tab,
  );

  /// [tab] was closed in [service]'s browser: no port of any terminal in
  /// that browser watches it again, nor does an open in it under way commit
  /// it. Another browser's tab of the same id is not touched.
  void forget(ComputerService service, String tab) {
    final browser = _browserOf(service);
    _tabs.removeWhere(
      (_, value) => value.browser == browser && value.tab == tab,
    );
    final opening = (account: _account, browser: browser);
    if (_opening.containsKey(opening)) {
      (_closedWhileOpening[opening] ??= <String>{}).add(tab);
    }
  }

  /// [tab] is being closed in [service]'s browser; call what this returns
  /// once it is, to [forget] it. A close that finishes after [clear] forgets
  /// nothing: the last account's memory went with it, and the next
  /// account's tabs are not its.
  void Function() closing(ComputerService service, String tab) {
    final account = _account;
    return () {
      if (account == _account) forget(service, tab);
    };
  }

  /// The account changed: no tab of the last one is watched again, nor
  /// committed by an open of it still under way.
  void clear() {
    _tabs.clear();
    _account++;
  }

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
    if (made == null) return;
    try {
      if (mayCleanUp()) await service.closeBrowserTab(made);
    } on Object {
      // The machine keeps it until it closes idle tabs; the error that
      // ended the open is the one reported.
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
    this._opening,
    this.connection, {
    this.made,
    String? replaced,
  }) : _replaced = replaced;

  final ComputerPortAccess _access;
  final ComputerService _service;
  final _Port _key;
  final Completer<void> _turn;
  final _Opening _opening;
  final ComputerConnection connection;

  /// The tab this open made; null when it found its tab again.
  final String? made;

  /// The port's tab before, which this open found gone or off the port.
  final String? _replaced;

  bool _settling = false;

  /// [commit] or [abandon] was called; only the first counts.
  bool get settled => _settling;

  /// Its tab was closed in its browser ([ComputerPortAccess.forget]),
  /// through any terminal, while it was under way: its view has nothing to
  /// show.
  bool get closed {
    final tab = connection.browserSession?.id;
    return tab != null &&
        (_access._closedWhileOpening[_opening]?.contains(tab) ?? false);
  }

  bool get _sameAccount => _opening.account == _access._account;

  /// Its view is shown: the port's tab is this one from now on, unless it
  /// was [closed] or the account has changed since it started.
  void commit() {
    if (_settling) return;
    _settling = true;
    final tab = connection.browserSession?.id;
    if (tab != null && _sameAccount && !closed) {
      _access._tabs[_key] = (tab: tab, browser: _opening.browser);
    }
    _access._release(_key, _turn, _opening);
  }

  /// Its view is not shown: a tab it made is closed while [mayCleanUp]
  /// allows, and is never offered to another open; one it found again
  /// stays, as it may be in use. A tab it found no longer the port's is
  /// not the port's from now on either. The next open of the port waits
  /// until the close is done.
  Future<void> abandon({required bool Function() mayCleanUp}) async {
    if (_settling) return;
    _settling = true;
    if (_replaced != null &&
        _sameAccount &&
        _access._tabs[_key]?.tab == _replaced) {
      _access._tabs.remove(_key);
    }
    try {
      await ComputerPortAccess.undo(_service, made, mayCleanUp: mayCleanUp);
    } finally {
      _access._release(_key, _turn, _opening);
    }
  }
}

/// A terminal's port, as the host names the terminal.
typedef _Port = ({String terminal, int port});

/// A machine's browser in one scope: the tabs its terminals share.
typedef _Browser = ({String server, String model, String scope});

/// A browser as an account's ([ComputerPortAccess.clear] starts another).
typedef _Opening = ({int account, _Browser browser});
