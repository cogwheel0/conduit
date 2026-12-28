@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';

/// Ids a window could send for files it held for Hermes: the shape
/// `/hermes-files` answers with.
const _heldId = 'hermes-local:held-0011223344556677';

final class _Hermes extends HermesConfigController {
  _Hermes(this.mode);

  final HermesBackendMode mode;

  @override
  HermesConfig build() => HermesConfig(enabled: true, mode: mode);
}

/// A Hermes chat's files from this computer: held here, never sent to Open
/// WebUI or any model but a Hermes agent, and handed to a Hermes turn as
/// the phone's own files are.
void main() {
  group('held for the gateway', () {
    late HermesBackendService current;
    late ProviderContainer container;
    late HermesFilesService files;

    HermesBackendService gateway(String address) {
      final service = HermesDesktopApiService(
        config: HermesConfig(
          enabled: true,
          baseUrl: address,
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: HermesDesktopAuthKind.legacyToken,
          desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
        ),
      );
      addTearDown(service.close);
      return service;
    }

    HermesBackendService gateway2() => gateway('http://127.0.0.1:10');

    void start({
      HermesBackendMode mode = HermesBackendMode.desktopGateway,
      bool uploads = true,
    }) {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      current = gateway('http://127.0.0.1:9');
      container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWith((ref) => current),
          hermesConfigProvider.overrideWith(() => _Hermes(mode)),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => HermesCapabilities.fromJson({
              'desktop_gateway': true,
              'desktop_uploads': uploads,
            }),
          ),
        ],
      );
      addTearDown(container.dispose);
      files = HermesFilesService(container);
      addTearDown(files.dispose);
    }

    /// The files held in [folder], without its lock file.
    List<String> heldIn(Directory folder) => [
      for (final entry in folder.listSync())
        if (!entry.path.endsWith('.owner')) entry.path,
    ];

    Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));

    test('a document and an image go to the turn as the phone sends them: '
        'a file read here, and a data URL', () async {
      start();
      final note = await files.hold(
        name: 'harbour-notes.txt',
        bytes: bytes('Tides turn at six.'),
        contentType: 'text/plain',
      );
      final picture = await files.hold(
        name: 'Pasted image.png',
        bytes: Uint8List.fromList(const [0x89, 0x50, 0x4e, 0x47, 1, 2]),
        contentType: 'image/png',
      );
      expect(HermesFilesService.holds(note.id), isTrue);
      expect(HermesFilesService.holds(picture.id), isTrue);
      expect(note.size, 18);

      final turn = await files.forTurn(<String>[note.id, picture.id]);
      expect(turn.attachmentIds.first, note.id);
      expect(
        turn.attachmentIds.last,
        'data:image/png;base64,${base64Encode(const [0x89, 0x50, 0x4e, 0x47, 1, 2])}',
      );
      final document = turn.states.first;
      expect(document.fileId, note.id);
      expect(document.fileName, 'harbour-notes.txt');
      expect(document.isImage, isFalse);
      expect(await document.file.readAsString(), 'Tides turn at six.');
      expect(turn.states.last.fileName, 'Pasted image.png');
      expect(turn.states.last.isImage, isTrue);

      // Gone once the message has them.
      await files.release(<String>[note.id, picture.id]);
      await expectLater(
        files.forTurn(<String>[note.id]),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.notFound,
          ),
        ),
      );
    });

    test('what a run that crashed left goes as the next one starts, and a '
        'file held now is still sent', () async {
      start();
      final root = await Directory.systemTemp.createTemp('hermes-leftovers-');
      addTearDown(() => root.delete(recursive: true));
      final left = Directory('${root.path}/conduit-hermes-files-ended')
        ..createSync();
      File('${left.path}/.owner').createSync();
      File('${left.path}/0a1b').writeAsStringSync('Herons at dawn.');
      final service = HermesFilesService(container, root: root);
      addTearDown(service.dispose);
      await service.sweepLeftovers();
      expect(root.listSync(), isEmpty);

      final note = await service.hold(name: 'a.txt', bytes: bytes('words'));
      final other = HermesFilesService(container, root: root);
      addTearDown(other.dispose);
      await other.sweepLeftovers();
      final turn = await service.forTurn(<String>[note.id]);
      expect(await turn.states.single.file.readAsString(), 'words');
      await service.dispose();
      expect(root.listSync(), isEmpty);
    });

    test('nothing is held where the connection takes no files', () async {
      start(uploads: false);
      await expectLater(
        files.hold(name: 'a.txt', bytes: bytes('words')),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.invalidParams,
          ),
        ),
      );
    });

    test('nothing is held for the API server', () async {
      start(mode: HermesBackendMode.responsesApi);
      await expectLater(
        files.hold(name: 'a.txt', bytes: bytes('words')),
        throwsA(isA<RpcError>()),
      );
    });

    test('the Hermes limits refuse a file before it is held, and say '
        'why', () async {
      start();
      Matcher refused(String refusal, String name, {String? limit}) => throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.invalidParams)
            .having((e) => e.args, 'args', {
              'reason': 'fileRefused',
              'refusal': refusal,
              'name': name,
              'limit': ?limit,
            }),
      );
      await expectLater(
        files.hold(name: 'empty.txt', bytes: Uint8List(0)),
        refused('fileEmpty', 'empty.txt'),
      );
      await expectLater(
        files.hold(
          name: 'big.png',
          bytes: Uint8List(HermesFilesService.largestFile + 1),
          contentType: 'image/png',
        ),
        refused('fileTooLarge', 'big.png', limit: '16'),
      );
      await expectLater(
        files.hold(
          name: 'big.txt',
          bytes: Uint8List(HermesFilesService.largestFile + 1),
        ),
        refused('fileTooLarge', 'big.txt', limit: '16'),
      );
      await expectLater(
        files.hold(name: 'not-a.pdf', bytes: bytes('plain words')),
        refused('fileUnreadable', 'not-a.pdf'),
      );
    });

    test(
      'holds written together share one folder, which dispose removes',
      () async {
        start();
        final both = await Future.wait([
          files.hold(name: 'a.txt', bytes: bytes('one')),
          files.hold(name: 'b.txt', bytes: bytes('two')),
        ]);
        final turn = await files.forTurn([for (final held in both) held.id]);
        final folders = {for (final s in turn.states) s.file.parent.path};
        expect(folders, hasLength(1));
        await files.dispose();
        expect(Directory(folders.single).existsSync(), isFalse);
      },
    );

    test('holds written together keep to the cap', () async {
      start();
      final big = Uint8List(HermesFilesService.largestFile);
      const room =
          HermesFilesService.maxHeldBytes ~/ HermesFilesService.largestFile;
      final held = await Future.wait([
        for (var i = 0; i <= room; i++)
          files
              .hold(name: 'chart-$i.bin', bytes: big)
              .then((_) => true, onError: (Object _) => false),
      ]);
      expect(held.where((ok) => ok), hasLength(room));
    });

    test('a hold still being written when the service stops is refused, '
        'and its file goes', () async {
      start();
      final gateway = await files.requireGateway();
      final pending = files.hold(
        name: 'a.txt',
        bytes: bytes('words'),
        gateway: gateway,
      );
      final refused = expectLater(
        pending,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.daemonUnavailable,
          ),
        ),
      );
      await files.dispose();
      await refused;
    });

    test(
      'a hold begun on one connection is not kept once another is in use',
      () async {
        start();
        final gateway = await files.requireGateway();
        final pending = files.hold(
          name: 'a.txt',
          bytes: bytes('words'),
          gateway: gateway,
        );
        current = gateway2();
        container.invalidate(hermesApiServiceProvider);
        await expectLater(pending, throwsA(isA<RpcError>()));
        // Nothing was left behind for it.
        final kept = await files.hold(name: 'b.txt', bytes: bytes('more'));
        final turn = await files.forTurn([kept.id]);
        expect(heldIn(turn.states.single.file.parent), [
          turn.states.single.file.path,
        ]);
      },
    );

    test('an image read while another connection comes into use is not '
        'handed to the turn', () async {
      start();
      final picture = await files.hold(
        name: 'Pasted image.png',
        bytes: Uint8List.fromList(const [0x89, 0x50, 0x4e, 0x47, 1, 2]),
        contentType: 'image/png',
      );
      final turn = files.forTurn([picture.id]);
      current = gateway2();
      container.invalidate(hermesApiServiceProvider);
      await expectLater(turn, throwsA(isA<RpcError>()));
    });

    test(
      'a client built again for the same connection keeps its files',
      () async {
        start();
        final note = await files.hold(name: 'a.txt', bytes: bytes('words'));
        current = gateway('http://127.0.0.1:9');
        container.invalidate(hermesApiServiceProvider);
        final turn = await files.forTurn([note.id]);
        expect(turn.states.single.fileName, 'a.txt');
        expect(turn.hermesConnection, hermesConnectionIdentity(current.config));
      },
    );

    test("another connection's held files go once a file is held on this "
        'one', () async {
      start();
      final old = await files.hold(name: 'a.txt', bytes: bytes('words'));
      final oldFile = (await files.forTurn([old.id])).states.single.file;
      current = gateway2();
      container.invalidate(hermesApiServiceProvider);
      await files.hold(name: 'b.txt', bytes: bytes('more'));
      expect(oldFile.existsSync(), isFalse);
      await expectLater(
        files.forTurn([old.id]),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.notFound,
          ),
        ),
      );
    });

    test(
      'a newer try of a file lets the older copy go before it answers',
      () async {
        start();
        final first = await files.hold(
          name: 'a.txt',
          bytes: bytes('words'),
          key: 'tide-table',
          sequence: 1,
        );
        final firstFile = (await files.forTurn([first.id])).states.single.file;
        final again = await files.hold(
          name: 'a.txt',
          bytes: bytes('words'),
          key: 'tide-table',
          sequence: 2,
        );
        expect(firstFile.existsSync(), isFalse);
        await expectLater(files.forTurn([first.id]), throwsA(isA<RpcError>()));
        expect((await files.forTurn([again.id])).states, hasLength(1));
      },
    );

    test('an older try arriving after a newer one is not kept', () async {
      start();
      final newer = await files.hold(
        name: 'a.txt',
        bytes: bytes('words'),
        key: 'tide-table',
        sequence: 2,
      );
      await expectLater(
        files.hold(
          name: 'a.txt',
          bytes: bytes('words'),
          key: 'tide-table',
          sequence: 1,
        ),
        throwsA(isA<RpcError>()),
      );
      final turn = await files.forTurn([newer.id]);
      expect(heldIn(turn.states.single.file.parent), [
        turn.states.single.file.path,
      ]);
    });

    test('a file tried again at a full cap replaces its own copy', () async {
      start();
      final gateway = await files.requireGateway();
      final big = Uint8List(HermesFilesService.largestFile);
      const room =
          HermesFilesService.maxHeldBytes ~/ HermesFilesService.largestFile;
      for (var i = 0; i < room; i++) {
        await files.hold(
          name: 'chart-$i.bin',
          bytes: big,
          gateway: gateway,
          key: 'chart-$i',
          sequence: 1,
        );
      }
      final again = await files.hold(
        name: 'chart-0.bin',
        bytes: big,
        gateway: gateway,
        key: 'chart-0',
        sequence: 2,
      );
      expect((await files.forTurn([again.id])).states, hasLength(1));
      // Another file still does not fit.
      await expectLater(
        files.hold(name: 'x.bin', bytes: big, gateway: gateway, key: 'x'),
        throwsA(isA<RpcError>()),
      );
    });

    test(
      'a copy that cannot be deleted keeps its room at a full cap',
      () async {
        start();
        final gateway = await files.requireGateway();
        final big = Uint8List(HermesFilesService.largestFile);
        const room =
            HermesFilesService.maxHeldBytes ~/ HermesFilesService.largestFile;
        final held = [
          for (var i = 0; i < room; i++)
            await files.hold(
              name: 'chart-$i.bin',
              bytes: big,
              gateway: gateway,
              key: 'chart-$i',
              sequence: 1,
            ),
        ];
        // The first copy's path becomes a folder with something in it, which
        // a file's deletion cannot remove.
        final stuck = (await files.forTurn([held.first.id])).states.single.file;
        final folder = stuck.parent;
        stuck.deleteSync();
        Directory(stuck.path).createSync();
        File('${stuck.path}${Platform.pathSeparator}inside')
            .writeAsBytesSync([1]);
        final before = folder.listSync().length;
        await expectLater(
          files.hold(
            name: 'chart-0.bin',
            bytes: big,
            gateway: gateway,
            key: 'chart-0',
            sequence: 2,
          ),
          throwsA(isA<RpcError>()),
        );
        expect(folder.listSync(), hasLength(before));
      },
    );

    test(
      'an older try arriving after the newer copy was sent is not kept',
      () async {
        start();
        final newer = await files.hold(
          name: 'a.txt',
          bytes: bytes('words'),
          key: 'tide-table',
          sequence: 2,
        );
        final folder = (await files.forTurn([newer.id]))
            .states
            .single
            .file
            .parent;
        // The copy's file is gone before the older try is asked.
        await files.release([newer.id]);
        await expectLater(
          files.hold(
            name: 'a.txt',
            bytes: bytes('words'),
            key: 'tide-table',
            sequence: 1,
          ),
          throwsA(isA<RpcError>()),
        );
        expect(heldIn(folder), isEmpty);
      },
    );

    test(
      'a hold for a connection gone while it waits touches nothing of the next',
      () async {
        start();
        final first = await files.requireGateway();
        // The first connection's hold stops at its first wait: its next steps
        // are kept back until the next connection has held its own copy.
        final kept = <void Function()>[];
        var keeping = true;
        final stale = runZoned(
          () => files.hold(
            name: 'a.txt',
            bytes: bytes('words'),
            gateway: first,
            key: 'tide-table',
            sequence: 1,
          ),
          zoneSpecification: ZoneSpecification(
            scheduleMicrotask: (self, parent, zone, f) => keeping
                ? kept.add(() => parent.scheduleMicrotask(zone, f))
                : parent.scheduleMicrotask(zone, f),
          ),
        );
        current = gateway2();
        container.invalidate(hermesApiServiceProvider);
        final newer = await files.hold(
          name: 'a.txt',
          bytes: bytes('words'),
          key: 'tide-table',
          sequence: 2,
        );
        keeping = false;
        for (final step in kept) {
          step();
        }
        await expectLater(
          stale,
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.sessionExpired,
            ),
          ),
        );
        expect((await files.forTurn([newer.id])).states, hasLength(1));
        // The next connection's newest try still stands.
        await expectLater(
          files.hold(
            name: 'a.txt',
            bytes: bytes('words'),
            key: 'tide-table',
            sequence: 1,
          ),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.conflict,
            ),
          ),
        );
      },
    );

    test(
      'a changed connection is refused without saying which it was',
      () async {
        start();
        final note = await files.hold(name: 'a.txt', bytes: bytes('words'));
        current = gateway2();
        container.invalidate(hermesApiServiceProvider);
        await expectLater(
          files.forTurn([note.id]),
          throwsA(
            isA<RpcError>()
                .having((e) => e.args, 'args', isEmpty)
                .having(
                  (e) => e.toString(),
                  'text',
                  isNot(contains('127.0.0.1')),
                ),
          ),
        );
      },
    );

    test('bodies are read no more than the cap at once', () {
      start();
      const room =
          HermesFilesService.maxHeldBytes ~/ HermesFilesService.largestFile;
      for (var i = 0; i < room; i++) {
        expect(files.startRead(HermesFilesService.largestFile), isTrue);
      }
      expect(files.startRead(HermesFilesService.largestFile), isFalse);
      files.endRead(HermesFilesService.largestFile);
      expect(files.startRead(HermesFilesService.largestFile), isTrue);
    });

    test('a file let go counts until it is deleted', () async {
      start();
      final gateway = await files.requireGateway();
      final big = Uint8List(HermesFilesService.largestFile);
      const room =
          HermesFilesService.maxHeldBytes ~/ HermesFilesService.largestFile;
      final held = [
        for (var i = 0; i < room; i++)
          await files.hold(name: 'chart-$i.bin', bytes: big, gateway: gateway),
      ];
      unawaited(files.release([held.first.id]));
      // Asked before the deletion has finished: the space is not free yet.
      await expectLater(
        files.hold(name: 'chart-x.bin', bytes: big, gateway: gateway),
        throwsA(isA<RpcError>()),
      );
    });

    test('a turn is told the connection its held files go through', () async {
      start();
      final note = await files.hold(name: 'a.txt', bytes: bytes('words'));
      final turn = await files.forTurn([note.id]);
      expect(turn.hermesConnection, hermesConnectionIdentity(current.config));
    });

    test('a file held for one connection is not sent over the next', () async {
      start();
      final note = await files.hold(name: 'a.txt', bytes: bytes('words'));
      current = gateway('http://127.0.0.1:10');
      container.invalidate(hermesApiServiceProvider);
      await expectLater(
        files.forTurn(<String>[note.id]),
        throwsA(isA<RpcError>()),
      );
    });
  });

  group('never to another model', () {
    late Directory temporary;
    late CoreRuntime runtime;
    late ScriptedOpenAi provider;
    late TurnsService turns;
    late String model;

    setUpAll(() async {
      temporary = Directory.systemTemp.createTempSync('hermes-files-test');
      addTearDown(() => temporary.deleteSync(recursive: true));
      runtime = await startTestCore(temporary);
      addTearDown(runtime.dispose);
      provider = await ScriptedOpenAi.start();
      addTearDown(provider.close);
      final direct = DirectService(runtime.container);
      await direct.setPreferred(preferred: true);
      await direct.setHistory(localOnly: true);
      final saved = await direct.save(
        DirectConnectionEdit(
          name: 'Scripted',
          kind: DirectKind.openai,
          baseUrl: provider.baseUrl,
          manualModelIds: const <String>['scripted-model'],
        ),
      );
      model = DirectModelId.encode(
        saved.connections.single.id,
        'scripted-model',
      );
      turns = TurnsService(runtime.container, EventBus());
      addTearDown(turns.dispose);
    });

    test('a turn to any model but a Hermes agent that names a file held for '
        'Hermes is refused before anything is sent', () async {
      await expectLater(
        turns.send(
          SendTurn(
            model: model,
            text: 'Summarise the notes',
            fileIds: const <String>[_heldId],
          ),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.invalidParams,
          ),
        ),
      );
      expect(provider.requests, isEmpty);
    });

    test(
      'a file held for Hermes never goes into a chat stored on a server',
      () async {
        await expectLater(
          turns.send(
            const SendTurn(
              chatId: 'owui-chat-1',
              model: 'hermes:agent:default',
              text: 'What does the chart show?',
              fileIds: <String>[_heldId],
            ),
          ),
          throwsA(
            isA<RpcError>().having(
              (e) => e.debugMessage,
              'debugMessage',
              contains('only to a Hermes chat'),
            ),
          ),
        );
      },
    );

    test("Open WebUI's queue takes no file held for Hermes", () {
      expect(
        () => turns.queueAdd(
          const QueueAdd(
            chatId: 'chat-1',
            text: 'Then this',
            fileIds: <String>[_heldId],
          ),
        ),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.invalidParams)
              .having(
                (e) => e.debugMessage,
                'debugMessage',
                contains('Hermes'),
              ),
        ),
      );
    });
  });
}
