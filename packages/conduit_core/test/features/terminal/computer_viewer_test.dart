import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/terminal/controllers/computer_viewer.dart';
import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/computer_port_access.dart';
import 'package:conduit_core/features/terminal/services/computer_service.dart';
import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

class _Browser extends Fake implements ComputerService {
  _Browser(this.mode);
  final String? mode;
  String? selected;
  List<ComputerBrowserTab> tabs = [];
  Completer<void>? closing;

  /// Holds a selection's read of its tab.
  Completer<void>? reading;

  @override
  Future<ComputerConnection?> open(
    ComputerSurface surface, {
    void Function()? proceed,
  }) async => mode == null ? null : _session('current', mode!);

  @override
  Future<void> closeBrowserTab(String id) async => closing?.future;

  @override
  Future<List<ComputerBrowserTab>> browserTabs({
    void Function()? proceed,
  }) async => tabs;

  @override
  Future<ComputerConnection> selectBrowserTab(
    String id, {
    void Function()? proceed,
  }) async {
    await reading?.future;
    proceed?.call();
    selected = id;
    return _session(id, 'chrome');
  }

  ComputerConnection _session(String id, String mode) => ComputerConnection(
    surface: ComputerSurface.browser,
    streamUri: Uri.parse('ws://viewer.example.invalid/stream'),
    browserSession: ComputerBrowserSession(
      id: id,
      token: 'synthetic',
      chromeAvailable: true,
      mode: mode,
    ),
  );
}

/// A machine whose browser makes `tab-1`, `tab-2`, … for the port asked
/// for, and says what it was asked.
class _Ports extends Fake implements ComputerService {
  final asked = <String>[];
  final _open = <String>{};
  var _made = 0;

  /// Holds the making of a tab.
  Completer<void>? making;

  /// Holds the answer for a tab found again.
  Completer<void>? finding;

  /// Tabs the user has taken elsewhere, off their port.
  final moved = <String>{};

  /// Refuses to make a tab, as at the machine's tab limit.
  var refuseMaking = false;

  /// What making a tab fails with then.
  Object refusal = StateError('No more browser tabs');

  /// Holds a new tab's answer, once it is made and activated.
  Completer<void>? creating;

  @override
  final server = TerminalServerInfo(
    kind: TerminalServerKind.direct,
    selectionId: 'bench',
    baseUrl: Uri.parse('http://bench.example.invalid'),
  );

  @override
  String get scope => 'sidebar-terminal';

  @override
  String get chatId => '';

  @override
  Future<ComputerPortTab> openBrowserAt(
    int port, {
    String? known,
    void Function()? proceed,
    bool Function()? mayCleanUp,
    void Function()? onGone,
  }) async {
    asked.add('open $port known $known');
    if (known != null && moved.contains(known)) {
      onGone?.call();
    } else if (known != null && _open.contains(known)) {
      proceed?.call();
      await finding?.future;
      return (connection: _tab(known), made: false);
    }
    if (refuseMaking) throw refusal;
    final id = 'tab-${++_made}';
    _open.add(id);
    proceed?.call();
    // Made and activated; its answer still on its way.
    await making?.future;
    return (connection: _tab(id), made: true);
  }

  @override
  Future<void> closeBrowserTab(String id) async {
    asked.add('close $id');
    _open.remove(id);
  }

  @override
  Future<List<ComputerBrowserTab>> browserTabs({
    void Function()? proceed,
  }) async {
    asked.add('list');
    return const [];
  }

  @override
  Future<ComputerConnection?> open(
    ComputerSurface surface, {
    void Function()? proceed,
  }) async {
    asked.add('open ${surface.name}');
    return surface == ComputerSurface.desktop
        ? ComputerConnection(
            surface: surface,
            streamUri: Uri.parse('ws://viewer.example.invalid/desktop/stream'),
          )
        : null;
  }

  /// A tab named again by its id; one the machine no longer has answers
  /// 404, as Open Terminal does.
  @override
  Future<ComputerConnection> selectBrowserTab(
    String id, {
    void Function()? proceed,
  }) async {
    asked.add('select $id');
    if (!_open.contains(id)) {
      final request = RequestOptions(path: 'browser/sessions/$id');
      throw DioException(
        requestOptions: request,
        response: Response<Object?>(requestOptions: request, statusCode: 404),
      );
    }
    proceed?.call();
    return _tab(id);
  }

  @override
  Future<ComputerConnection> createBrowserTab({
    String url = '',
    void Function()? proceed,
    bool Function()? mayCleanUp,
  }) async {
    asked.add('new tab');
    final id = 'tab-${++_made}';
    _open.add(id);
    await creating?.future;
    return _tab(id);
  }

  ComputerConnection _tab(String id) => ComputerConnection(
    surface: ComputerSurface.browser,
    streamUri: Uri.parse('ws://viewer.example.invalid/stream'),
    browserSession: ComputerBrowserSession(
      id: id,
      token: 'synthetic',
      chromeAvailable: true,
      mode: 'chrome',
    ),
  );
}

/// A browser whose current tab is read in two requests (Open Terminal
/// 0.19.3 and later: `browser/tabs` answers 404, then `browser/manage`'s
/// view): the first held, and the view asked only while the work is still
/// wanted.
class _TwoStepListing extends Fake implements ComputerService {
  final firstAnswered = Completer<void>();
  final asked = <String>[];

  @override
  Future<ComputerConnection?> open(
    ComputerSurface surface, {
    void Function()? proceed,
  }) async {
    await firstAnswered.future;
    proceed?.call();
    asked.add('view');
    return null;
  }
}

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/computer_viewer.json').readAsStringSync(),
  ) as _Row;
  Iterable<_Row> rows(String key) => (fixture[key] as List).cast<_Row>();

  test('a view backgrounded while its listing is on its way asks for no '
      'second listing, opening or refreshing', () async {
    for (final step in ['open', 'refresh']) {
      final machine = _TwoStepListing();
      final viewer = ComputerViewer(ComputerSurface.browser);
      // An empty browser refreshes while it waits for the agent's tab.
      if (step == 'refresh') viewer.status = 'empty';
      final pending = step == 'open'
          ? viewer.open(machine)
          : viewer.refresh(machine);
      await pumpEventQueue();
      viewer.visibility(false);
      machine.firstAnswered.complete();
      expect(await pending, isFalse, reason: step);
      expect(machine.asked, isEmpty, reason: step);
    }
  });

  test('discovery, activation, watch and attach gates', () async {
    for (final row in rows('sessions')) {
      final viewer = ComputerViewer(ComputerSurface.browser);
      await viewer.open(_Browser(row['mode'] as String?));
      if (row['live'] == true) viewer.streamStatus('live');
      if (row['invalid'] == true) viewer.invalidate();
      if (row['hidden'] == true) viewer.visibility(false);
      viewer.tabsOpen = row['tabsOpen'] == true;
      viewer.stopping = row['stopping'] == true;
      final working = row['working'] == true;
      expect(viewer.status, row['status']);
      expect(viewer.canAttach, row['attach']);
      expect(
        viewer.activationId(agentWorking: working) != null,
        row['activate'],
      );
      expect(viewer.canRefresh, row['refresh']);
      expect(viewer.canControl(agentWorking: working), row['control']);
    }
  });

  test(
    'resume preserves waiting tabs and rediscovery never creates a tab',
    () async {
      for (final row in rows('resume')) {
        final viewer = ComputerViewer(ComputerSurface.browser);
        if (row['unopened'] != true) {
          await viewer.open(_Browser(row['mode'] as String?));
        }
        expect(viewer.visibility(false), ComputerResume.hidden);
        if (row['invalid'] == true) viewer.invalidate();
        expect(viewer.visibility(true).name, row['resume']);
      }
    },
  );

  test('close code backoff', () {
    for (final row in rows('retry')) {
      expect(
        computerRetryDelay(
          row['code'] as int,
          row['attempt'] as int,
        )?.inMilliseconds,
        row['delayMs'],
      );
    }
  });

  test(
    'tab changes require control and recover the preferred surviving tab',
    () async {
      for (final row in rows('tabs')) {
        final viewer = ComputerViewer(ComputerSurface.browser);
        await viewer.open(_Browser('chrome'));
        viewer.controlling = row['control'] as bool;
        expect(
          viewer.acceptsChoice((
            action: ComputerTabAction.values.byName(row['action'] as String),
            id: row['id'] as String?,
          )),
          row['allowed'],
        );
      }
      for (final row in rows('afterClose')) {
        final service = _Browser('chrome')
          ..tabs = [
            for (final id in (row['remaining'] as List).cast<String>())
              ComputerBrowserTab(id: id, selected: id == row['selected']),
          ];
        final viewer = ComputerViewer(ComputerSurface.browser);
        await viewer.open(
          service,
          change: (action: ComputerTabAction.close, id: 'current'),
        );
        expect(service.selected, row['next']);
        expect(viewer.connection?.browserSession?.id, row['next']);
      }
    },
  );

  test('an agent taking over during a selection or a close prevents a late '
      'activation', () async {
    final picking = _Browser('chrome')..reading = Completer<void>();
    final picker = ComputerViewer(ComputerSurface.browser);
    final pick = picker.open(
      picking,
      change: (action: ComputerTabAction.select, id: 'chosen'),
    );
    expect(picker.agentStarted(), isTrue);
    picking.reading!.complete();
    expect(await pick, isFalse);
    expect(picking.selected, isNull);

    final service = _Browser('chrome')
      ..closing = Completer<void>()
      ..tabs = [const ComputerBrowserTab(id: 'remaining')];
    final viewer = ComputerViewer(ComputerSurface.browser);
    final old = viewer.open(
      service,
      change: (action: ComputerTabAction.close, id: 'old'),
    );
    expect(viewer.agentStarted(), isTrue);
    await viewer.open(service);
    service.closing!.complete();
    expect(await old, isFalse);
    expect(service.selected, isNull);
    expect(viewer.connection?.browserSession?.id, 'current');
  });

  test(
    "a port's page opens its port's tab and never lists tabs, follows "
    "the Computer setting's rule, and sends nothing once it moved on",
    () async {
      var setting = true;
      var live = true;
      final machine = _Ports();
      final access = ComputerPortAccess(settingOn: () => setting);
      ComputerViewer page() => ComputerViewer(
        ComputerSurface.browser,
        port: ComputerViewerPort(
          access: access,
          terminal: 'bench',
          number: 5173,
          live: () => live,
          sameAccount: () => true,
        ),
      );

      final first = page();
      expect(await first.open(machine), isTrue);
      expect(first.connection?.browserSession?.id, 'tab-1');
      expect(machine.asked, ['open 5173 known null']);
      expect(first.canRefresh, isFalse);
      expect(first.renewsById, isTrue);
      expect(access.isPortTab('bench', 'tab-1'), isTrue);
      // Again: the port's tab.
      await page().open(machine);
      expect(machine.asked.last, 'open 5173 known tab-1');

      // A page closed while its open was under way: the tab made goes.
      access.forget(machine, 'tab-1');
      machine.making = Completer<void>();
      final closed = page();
      final opening = closed.open(machine);
      await pumpEventQueue();
      expect(machine.asked.last, 'open 5173 known null');
      closed.invalidate();
      machine.making!.complete();
      expect(await opening, isFalse);
      await pumpEventQueue();
      expect(machine.asked.last, 'close tab-2');
      machine.making = null;

      // Setting off: its tab only, never the desktop, a new tab or a list.
      setting = false;
      final port = page();
      await port.open(machine);
      final shown = port.connection!.browserSession!.id;
      machine.asked.clear();
      port.controlling = true;
      await port.open(
        machine,
        change: (action: ComputerTabAction.create, id: null),
      );
      expect(port.status, 'unavailable');
      port.selected = ComputerSurface.desktop;
      await port.open(machine);
      expect(port.status, 'unavailable');
      port.selected = ComputerSurface.browser;
      await port.open(
        machine,
        change: (action: ComputerTabAction.select, id: shown),
      );
      expect(port.status, 'unavailable');
      expect(machine.asked, isEmpty);
      // Its own tab it may close: an empty browser, which needs the setting.
      await port.open(machine);
      machine.asked.clear();
      await port.open(
        machine,
        change: (
          action: ComputerTabAction.close,
          id: port.connection!.browserSession!.id,
        ),
      );
      expect(machine.asked, ['close $shown']);
      expect(port.status, 'empty');
      expect(port.needsSetting, isTrue);

      // Its terminal deselected: nothing is asked, and a page showing its
      // port's tab no longer renews it.
      final kept = page();
      await kept.open(machine);
      expect(kept.shouldKeepAlive, isTrue);
      live = false;
      machine.asked.clear();
      await page().open(machine);
      expect(machine.asked, isEmpty);
      expect(kept.shouldKeepAlive, isFalse);
    },
  );

  test("a port's tab closed while the page opens it again shows an empty "
      'browser, and is not the port\'s again', () async {
    final machine = _Ports();
    final access = ComputerPortAccess(settingOn: () => true);
    ComputerViewer page() => ComputerViewer(
      ComputerSurface.browser,
      port: ComputerViewerPort(
        access: access,
        terminal: 'bench',
        number: 5173,
        live: () => true,
        sameAccount: () => true,
      ),
    );
    final first = page();
    await first.open(machine);
    expect(access.isPortTab('bench', 'tab-1'), isTrue);

    // Close Tab, finishing only once Retry has found the tab again.
    machine.finding = Completer<void>();
    final again = page();
    final opening = again.open(machine);
    await pumpEventQueue();
    expect(machine.asked.last, 'open 5173 known tab-1');
    access.closing(machine, 'tab-1')();
    machine.finding!.complete();

    expect(await opening, isTrue);
    expect(again.status, 'empty');
    expect(again.connection, isNull);
    expect(access.isPortTab('bench', 'tab-1'), isFalse);
  });

  test("a new tab a port's page no longer shows is closed again, as the page "
      'never finds it again', () async {
    final machine = _Ports();
    final page = ComputerViewer(
      ComputerSurface.browser,
      port: ComputerViewerPort(
        access: ComputerPortAccess(settingOn: () => true),
        terminal: 'bench',
        number: 5173,
        live: () => true,
        sameAccount: () => true,
      ),
    );
    await page.open(machine);
    page.controlling = true;
    machine.creating = Completer<void>();
    final opening = page.open(
      machine,
      change: (action: ComputerTabAction.create, id: null),
    );
    await pumpEventQueue();
    expect(machine.asked.last, 'new tab');
    // Dismissed while the new tab is activated.
    page.invalidate();
    machine.creating!.complete();
    expect(await opening, isFalse);
    await pumpEventQueue();
    expect(machine.asked.last, 'close tab-2');
  });

  test("Retry of a port's page shows again the tab it showed: one New Tab "
      "made, while the setting is on (else the port's), or an empty browser "
      'once the machine no longer has it', () async {
    var setting = true;
    final machine = _Ports();
    final page = ComputerViewer(
      ComputerSurface.browser,
      port: ComputerViewerPort(
        access: ComputerPortAccess(settingOn: () => setting),
        terminal: 'bench',
        number: 5173,
        live: () => true,
        sameAccount: () => true,
      ),
    );
    await page.open(machine);
    expect(page.connection?.browserSession?.id, 'tab-1');
    page.controlling = true;
    await page.open(
      machine,
      change: (action: ComputerTabAction.create, id: null),
    );
    expect(page.connection?.browserSession?.id, 'tab-2');

    // Retry (or Reconnect, or a return from the background): tab-2 again.
    machine.asked.clear();
    expect(await page.open(machine), isTrue);
    expect(page.connection?.browserSession?.id, 'tab-2');
    expect(machine.asked, ['select tab-2']);

    // The setting off: the port's tab.
    setting = false;
    await page.open(machine);
    expect(page.connection?.browserSession?.id, 'tab-1');
    setting = true;

    // Its own tab is the port's: found again as the port's.
    machine.asked.clear();
    await page.open(machine);
    expect(machine.asked, ['open 5173 known tab-1']);

    // A New Tab closed elsewhere: an empty browser, where New Tab makes one.
    await page.open(
      machine,
      change: (action: ComputerTabAction.create, id: null),
    );
    final shown = page.connection!.browserSession!.id;
    await machine.closeBrowserTab(shown);
    expect(await page.open(machine), isTrue);
    expect(page.status, 'empty');
    expect(page.connection, isNull);
  });

  test("Retry after a port's tab was found off its port, and no replacement "
      'could be made, asks for the port again, never that tab', () async {
    final machine = _Ports();
    final page = ComputerViewer(
      ComputerSurface.browser,
      port: ComputerViewerPort(
        access: ComputerPortAccess(settingOn: () => true),
        terminal: 'bench',
        number: 5173,
        live: () => true,
        sameAccount: () => true,
      ),
    );
    await page.open(machine);
    expect(page.connection?.browserSession?.id, 'tab-1');

    machine
      ..moved.add('tab-1')
      ..refuseMaking = true;
    await page.open(machine);
    expect(page.status, 'unavailable');

    machine
      ..refuseMaking = false
      ..asked.clear();
    await page.open(machine);
    expect(machine.asked, ['open 5173 known null']);
    expect(page.connection?.browserSession?.id, 'tab-2');
  });

  test("a port's page that can't open offers another try only where that can "
      'help', () async {
    for (final (refusal, status, mayRetry) in [
      (StateError('No more browser tabs'), 'unavailable', true),
      (const ComputerBrowserUnavailable(), 'browserUnavailable', true),
      (
        const ComputerBrowserUnavailable(installed: false),
        'browserUnavailable',
        false,
      ),
    ]) {
      final machine = _Ports()
        ..refuseMaking = true
        ..refusal = refusal;
      final page = ComputerViewer(
        ComputerSurface.browser,
        port: ComputerViewerPort(
          access: ComputerPortAccess(settingOn: () => true),
          terminal: 'bench',
          number: 5173,
          live: () => true,
          sameAccount: () => true,
        ),
      );
      await page.open(machine);
      expect((page.status, page.mayRetry), (status, mayRetry));

      // Opened after all, and lost later: that can help again.
      machine.refuseMaking = false;
      await page.open(machine);
      page.streamStatus('unavailable');
      expect(page.mayRetry, isTrue);
    }
  });

  test("a port's page that shows the Desktop after New Tab comes back to "
      "that tab, not the port's", () async {
    final machine = _Ports();
    final page = ComputerViewer(
      ComputerSurface.browser,
      port: ComputerViewerPort(
        access: ComputerPortAccess(settingOn: () => true),
        terminal: 'bench',
        number: 5173,
        live: () => true,
        sameAccount: () => true,
      ),
    );
    await page.open(machine);
    page.controlling = true;
    await page.open(
      machine,
      change: (action: ComputerTabAction.create, id: null),
    );
    expect(page.connection?.browserSession?.id, 'tab-2');
    page.selected = ComputerSurface.desktop;
    await page.open(machine);
    expect(page.connection?.surface, ComputerSurface.desktop);

    page.selected = ComputerSurface.browser;
    machine.asked.clear();
    await page.open(machine);
    expect(machine.asked, ['select tab-2']);
    expect(page.connection?.browserSession?.id, 'tab-2');
  });

  test("a port's empty browser the setting no longer allows opens the "
      "port's tab on its return; one it still allows stays empty", () async {
    var setting = true;
    final machine = _Ports();
    final page = ComputerViewer(
      ComputerSurface.browser,
      port: ComputerViewerPort(
        access: ComputerPortAccess(settingOn: () => setting),
        terminal: 'bench',
        number: 5173,
        live: () => true,
        sameAccount: () => true,
      ),
    );
    await page.open(machine);
    page.controlling = true;
    // Close Tab of its own tab: an empty browser, which needs the setting.
    await page.open(
      machine,
      change: (action: ComputerTabAction.close, id: 'tab-1'),
    );
    expect(page.status, 'empty');

    // Hidden and back, the setting still on: the empty browser stays.
    page.visibility(false);
    expect(page.visibility(true), ComputerResume.refresh);

    // Hidden, the setting turned off, then back: the port's tab.
    page.visibility(false);
    setting = false;
    expect(page.visibility(true), ComputerResume.discover);
  });

  test('hold, deduplicate and restore viewport with desktop minimums', () {
    ComputerViewport? sent;
    for (final row in rows('viewport')) {
      final next = nextComputerViewport(
        sent: sent,
        held: row['held'] == true,
        width: (row['width'] as num).toDouble(),
        height: (row['height'] as num).toDouble(),
      );
      expect(next?.toJson(), row['send']);
      sent = next ?? sent;
    }
    for (final row in rows('desktopSite')) {
      expect(
        computerViewport(
          desktopSite: true,
          width: (row['width'] as num).toDouble(),
          height: (row['height'] as num).toDouble(),
        ).toJson(),
        row['send'],
      );
    }
  });
}
