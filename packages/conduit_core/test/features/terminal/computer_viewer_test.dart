import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/terminal/controllers/computer_viewer.dart';
import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/services/computer_service.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

class _Browser extends Fake implements ComputerService {
  _Browser(this.mode);
  final String? mode;
  String? selected;
  List<ComputerBrowserTab> tabs = [];
  Completer<void>? closing;

  @override
  Future<ComputerConnection?> open(ComputerSurface surface) async =>
      mode == null ? null : _session('current', mode!);

  @override
  Future<void> closeBrowserTab(String id) async => closing?.future;

  @override
  Future<List<ComputerBrowserTab>> browserTabs() async => tabs;

  @override
  Future<ComputerConnection> selectBrowserTab(String id) async {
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

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/computer_viewer.json').readAsStringSync(),
  ) as _Row;
  Iterable<_Row> rows(String key) => (fixture[key] as List).cast<_Row>();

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

  test('viewer timers and close code backoff', () {
    expect({
      'heartbeat': ComputerViewer.heartbeat.inMilliseconds,
      'refresh': ComputerViewer.waitingRefresh.inMilliseconds,
      'connectTimeout': ComputerViewer.connectTimeout.inMilliseconds,
    }, fixture['timingMs']);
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

  test('an agent taking over during close prevents a late selection', () async {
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
