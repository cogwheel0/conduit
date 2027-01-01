import 'dart:async';

import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/machine_id.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('modelTerminalAutoSelectionProvider', () {
    test('applies a default machine saved as Open WebUI 0.13.5 names it, '
        'before the name older servers used', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(modelTerminalAutoSelectionProvider);

      container
          .read(selectedModelProvider.notifier)
          .set(
            Model(
              id: 'code-model',
              name: 'code-model',
              metadata: const {
                'info': {
                  'meta': {'terminalId': 'old-box', 'machineId': 'box'},
                },
              },
            ),
          );
      await _flushMicrotasks();

      expect(container.read(selectedTerminalIdProvider), 'box');
    });

    test('applies a model terminal default on model change', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.read(modelTerminalAutoSelectionProvider);

      container
          .read(selectedModelProvider.notifier)
          .set(_model('code-model', terminalId: 'terminal-1'));

      await _flushMicrotasks();

      expect(container.read(selectedTerminalIdProvider), 'terminal-1');

      container.read(selectedTerminalIdProvider.notifier).clear();
      await _flushMicrotasks();

      expect(container.read(selectedTerminalIdProvider), isNull);
    });

    test(
      'a terminal the user chose stays through a switch of model, as on '
      'Open WebUI 0.12.5',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);

        container.read(modelTerminalAutoSelectionProvider);
        container
            .read(selectedTerminalIdProvider.notifier)
            .set('manual-terminal');

        container
            .read(selectedModelProvider.notifier)
            .set(_model('chat-model'));
        await _flushMicrotasks();

        expect(container.read(selectedTerminalIdProvider), 'manual-terminal');

        container
            .read(selectedModelProvider.notifier)
            .set(_model('code-model', terminalId: 'model-terminal'));
        await _flushMicrotasks();

        expect(container.read(selectedTerminalIdProvider), 'manual-terminal');
      },
    );

    test('a new chat on the same model starts from its default terminal',
        () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.read(modelTerminalAutoSelectionProvider);
      container
          .read(selectedModelProvider.notifier)
          .set(_model('code-model', terminalId: 'model-terminal'));
      await _flushMicrotasks();
      container.read(selectedTerminalIdProvider.notifier).set('other');
      await _flushMicrotasks();

      // The next chat keeps the same model, which emits nothing.
      container.read(chatPicksSessionProvider.notifier).newConversation();
      await _flushMicrotasks();

      expect(container.read(selectedTerminalIdProvider), 'model-terminal');
    });

    test('the next account starts from the default terminal, not from the last '
        'one\'s pick being gone', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(modelTerminalAutoSelectionProvider);
      container
          .read(selectedModelProvider.notifier)
          .set(_model('code-model', terminalId: 'model-terminal'));
      await _flushMicrotasks();
      container.read(selectedTerminalIdProvider.notifier).set('other');

      container.invalidate(selectedTerminalIdProvider);
      container.read(chatPicksSessionProvider.notifier).newConversation();
      await _flushMicrotasks();

      expect(container.read(selectedTerminalIdProvider), 'model-terminal');
    });

    test('a model\'s default terminal goes with it on a switch to a model '
        'with none', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.read(modelTerminalAutoSelectionProvider);
      container
          .read(selectedModelProvider.notifier)
          .set(_model('code-model', terminalId: 'model-terminal'));
      await _flushMicrotasks();
      expect(container.read(selectedTerminalIdProvider), 'model-terminal');

      container.read(selectedModelProvider.notifier).set(_model('chat-model'));
      await _flushMicrotasks();

      expect(container.read(selectedTerminalIdProvider), isNull);
    });

    test('a coding agent selects its own terminal, which then stays like the '
        'user\'s pick', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.read(modelTerminalAutoSelectionProvider);
      container.read(selectedTerminalIdProvider.notifier).set('other');
      container
          .read(selectedModelProvider.notifier)
          .set(_model('agent:build%20box:codex:gpt-5.1'));
      await _flushMicrotasks();
      expect(container.read(selectedTerminalIdProvider), 'build box');

      container.read(selectedModelProvider.notifier).set(_model('chat-model'));
      await _flushMicrotasks();
      expect(container.read(selectedTerminalIdProvider), 'build box');
    });
  });

  group('a chat its server keeps a terminal with', () {
    late Completer<List<TerminalServerInfo>> listed;
    late int reads;
    final account = NotifierProvider<_Account, int>(_Account.new);

    ProviderContainer app() {
      listed = Completer();
      reads = 0;
      final container = ProviderContainer(
        overrides: [
          foldersProvider.overrideWith(
            () => _FixedFolders([
              const Folder(
                id: 'kiln',
                name: 'Kiln jobs',
                data: {'machine_id': 'buildbox'},
              ),
            ]),
          ),
          // Another session has a client of its own.
          terminalServiceProvider.overrideWith((ref) {
            ref.watch(account);
            return _Terminals(() {
              reads++;
              return listed.future;
            });
          }),
        ],
      );
      addTearDown(container.dispose);
      // As the app keeps it.
      container.listen(modelTerminalAutoSelectionProvider, (_, _) {});
      container.listen(chatFolderMachineProvider, (_, _) {});
      return container;
    }

    Future<void> open(
      ProviderContainer container,
      String id,
      String? terminal, {
      String? folder,
      Model? model,
    }) async {
      container.read(chatPicksSessionProvider.notifier).newConversation();
      final now = DateTime(2026, 12, 5);
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: id,
              title: id,
              createdAt: now,
              updatedAt: now,
              folderId: folder,
              metadata: {kChatMachineMetadataKey: ?terminal},
            ),
          );
      if (model != null) {
        container.read(selectedModelProvider.notifier).set(model);
      }
      await _flushMicrotasks();
      await _flushMicrotasks();
    }

    String? selected(ProviderContainer container) =>
        container.read(selectedTerminalIdProvider);

    /// The server's copy of the open chat has [terminal] now.
    Future<void> keptNow(ProviderContainer container, String terminal) async {
      final chat = container.read(activeConversationProvider)!;
      container
          .read(activeConversationProvider.notifier)
          .set(chat.copyWith(metadata: {kChatMachineMetadataKey: terminal}));
      await _flushMicrotasks();
      await _flushMicrotasks();
    }

    test('opens on it once the terminals are read, over the model\'s, and the '
        'next chat is as it would be', () async {
      final container = app();
      final model = _model('code-model', terminalId: 'model-terminal');
      await open(container, 'plain', null, model: model);
      expect(reads, 0, reason: 'nothing to look for');
      await open(container, 'tide', 'sparebox');
      expect(selected(container), isNull, reason: 'not known yet');
      listed.complete([_buildBox, _spareBox]);
      await _flushMicrotasks();
      await _flushMicrotasks();
      expect(selected(container), 'sparebox');

      // One picked there counts for as long as it is open.
      container.read(selectedTerminalIdProvider.notifier).set('buildbox');
      container.read(selectedModelProvider.notifier).set(_model('other'));
      await _flushMicrotasks();
      expect(selected(container), 'buildbox');

      await open(container, 'plain', null, model: model);
      expect(selected(container), 'model-terminal');
      await open(container, 'tide', 'sparebox');
      expect(selected(container), 'sparebox');
    });

    test('has none where the account cannot use it, or it is gone', () async {
      final container = app();
      listed.complete([_buildBox]);
      await open(
        container,
        'tide',
        'sparebox',
        model: _model('code-model', terminalId: 'buildbox'),
      );
      expect(selected(container), isNull, reason: 'nor the model\'s');

      listed = Completer()..complete([_buildBox, _spareBox]);
      container.invalidate(terminalAvailableServersProvider);
      await _flushMicrotasks();
      await _flushMicrotasks();
      expect(selected(container), 'sparebox');

      listed = Completer()..complete([_buildBox]);
      container.invalidate(terminalAvailableServersProvider);
      await _flushMicrotasks();
      await _flushMicrotasks();
      expect(selected(container), isNull);
    });

    test('left on none stays so, whatever the model has', () async {
      final container = app();
      final model = _model('code-model', terminalId: 'model-terminal');
      await open(container, 'plain', null, model: model);
      expect(selected(container), 'model-terminal');
      await open(container, 'tide', '');
      expect(selected(container), isNull);
      expect(reads, 0);
      container
          .read(selectedModelProvider.notifier)
          .set(_model('other', terminalId: 'other-terminal'));
      await _flushMicrotasks();
      expect(selected(container), isNull);

      // One picked there counts.
      container.read(selectedTerminalIdProvider.notifier).set('sparebox');
      container.read(selectedModelProvider.notifier).set(model);
      await _flushMicrotasks();
      expect(selected(container), 'sparebox');
    });

    test('keeps one picked by hand that is the same again, and not one that was '
        'refused', () async {
      final container = app();
      listed.complete([_buildBox, _spareBox]);
      await open(container, 'tide', 'sparebox');
      expect(selected(container), 'sparebox');
      final pick = container.read(selectedTerminalIdProvider.notifier).set;
      pick('buildbox');
      pick('sparebox');
      await keptNow(container, 'buildbox');
      expect(selected(container), 'sparebox');

      await open(container, 'ferry', 'sparebox');
      final picks = container.read(terminalPicksProvider.notifier);
      Future<void> refused(String id) => expectLater(
        picks.pick(id, show: pick, find: () => throw StateError('no')),
        throwsStateError,
      );
      await refused('buildbox');
      expect(selected(container), 'sparebox');
      await keptNow(container, 'buildbox');
      expect(selected(container), 'buildbox');

      // One refused after one that was taken goes back to that.
      await Future.wait([
        picks.pick('sparebox', show: pick, find: () => null),
        refused('other'),
      ]);
      expect(selected(container), 'sparebox');
      await keptNow(container, 'other');
      expect(selected(container), 'sparebox');
    });

    test('is on the one saved meanwhile once a pick is refused', () async {
      final container = app();
      listed.complete([_buildBox, _spareBox, _loom]);
      await open(container, 'tide', 'sparebox');
      final answer = Completer<TerminalServerInfo?>();
      final refused = expectLater(
        container
            .read(terminalPicksProvider.notifier)
            .pick(
              'buildbox',
              show: container.read(selectedTerminalIdProvider.notifier).set,
              find: () => answer.future,
            ),
        throwsStateError,
      );
      await keptNow(container, 'loom');
      expect(selected(container), 'buildbox', reason: 'the pick is still out');
      answer.completeError(StateError('no'));
      await refused;
      await _flushMicrotasks();
      expect(selected(container), 'loom');
    });

    test('keeps it while something else has the terminals read again, and when '
        'that fails', () async {
      final container = app();
      listed.complete([_spareBox]);
      await open(container, 'tide', 'sparebox');
      listed = Completer();
      container.read(terminalsChangedProvider.notifier).changed();
      await _flushMicrotasks();
      expect(container.read(terminalAvailableServersProvider).isLoading, isTrue);
      expect(selected(container), 'sparebox');
      listed.completeError(StateError('away'));
      await _flushMicrotasks();
      await _flushMicrotasks();
      expect(container.read(terminalAvailableServersProvider).hasError, isTrue);
      expect(selected(container), 'sparebox');
    });

    test('keeps it while the terminals are read again, and when that fails',
        () async {
      final container = app();
      listed.complete([_spareBox]);
      await open(container, 'tide', 'sparebox');
      listed = Completer();
      container.invalidate(terminalAvailableServersProvider);
      await _flushMicrotasks();
      expect(selected(container), 'sparebox');
      listed.completeError(StateError('away'));
      await _flushMicrotasks();
      await _flushMicrotasks();
      expect(selected(container), 'sparebox');
    });

    test('is not looked for among the terminals of the account before',
        () async {
      final container = app();
      listed.complete([_spareBox]);
      await open(container, 'plain', null);
      await container.read(terminalAvailableServersProvider.future);
      listed = Completer();
      container.read(account.notifier).change();
      await open(container, 'tide', 'sparebox');
      expect(selected(container), isNull);

      // Nor once its own could not be read: the last account's are still there.
      listed.completeError(StateError('away'));
      await _flushMicrotasks();
      await _flushMicrotasks();
      final servers = container.read(terminalAvailableServersProvider);
      expect(servers.hasError && !servers.isLoading, isTrue);
      expect(servers.value, isNotEmpty);
      expect(selected(container), isNull);
    });

    test('runs on the folder\'s where that fixes one, and on its agent\'s',
        () async {
      final container = app();
      listed.complete([_buildBox, _spareBox]);
      await container.read(foldersProvider.future);
      await open(container, 'tide', 'sparebox', folder: 'kiln');
      expect(selected(container), 'buildbox');
      await open(
        container,
        'ferry',
        'sparebox',
        model: _model('agent:buildbox:codex:gpt-5.1'),
      );
      expect(selected(container), 'buildbox');
    });
  });

  // Open WebUI 0.13.5 runs every chat in a folder on the folder's machine and
  // refuses an answer asked for on any other.
  group('a folder that sets its machine', () {
    Future<ProviderContainer> folderChat(
      Map<String, dynamic> data, {
      List<TerminalServerInfo>? servers,
    }) async {
      final container = ProviderContainer(
        overrides: [
          foldersProvider.overrideWith(
            () => _FixedFolders([
              Folder(id: 'kiln', name: 'Kiln jobs', data: data),
            ]),
          ),
          terminalAvailableServersProvider.overrideWith(
            (ref) => servers ?? [_buildBox, _spareBox],
          ),
          terminalServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      container.read(modelTerminalAutoSelectionProvider);
      container.listen(chatFolderMachineProvider, (_, _) {});
      // Listed long before, as in the app.
      await container.read(foldersProvider.future);
      return container;
    }

    void openChatInFolder(ProviderContainer container) {
      final now = DateTime(2026, 12, 5);
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'chat-glaze',
              title: 'Glaze test',
              createdAt: now,
              updatedAt: now,
              folderId: 'kiln',
            ),
          );
    }

    test('runs its chats there over the model\'s default and the user\'s '
        'pick, which cannot be changed in them', () async {
      final container = await folderChat({'machine_id': 'buildbox'});
      container
          .read(selectedModelProvider.notifier)
          .set(_model('code-model', terminalId: 'sparebox'));
      container.read(selectedTerminalIdProvider.notifier).set('sparebox');
      await _flushMicrotasks();

      openChatInFolder(container);
      await _flushMicrotasks();
      expect(container.read(selectedTerminalIdProvider), 'buildbox');

      final selection = container.read(terminalSelectionControllerProvider);
      await selection.select(_spareBox);
      await selection.select(null);
      expect(container.read(selectedTerminalIdProvider), 'buildbox');

      // The next chat is outside the folder: the model's default again.
      container.read(activeConversationProvider.notifier).clear();
      container.read(chatPicksSessionProvider.notifier).newConversation();
      await _flushMicrotasks();
      expect(container.read(selectedTerminalIdProvider), 'sparebox');
    });

    test('a new chat started in it runs there, under the former key too',
        () async {
      final container = await folderChat({'terminal_id': 'buildbox'});
      container.read(pendingFolderIdProvider.notifier).set('kiln');
      await _flushMicrotasks();

      expect(container.read(selectedTerminalIdProvider), 'buildbox');
    });

    test('one the account cannot use leaves its chats on none', () async {
      final container = await folderChat({
        'machine_id': 'buildbox',
      }, servers: [_spareBox]);
      openChatInFolder(container);
      await _flushMicrotasks();

      expect(container.read(selectedTerminalIdProvider), isNull);
      await container
          .read(terminalSelectionControllerProvider)
          .select(_spareBox);
      expect(container.read(selectedTerminalIdProvider), isNull);
    });

    test('one made per chat is only suggested', () async {
      final perChat = TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: 'template:kiln',
        systemServerId: 'template:kiln',
        baseUrl: _base,
        name: 'Kiln template',
        raw: const {'scope': 'chat'},
      );
      final container = await folderChat({
        'machine_id': 'template:kiln',
      }, servers: [perChat, _spareBox]);
      openChatInFolder(container);
      await _flushMicrotasks();
      expect(container.read(selectedTerminalIdProvider), 'template:kiln');

      await container
          .read(terminalSelectionControllerProvider)
          .select(_spareBox);
      expect(container.read(selectedTerminalIdProvider), 'sparebox');
    });

    test('one the list leaves out, as a new chat lists no per-chat '
        'template, locks nothing', () async {
      final container = await folderChat({
        'machine_id': 'template:kiln',
      }, servers: [_spareBox]);
      container.read(pendingFolderIdProvider.notifier).set('kiln');
      await _flushMicrotasks();
      expect(container.read(selectedTerminalIdProvider), isNull);

      await container
          .read(terminalSelectionControllerProvider)
          .select(_spareBox);
      expect(container.read(selectedTerminalIdProvider), 'sparebox');
    });
  });
}

final _base = Uri.parse('http://127.0.0.1:9');

final _buildBox = TerminalServerInfo(
  kind: TerminalServerKind.system,
  selectionId: 'buildbox',
  systemServerId: 'buildbox',
  baseUrl: _base,
  name: 'Build box',
);

final _loom = TerminalServerInfo(
  kind: TerminalServerKind.system,
  selectionId: 'loom',
  systemServerId: 'loom',
  baseUrl: _base,
  name: 'Loom',
);

final _spareBox = TerminalServerInfo(
  kind: TerminalServerKind.system,
  selectionId: 'sparebox',
  systemServerId: 'sparebox',
  baseUrl: _base,
  name: 'Spare box',
);

class _Terminals extends Fake implements TerminalService {
  _Terminals(this._read);

  final Future<List<TerminalServerInfo>> Function() _read;

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() => _read();

  @override
  Future<Map<String, dynamic>> updateDirectTerminalSelection(
    String? selectedSelectionId,
  ) async => {};
}

class _Account extends Notifier<int> {
  @override
  int build() => 0;

  void change() => state++;
}

class _FixedFolders extends Folders {
  _FixedFolders(this._folders);

  final List<Folder> _folders;

  @override
  Future<List<Folder>> build() async => _folders;
}

Future<void> _flushMicrotasks() => Future<void>.delayed(Duration.zero);

Model _model(String id, {String? terminalId}) {
  final meta = <String, dynamic>{};
  if (terminalId != null) {
    meta['terminalId'] = terminalId;
  }

  return Model(
    id: id,
    name: id,
    metadata: {
      'info': {'meta': meta},
    },
  );
}
