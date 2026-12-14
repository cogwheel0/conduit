@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduitd/conduitd.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:test/test.dart';
import 'package:web_socket_channel/io.dart';

import 'support/lines_sink.dart';
import 'support/null_sink.dart';
import 'support/runtime.dart';

/// 43+ chars, as [BootstrapConfig] requires.
const String _token = 'cJkVQ1mEo3nT7pZs9YbXwF2gH5LdRaUvNi0KqMtBxCe';
const String _wrongToken = 'ZZZZZ1mEo3nT7pZs9YbXwF2gH5LdRaUvNi0KqMtBxCe';
final String _masterKey = base64.encode(List<int>.filled(32, 7));

void main() {
  late Directory tempDir;
  late DaemonServer server;
  late int port;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('conduitd_test');
    server = DaemonServer(
      config: BootstrapConfig(
        sessionToken: _token,
        masterKey: _masterKey,
        userDataDir: tempDir.path,
      ),
      directories: DaemonDirectories.create(tempDir.path),
      daemonVersion: '0.0.0-test',
      // Silence the log; a failing test should print expectations, not noise.
      log: DaemonLog(level: 'error', sink: NullSink()),
    );
    port = await server.start();
  });

  tearDown(() async {
    await server.stop();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  /// Opens an authenticated RPC peer the way the renderer does.
  Future<json_rpc.Peer> connect({
    String token = _token,
    String origin = kConduitAppOrigin,
  }) async {
    final socket = IOWebSocketChannel.connect(
      Uri.parse('ws://127.0.0.1:$port${ConduitHttpRoutes.rpc}'),
      protocols: buildSubprotocols(token),
      headers: <String, dynamic>{'Origin': origin},
    );
    await socket.ready;
    final peer = json_rpc.Peer(socket.cast<String>());
    unawaited(peer.listen());
    return peer;
  }

  Future<HandshakeResponse> handshake(
    json_rpc.Peer peer, {
    String version = kConduitProtocolVersion,
    String locale = 'en',
  }) => callTyped<HandshakeResponse>(
    peer,
    ConduitMethods.systemHandshake,
    params: HandshakeRequest(
      protocolVersion: version,
      clientName: 'test',
      clientVersion: '0.0.0',
      windowKind: WindowKind.headless,
      locale: locale,
    ).toJson(),
    decodeResult: HandshakeResponse.fromJson,
  );

  group('an exported backup', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('conduitd_backup'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('is in place only once it is delivered', () async {
      final target = File('${dir.path}/chats.json')
        ..writeAsStringSync('the backup from before');
      final sink = BackupFileSink(target);
      await sink.write('[]\n');
      await sink.commit();
      // Core's last check after commit stops it: nothing is delivered.
      await sink.abort();
      expect(target.readAsStringSync(), 'the backup from before');
      expect(dir.listSync(), hasLength(1));

      final next = BackupFileSink(target);
      await next.write('[]\n');
      await next.commit();
      next.publish();
      expect(target.readAsStringSync(), '[]\n');
      expect(dir.listSync(), hasLength(1));
    });
  });

  test(
    'Chat Data Controls are localized and inert without an account',
    () async {
      server.attachCore(await startTestRuntime(tempDir));
      final peer = await connect();
      addTearDown(peer.close);
      registerEventSink(peer, onEvent: (_) {});
      await handshake(peer, locale: 'de');
      const id = 'chat-data-controls';
      final page = await callTyped(
        peer,
        ConduitMethods.settingsPagesOpen,
        params: const SettingsPageOpen(
          pageId: id,
          platform: SettingsPlatform.ios,
          kinds: [],
        ).toJson(),
        decodeResult: SettingsPage.fromJson,
      );
      expect(page.title, CoreStrings.of('de').chatDataControlsTitle);
      expect(page.sections.single.rows.single.kind, SettingsRowKind.info);
      final answer = await callTyped(
        peer,
        ConduitMethods.settingsPagesAct,
        params: const SettingsPageAct(
          pageId: id,
          rowId: 'chat-data.delete',
        ).toJson(),
        decodeResult: SettingsPage.fromJson,
      );
      expect(answer, page);
    },
  );

  test(
    'Settings pages follow each window and the shared language until leave',
    () async {
      server.attachCore(await startTestRuntime(tempDir));
      final first = await connect();
      final second = await connect();
      addTearDown(first.close);
      addTearDown(second.close);
      final seen = <SettingsPage>[];
      for (final peer in [first, second]) {
        registerEventSink(
          peer,
          onEvent: (event) {
            if (event.event == ConduitEvents.settingsPagesChanged &&
                peer == second) {
              seen.add(SettingsPage.fromJson(event.payload));
            }
          },
        );
        final hello = await handshake(
          peer,
          locale: peer == first ? 'de-DE' : 'fr-FR',
        );
        expect(
          hello.capabilities.notOffered,
          isNot(contains(HostNamespace.settingsPages)),
        );
        await peer.sendRequest(
          ConduitMethods.eventsSubscribe,
          const EventSubscription(events: [ConduitEvents.settingsPagesChanged])
              .toJson(),
        );
      }

      const id = 'message-actions';
      Future<SettingsPage> open(json_rpc.Peer peer) => callTyped(
        peer,
        ConduitMethods.settingsPagesOpen,
        params: const SettingsPageOpen(
          pageId: id,
          platform: SettingsPlatform.ios,
          kinds: [SettingsRowKind.toggle],
        ).toJson(),
        decodeResult: SettingsPage.fromJson,
      );
      final german = CoreStrings.of('de').messageActionsTitle;
      final french = CoreStrings.of('fr').messageActionsTitle;
      expect((await open(first)).title, german);
      expect((await open(second)).title, french);
      Future<void> flush() async {
        await second.sendRequest(ConduitMethods.systemPing);
      }

      Future<void> language(AppPreferencesPatch patch) async {
        await first.sendRequest(ConduitMethods.settingsSetApp, patch.toJson());
        await flush();
      }

      await language(const AppPreferencesPatch(localeCode: 'zh-Hant'));
      expect(seen.single.title, CoreStrings.of('zh_Hant').messageActionsTitle);
      await language(const AppPreferencesPatch(clearLocaleCode: true));
      expect(seen.last.title, french);
      final changed = await callTyped(
        first,
        ConduitMethods.settingsPagesAct,
        params: const SettingsPageAct(
          pageId: id,
          rowId: 'message-actions-automatic',
          value: SettingsValue(flag: false),
        ).toJson(),
        decodeResult: SettingsPage.fromJson,
      );
      expect(changed.title, german);
      await flush();
      expect(seen.last.sections.first.rows.first.value?.flag, isFalse);
      seen.clear();
      await first.sendRequest(
        ConduitMethods.settingsSet,
        const AppSettingsPatch(inlineMessageActions: ['copy']).toJson(),
      );
      await flush();
      expect(
        seen.single.sections
            .expand((s) => s.rows)
            .any((r) => r.id.endsWith(':copy') && r.value?.flag == true),
        isTrue,
      );
      await second.sendRequest(
        ConduitMethods.settingsPagesLeave,
        const SettingsPageRef(pageId: id).toJson(),
      );
      seen.clear();
      await language(const AppPreferencesPatch(localeCode: 'de'));
      expect(seen, isEmpty);
      expect((await open(second)).title, german);
    },
  );

  test('two windows receive the current preference pages across both settings APIs', () async {
    server.attachCore(await startTestRuntime(tempDir));
    final actor = await connect();
    final watcher = await connect();
    addTearDown(actor.close);
    addTearDown(watcher.close);
    // Recorded per window and checked after each call: the sink drops what
    // its callback throws, so an expect inside it would never fail the test.
    final seen = <SettingsPage>[];
    final actorSaw = <SettingsPage>[];
    for (final peer in [actor, watcher]) {
      registerEventSink(
        peer,
        onEvent: (event) {
          if (event.event == ConduitEvents.settingsPagesChanged) {
            (identical(peer, watcher) ? seen : actorSaw).add(
              SettingsPage.fromJson(event.payload),
            );
          }
        },
      );
      await handshake(peer);
      await peer.sendRequest(
        ConduitMethods.eventsSubscribe,
        const EventSubscription(events: [ConduitEvents.settingsPagesChanged])
            .toJson(),
      );
    }
    for (final (id, row, value) in [
      ('privacy', 'temporary-chat-default', const SettingsValue(flag: true)),
      ('data', 'advanced-features', const SettingsValue(flag: true)),
      ('accessibility', 'reduce-motion', const SettingsValue(flag: true)),
      ('appearance', 'theme-light', const SettingsValue(text: 'dark')),
    ]) {
      for (final peer in [actor, watcher]) {
        final page = await callTyped(
          peer,
          ConduitMethods.settingsPagesOpen,
          params: SettingsPageOpen(
            pageId: id,
            platform: SettingsPlatform.android,
            kinds: SettingsRowKind.values,
          ).toJson(),
          decodeResult: SettingsPage.fromJson,
        );
        expect(page.id, id);
        if (id == 'data') {
          expect(page.sections.first.rows.single.kind, SettingsRowKind.info);
        }
      }
      final answer = await callTyped(
        actor,
        ConduitMethods.settingsPagesAct,
        params: SettingsPageAct(pageId: id, rowId: row, value: value).toJson(),
        decodeResult: SettingsPage.fromJson,
      );
      await watcher.sendRequest(ConduitMethods.systemPing);
      await actor.sendRequest(ConduitMethods.systemPing);
      expect(seen, [answer], reason: id);
      expect(actorSaw, isEmpty, reason: id);
      expect(
        answer.sections
            .expand((s) => s.rows)
            .firstWhere((r) => r.id == row)
            .value,
        value,
      );
      seen.clear();
    }
    final saved = await callTyped(
      actor,
      ConduitMethods.settingsGetApp,
      decodeResult: AppPreferences.fromJson,
    );
    expect(saved.themeMode, AppThemeMode.dark);
    await actor.sendRequest(
      ConduitMethods.settingsSetApp,
      const AppPreferencesPatch(
        themeMode: AppThemeMode.light,
        themePaletteId: 'claude',
      ).toJson(),
    );
    await watcher.sendRequest(ConduitMethods.systemPing);
    await actor.sendRequest(ConduitMethods.systemPing);
    // Not a page act, so both open Appearance pages hear of it.
    for (final pages in [seen, actorSaw]) {
      expect(pages.single.sections.first.rows.single.value?.text, 'light');
      expect(pages.single.sections[1].rows.first.value?.text, 'claude');
    }
  });

  group('auth gate', () {
    test('rejects an RPC socket with no Origin header', () async {
      // shelf_web_socket only checks Origin when it is present, so the
      // daemon must reject a missing one itself. A local process that is not
      // the renderer would otherwise walk straight in.
      final socket = IOWebSocketChannel.connect(
        Uri.parse('ws://127.0.0.1:$port${ConduitHttpRoutes.rpc}'),
        protocols: buildSubprotocols(_token),
      );
      await expectLater(socket.ready, throwsA(isA<Exception>()));
    });

    test('rejects an RPC socket from a foreign origin', () async {
      final socket = IOWebSocketChannel.connect(
        Uri.parse('ws://127.0.0.1:$port${ConduitHttpRoutes.rpc}'),
        protocols: buildSubprotocols(_token),
        headers: <String, dynamic>{'Origin': 'https://evil.example'},
      );
      await expectLater(socket.ready, throwsA(isA<Exception>()));
    });

    test('rejects an RPC socket with no token', () async {
      final socket = IOWebSocketChannel.connect(
        Uri.parse('ws://127.0.0.1:$port${ConduitHttpRoutes.rpc}'),
        protocols: <String>[kConduitSubprotocol],
        headers: <String, dynamic>{'Origin': kConduitAppOrigin},
      );
      await expectLater(socket.ready, throwsA(isA<Exception>()));
    });

    test('rejects an RPC socket with the wrong token', () async {
      final socket = IOWebSocketChannel.connect(
        Uri.parse('ws://127.0.0.1:$port${ConduitHttpRoutes.rpc}'),
        protocols: buildSubprotocols(_wrongToken),
        headers: <String, dynamic>{'Origin': kConduitAppOrigin},
      );
      await expectLater(socket.ready, throwsA(isA<Exception>()));
    });

    test('echoes only the version tag as the negotiated subprotocol', () async {
      final socket = IOWebSocketChannel.connect(
        Uri.parse('ws://127.0.0.1:$port${ConduitHttpRoutes.rpc}'),
        protocols: buildSubprotocols(_token),
        headers: <String, dynamic>{'Origin': kConduitAppOrigin},
      );
      await socket.ready;
      // The token must never come back in a response header.
      expect(socket.protocol, negotiatedSubprotocol);
      await socket.sink.close();
    });

    test('HTTP endpoints require a bearer token', () async {
      final client = HttpClient();
      addTearDown(client.close);

      final anonymous = await (await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/health'),
      )).close();
      expect(anonymous.statusCode, HttpStatus.unauthorized);

      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/health'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      final authorized = await request.close();
      expect(authorized.statusCode, HttpStatus.ok);
      final body = jsonDecode(
        await authorized.transform(utf8.decoder).join(),
      ) as Map<String, dynamic>;
      expect(body['ok'], isTrue);
      expect(body['protocolVersion'], kConduitProtocolVersion);
    });

    test('a file needs the token, like every HTTP endpoint', () async {
      // The route the desktop app reads attachments from, with the token;
      // anything else on this machine gets nothing.
      final client = HttpClient();
      addTearDown(client.close);
      final anonymous = await client.getUrl(
        Uri.parse(
          'http://127.0.0.1:$port${ConduitHttpRoutes.file('s1', 'f1')}',
        ),
      );
      expect((await anonymous.close()).statusCode, HttpStatus.unauthorized);

      // With it, still nothing for a server that is not the active one --
      // here there is none at all.
      final authorised = await client.getUrl(
        Uri.parse(
          'http://127.0.0.1:$port${ConduitHttpRoutes.file('s1', 'f1')}',
        ),
      );
      authorised.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      final response = await authorised.close();
      await response.drain<void>();
      expect(response.statusCode, isNot(HttpStatus.ok));
    });

    test('speech and transcription need the token too', () async {
      // `<audio src=/tts/...>` and the dictation upload.
      final client = HttpClient();
      addTearDown(client.close);
      final speech = Uri.parse(
        'http://127.0.0.1:$port${ConduitHttpRoutes.tts('tts-1')}',
      );
      final transcribe = Uri.parse(
        'http://127.0.0.1:$port${ConduitHttpRoutes.transcribe}',
      );
      expect(
        (await (await client.getUrl(speech)).close()).statusCode,
        HttpStatus.unauthorized,
      );
      expect(
        (await (await client.postUrl(transcribe)).close()).statusCode,
        HttpStatus.unauthorized,
      );

      final unknown = await client.getUrl(speech);
      unknown.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      final response = await unknown.close();
      await response.drain<void>();
      expect(response.statusCode, isNot(HttpStatus.ok));

      // A saved recording (Export, transcribing it on this computer).
      final recording = Uri.parse(
        'http://127.0.0.1:$port${ConduitHttpRoutes.recording('rec-1')}',
      );
      expect(
        (await (await client.getUrl(recording)).close()).statusCode,
        HttpStatus.unauthorized,
      );
      final missing = await client.getUrl(recording);
      missing.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      final answer = await missing.close();
      await answer.drain<void>();
      expect(answer.statusCode, isNot(HttpStatus.ok));
    });

    test('HTTP endpoints reject a wrong bearer token', () async {
      final client = HttpClient();
      addTearDown(client.close);
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/health'),
      );
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer $_wrongToken',
      );
      expect((await request.close()).statusCode, HttpStatus.unauthorized);
    });
  });

  group('system.*', () {
    test('handshake reports paths, platform and protocol version', () async {
      final peer = await connect();
      addTearDown(peer.close);

      final response = await handshake(peer);
      expect(response.protocolVersion, kConduitProtocolVersion);
      expect(response.daemonVersion, '0.0.0-test');
      expect(response.sessionId, isNotEmpty);
      expect(response.paths.userData, tempDir.path);
      expect(response.platform, isNotEmpty);
      // No core yet, so nobody knows; it is not claimed. A fresh core's
      // answer is checked in servers_rpc_test.dart.
      expect(response.needsOnboarding, isFalse);
      expect(response.capabilities, Capabilities.none);
    });

    test('a version mismatch is refused, not negotiated', () async {
      final peer = await connect();
      addTearDown(peer.close);

      await expectLater(
        handshake(peer, version: '0.9.9'),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.protocolVersionMismatch,
          ),
        ),
      );
    });

    test('other methods are refused before the handshake', () async {
      final peer = await connect();
      addTearDown(peer.close);

      await expectLater(
        callTyped<PongResult>(
          peer,
          ConduitMethods.systemPing,
          decodeResult: PongResult.fromJson,
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.protocolViolation,
          ),
        ),
      );
    });

    test('ping returns uptime and clock', () async {
      final peer = await connect();
      addTearDown(peer.close);
      await handshake(peer);

      final pong = await callTyped<PongResult>(
        peer,
        ConduitMethods.systemPing,
        decodeResult: PongResult.fromJson,
      );
      expect(pong.uptimeMs, greaterThanOrEqualTo(0));
      expect(
        pong.serverTimeMs,
        greaterThan(DateTime.utc(2020).millisecondsSinceEpoch),
      );
    });

    test('exportDiagnostics writes a file that actually exists', () async {
      final peer = await connect();
      addTearDown(peer.close);
      await handshake(peer);

      final export = await callTyped<DiagnosticsExport>(
        peer,
        ConduitMethods.systemExportDiagnostics,
        decodeResult: DiagnosticsExport.fromJson,
      );
      expect(File(export.path).existsSync(), isTrue);
      expect(export.sizeBytes, greaterThan(0));
    });

    test(
      'an unknown method is a typo; a reserved one is a missing feature',
      () async {
        final peer = await connect();
        addTearDown(peer.close);
        await handshake(peer);

        await expectLater(
          callVoid(peer, 'bogus.method'),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.methodNotFound,
            ),
          ),
        );
        await expectLater(
          callVoid(peer, 'voice.transcribe'),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.unsupported,
            ),
          ),
        );
      },
    );

    test('shutdown replies before the socket goes away', () async {
      final peer = await connect();
      await handshake(peer);

      final result = await callTyped<ShutdownResult>(
        peer,
        ConduitMethods.systemShutdown,
        decodeResult: ShutdownResult.fromJson,
      );
      expect(result.flushed, isTrue);
      await server.onStopped;
    });

    test(
      'shutdown and a closed stdin stop the daemon once, the same way',
      () async {
        // Its own daemon, to read its log.
        final dir = await Directory.systemTemp.createTemp('conduitd_stop');
        addTearDown(() => dir.deleteSync(recursive: true));
        final lines = LinesSink();
        // The services log through the core's logger, which the daemon
        // sends to its own log.
        final log = DaemonLog(sink: lines);
        DebugLogger.sink = DaemonLogSink(log);
        addTearDown(() => DebugLogger.sink = const NullLogSink());
        final own = DaemonServer(
          config: BootstrapConfig(
            sessionToken: _token,
            masterKey: _masterKey,
            userDataDir: dir.path,
          ),
          directories: DaemonDirectories.create(dir.path),
          daemonVersion: '0.0.0-test',
          log: log,
        );
        final ownPort = await own.start();
        final socket = IOWebSocketChannel.connect(
          Uri.parse('ws://127.0.0.1:$ownPort${ConduitHttpRoutes.rpc}'),
          protocols: buildSubprotocols(_token),
          headers: <String, dynamic>{'Origin': kConduitAppOrigin},
        );
        await socket.ready;
        final peer = json_rpc.Peer(socket.cast<String>());
        unawaited(peer.listen());
        await handshake(peer);

        // What the app does: ask for a shutdown, then close stdin at once.
        final reply = callTyped<ShutdownResult>(
          peer,
          ConduitMethods.systemShutdown,
          decodeResult: ShutdownResult.fromJson,
        );
        expect((await reply).flushed, isTrue);
        own.requestStop('stdin closed');
        await own.onStopped.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 100));

        expect(
          lines.lines.where((l) => l.contains('stop requested')).length,
          2,
        );
        expect(
          lines.lines.where(
            (l) => l.contains('[info]') && l.contains('shutdown requested'),
          ),
          hasLength(1),
        );
        // Two requests, one stop.
        expect(
          lines.lines.where((l) => l.endsWith('conduitd: stopping')),
          hasLength(1),
        );
        expect(peer.isClosed, isTrue);
      },
    );
  });

  group('diagnostics', () {
    test('an export zips the log and a snapshot, without the bootstrap '
        'secrets', () async {
      final dir = await Directory.systemTemp.createTemp('conduitd_diag_rpc');
      addTearDown(() => dir.deleteSync(recursive: true));
      final directories = DaemonDirectories.create(dir.path);
      final log = DaemonLog(sink: NullSink())
        ..attachFile(RotatingLogFile(Directory(directories.paths.logs)));
      final own = DaemonServer(
        config: BootstrapConfig(
          sessionToken: _token,
          masterKey: _masterKey,
          userDataDir: dir.path,
        ),
        directories: directories,
        daemonVersion: '0.0.0-test',
        log: log,
      );
      addTearDown(own.stop);
      final ownPort = await own.start();
      // A line that should never have been logged, logged anyway.
      log.warn('leaked $_token');

      final socket = IOWebSocketChannel.connect(
        Uri.parse('ws://127.0.0.1:$ownPort${ConduitHttpRoutes.rpc}'),
        protocols: buildSubprotocols(_token),
        headers: <String, dynamic>{'Origin': kConduitAppOrigin},
      );
      await socket.ready;
      final peer = json_rpc.Peer(socket.cast<String>());
      addTearDown(peer.close);
      unawaited(peer.listen());
      await handshake(peer);

      final export = await callTyped<DiagnosticsExport>(
        peer,
        ConduitMethods.systemExportDiagnostics,
        decodeResult: DiagnosticsExport.fromJson,
      );
      final zip = File(export.path);
      expect(zip.parent.path, directories.paths.staging);
      expect(zip.lengthSync(), export.sizeBytes);

      final archive = ZipDecoder().decodeBytes(zip.readAsBytesSync());
      final names = archive.files.map((f) => f.name).toSet();
      expect(names, containsAll(<String>['config.json', 'logs/conduitd.log']));
      final config = jsonDecode(
        utf8.decode(archive.findFile('config.json')!.content),
      ) as Map<String, dynamic>;
      expect(config['daemonVersion'], '0.0.0-test');
      expect(config['protocolVersion'], kConduitProtocolVersion);
      expect((config['core'] as Map)['state'], 'starting');
      final everything = archive.files
          .map((f) => utf8.decode(f.content))
          .join('\n');
      expect(everything, contains('listening on 127.0.0.1'));
      expect(everything, isNot(contains(_token)));
      expect(everything, isNot(contains(_masterKey)));
    });
  });

  group('events', () {
    test('subscription filters by event name and scope', () async {
      final peer = await connect();
      addTearDown(peer.close);
      await handshake(peer);

      final received = <EventEnvelope>[];
      registerEventSink(peer, onEvent: received.add);

      await callTyped<EventSubscription>(
        peer,
        ConduitMethods.eventsSubscribe,
        params: const EventSubscription(
          events: <String>[ConduitEvents.turnDelta, ConduitEvents.syncStatus],
          scopes: <String>['chat_a'],
        ).toJson(),
        decodeResult: EventSubscription.fromJson,
      );

      server.events.publish(
        ConduitEvents.turnDelta,
        scope: 'chat_a',
        payload: <String, dynamic>{'text': 'yes'},
      );
      // Filtered out: right event, wrong scope.
      server.events.publish(ConduitEvents.turnDelta, scope: 'chat_b');
      // Filtered out: not in the requested event set.
      server.events.publish(ConduitEvents.notesChanged);
      // Session-wide events are always delivered when the name matches.
      server.events.publish(ConduitEvents.syncStatus);

      await _settle();

      expect(received.map((e) => e.event).toList(), <String>[
        ConduitEvents.turnDelta,
        ConduitEvents.syncStatus,
      ]);
      expect(received.first.payload['text'], 'yes');
      // The two events the filter left out take no number, so the window
      // sees no gap: a gap would tell it an event had been lost.
      expect(received.map((e) => e.seq).toList(), <int>[1, 2]);
    });

    test('an unknown event name is rejected', () async {
      final peer = await connect();
      addTearDown(peer.close);
      await handshake(peer);

      await expectLater(
        callTyped<EventSubscription>(
          peer,
          ConduitMethods.eventsSubscribe,
          params: const EventSubscription(events: <String>['turn.nope'])
              .toJson(),
          decodeResult: EventSubscription.fromJson,
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.invalidParams,
          ),
        ),
      );
    });

    // EventSubscription has only defaulted fields, so an empty map would
    // decode, and the window's filter would quietly become every event.
    test('positional params are refused, not read as defaults', () async {
      final peer = await connect();
      addTearDown(peer.close);
      await handshake(peer);

      await expectLater(
        peer.sendRequest(ConduitMethods.eventsSubscribe, <Object?>[
          <String>['turn.delta'],
        ]),
        throwsA(
          isA<json_rpc.RpcException>().having(
            (e) => RpcError.fromException(e).code,
            'code',
            ConduitErrorCodes.invalidParams,
          ),
        ),
      );
    });

    test('two windows both receive a broadcast', () async {
      final a = await connect();
      final b = await connect();
      addTearDown(a.close);
      addTearDown(b.close);
      await handshake(a);
      await handshake(b);

      final seenByA = <EventEnvelope>[];
      final seenByB = <EventEnvelope>[];
      registerEventSink(a, onEvent: seenByA.add);
      registerEventSink(b, onEvent: seenByB.add);

      server.events.publish(ConduitEvents.socketHealth);
      await _settle();

      expect(seenByA, hasLength(1));
      expect(seenByB, hasLength(1));
    });

    test('each window numbers its own events without gaps', () async {
      final a = await connect();
      final b = await connect();
      addTearDown(a.close);
      addTearDown(b.close);
      await handshake(a);
      await handshake(b);

      final seenByA = <EventEnvelope>[];
      final seenByB = <EventEnvelope>[];
      registerEventSink(a, onEvent: seenByA.add);
      registerEventSink(b, onEvent: seenByB.add);
      // A watches one chat, B every event of another.
      await callTyped<EventSubscription>(
        a,
        ConduitMethods.eventsSubscribe,
        params: const EventSubscription(scopes: <String>['chat_a']).toJson(),
        decodeResult: EventSubscription.fromJson,
      );
      await callTyped<EventSubscription>(
        b,
        ConduitMethods.eventsSubscribe,
        params: const EventSubscription(scopes: <String>['chat_b']).toJson(),
        decodeResult: EventSubscription.fromJson,
      );

      server.events
        ..publish(ConduitEvents.turnDelta, scope: 'chat_b')
        ..publish(ConduitEvents.turnDelta, scope: 'chat_b')
        ..publish(ConduitEvents.turnDelta, scope: 'chat_a')
        ..publish(ConduitEvents.socketHealth);
      await _settle();

      // B's events are not A's gaps, and the other way round.
      expect(seenByA.map((e) => e.seq).toList(), <int>[1, 2]);
      expect(seenByB.map((e) => e.seq).toList(), <int>[1, 2, 3]);
    });
  });
}

/// Lets queued microtasks and socket frames drain.
Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 150));
