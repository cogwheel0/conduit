@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';

/// Hermes read state against a fake of its API server, which keeps it as
/// the real one does (`last_read_at` per session, `unread` on each row).
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeHermesServer hermesServer;
  late HermesService hermes;

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('hermes-read-state-test');
    runtime = await startTestCore(temporary);
    hermesServer = await FakeHermesServer.start();
  });

  tearDownAll(() async {
    await hermesServer.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  Future<void> connect() async {
    hermes = HermesService(runtime.container, events: EventBus());
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
  }

  test('Mark All as Read on the API server marks its unread sessions read; '
      'one it refuses keeps its dot', () async {
    await connect();
    String unread(String title, {bool refused = false}) {
      final id = hermesServer.seedForeign(title: title, source: 'api_server');
      hermesServer.sessions[id]!
        ..['last_active'] = 2.0
        ..['last_read_at'] = 1.0;
      if (refused) hermesServer.sessions[id]!['refuse_changes'] = true;
      return id;
    }

    final ferry = unread('Ferry times');
    final kite = unread('Kite repairs', refused: true);
    bool? dot(HermesSessions listed, String id) =>
        listed.sessions.firstWhere((s) => s.id == id).unread;
    var listed = await hermes.sessions();
    check([dot(listed, ferry), dot(listed, kite)]).deepEquals([true, true]);

    final marked = await hermes.markAllRead();
    check(marked.notMarked).equals(1);
    check([dot(marked.sessions, ferry), dot(marked.sessions, kite)])
        .deepEquals([false, true]);
    listed = await hermes.sessions();
    check([dot(listed, ferry), dot(listed, kite)]).deepEquals([false, true]);
  });

  test(
    'a session another app started can be marked unread, then read',
    () async {
      await connect();
      final id = hermesServer.seedForeign(title: 'Tide tables');
      bool? dot(HermesSessions listed) =>
          listed.sessions.firstWhere((s) => s.id == id).unread;

      var changed = await hermes.update(
        HermesSessionUpdate(id: id, unread: true),
      );
      check(dot(changed)).equals(true);
      check(dot(await hermes.sessions())).equals(true);

      changed = await hermes.update(HermesSessionUpdate(id: id, unread: false));
      check(dot(changed)).equals(false);
      check(dot(await hermes.sessions())).equals(false);
    },
  );
}
