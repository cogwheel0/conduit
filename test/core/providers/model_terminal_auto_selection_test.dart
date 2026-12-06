import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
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

final _spareBox = TerminalServerInfo(
  kind: TerminalServerKind.system,
  selectionId: 'sparebox',
  systemServerId: 'sparebox',
  baseUrl: _base,
  name: 'Spare box',
);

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
