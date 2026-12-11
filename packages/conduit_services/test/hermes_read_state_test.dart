@TestOn('vm')
library;

import 'dart:io';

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
    expect([dot(listed, ferry), dot(listed, kite)], [true, true]);

    final marked = await hermes.markAllRead();
    expect(marked.notMarked, 1);
    expect([
      dot(marked.sessions, ferry),
      dot(marked.sessions, kite),
    ], [false, true]);
    listed = await hermes.sessions();
    expect([dot(listed, ferry), dot(listed, kite)], [false, true]);
  });
}
