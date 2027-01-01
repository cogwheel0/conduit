import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_port_preview.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/terminal_routing.json').readAsStringSync(),
  ) as _Row;
  Iterable<_Row> rows(String key) => (fixture[key] as List).cast<_Row>();
  final base = Uri.parse(fixture['base'] as String);

  test('terminal discovery and chat scope', () {
    for (final row in rows('discovery')) {
      check(
        terminalAvailability(
          hermesOnly: row['hermesOnly'] as bool,
          hasAccount: row['account'] as bool,
          serverCount: row['servers'] as int?,
        ).name,
      ).equals(row['route']);
    }
    for (final row in rows('scopes')) {
      final id = row['id'] as String;
      check(isSavedTerminalChatScopeId(id)).equals(row['saved']);
      check(terminalProxySessionId(id)).equals(row['proxy']);
    }
  });

  test('only a unique machine matches and fixed folders explain the lock', () {
    TerminalServerInfo machine(String id) => TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: id,
      baseUrl: base,
    );
    for (final row in rows('machines')) {
      final folder = FolderMachine(
        machineId: 'm',
        selectionId: row['folder'] as String?,
        name: 'Lab',
        fixed: row['fixed'] as bool,
      );
      final servers = (row['servers'] as List).cast<String>().map(machine);
      final token = machine(row['choice'] as String).actionToken;
      check(terminalForAction(servers, token)?.selectionId)
          .equals(row['match']);
      check(
        servers
            .where(
              (server) =>
                  chatMachineFor(
                    model: null,
                    saved: true,
                    folder: folder,
                    servers: null,
                  )?.explainsLockOn(server) ??
                  false,
            )
            .map((s) => s.selectionId)
            .toList(),
      ).deepEquals(row['explain']);
    }
  });

  for (final (what, model, saved, folder, listed, expected) in [
    ('none', null, true, null, true, null),
    ('a folder', null, true, 'lab', true, ('lab', 'Lab', false)),
    ('an agent', 'desk', true, null, true, ('desk', 'Desk', true)),
    ('an agent in a folder', 'desk', true, 'lab', true, ('desk', 'Desk', true)),
    // Another terminal leads to its agents.
    ('an agent picked in a new chat', 'desk', false, null, true, null),
    ('the same in a folder', 'desk', false, 'lab', true, ('desk', 'Desk', true)),
    ('an agent whose own is gone', 'gone', true, 'lab', true, (null, 'gone', true)),
    ('an agent, the list unread', 'desk', true, null, false, ('desk', 'desk', true)),
  ]) {
    test('the machine a chat is held to with $what', () {
      TerminalServerInfo machine(String id, String name) => TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: id,
        name: name,
        baseUrl: Uri.parse('https://harbour.example/$id'),
        systemServerId: id,
      );
      final servers = [machine('desk', 'Desk'), machine('lab', 'Lab')];
      final held = chatMachineFor(
        model: model == null
            ? null
            : Model(id: 'agent:$model:claude-code:tide', name: 'Tide'),
        saved: saved,
        folder: folder == null
            ? null
            : folderMachineFor(
                Folder(id: 'f', name: 'F', data: {'machine_id': folder}),
                servers,
              ),
        servers: listed ? servers : null,
      );
      check(
        held == null ? null : (held.selectionId, held.name, held.ofAgent),
      ).equals(expected);
    });
  }

  test("in a coding agent's chat no terminal but the agent's own can be chosen, "
      'in a new one any can', () async {
    TerminalServerInfo machine(String id) => TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: id,
      baseUrl: Uri.parse('https://harbour.example/$id'),
      systemServerId: id,
    );
    final desk = machine('desk');
    final lab = machine('lab');
    for (final (chat, choice, expected) in [
      ('chat-tide', lab, 'desk'),
      ('chat-tide', null, 'desk'),
      (terminalPageScopeId, lab, 'lab'),
      (terminalPageScopeId, null, null),
    ]) {
      final container = ProviderContainer(
        overrides: [
          selectedModelProvider.overrideWithValue(
            const Model(id: 'agent:desk:claude-code:tide', name: 'Tide'),
          ),
          terminalSessionScopeIdProvider.overrideWithValue(chat),
          chatFolderMachineProvider.overrideWithBuild((_, _) => null),
          terminalAvailableServersProvider.overrideWith(
            (_) async => [desk, lab],
          ),
          terminalServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      final selected = container.read(selectedTerminalIdProvider.notifier);
      final controller = container.read(terminalSelectionControllerProvider);

      selected.set('desk');
      await controller.select(choice);
      check(
        because: '${choice?.selectionId} in $chat',
        container.read(selectedTerminalIdProvider),
      ).equals(expected);

      // Where it isn't the one chosen for chats, its own can be.
      selected.set('lab');
      await controller.select(desk);
      check(
        because: 'its own in $chat',
        container.read(selectedTerminalIdProvider),
      ).equals('desk');
    }
  });

  test("a folder's machine is taken as usable while nobody knows whether the "
      'server offers it', () {
    final folder = Folder(id: 'f', name: 'Lab', data: {'machine_id': 'm'});
    String? usable(List<TerminalServerInfo>? servers) =>
        folderMachineFor(folder, servers)!.selectionId;
    check(usable(null)).equals('m');
    check(usable(HalfReadTerminalServers(const [], StackTrace.empty)))
        .equals('m');
    check(usable(const [])).isNull();
  });

  test('browser sessions, computer control and address entry', () {
    for (final row in rows('tabs')) {
      final tabs = (row['tabs'] as List).cast<_Row>().map(
        ComputerBrowserTab.fromJson,
      );
      check(preferredBrowserTab(tabs)?.id).equals(row['expected']);
    }
    for (final row in rows('control')) {
      check(
        canControlComputer(
          active: row['active'] != false,
          scopeValid: row['scopeValid'] != false,
          stopping: row['stopping'] == true,
          agentWorking: row['agent'] == true,
          status: row['status'] as String,
        ),
      ).equals(row['allowed']);
    }
    for (final row in rows('addresses')) {
      check(computerAddressUrl(row['typed'] as String)).equals(row['url']);
    }
  });

  test('preview remapping, history and leaving the terminal', () {
    final navigator = TerminalPreviewNavigator.proxy(
      terminalBaseUri: base,
      bearerToken: 'synthetic',
    );
    for (final row in rows('preview')) {
      final decision = navigator.decide(
        Uri.parse(row['url'] as String),
        history: terminalPreviewPreservesRequest(
          history: row['history'] == true,
          method: row['method'] as String?,
        ),
        reissued: row['reissued'] == true,
      );
      final action = switch (decision) {
        TerminalPreviewBlock() => 'block',
        TerminalPreviewAllow() => 'allow',
        TerminalPreviewLoad() => 'load',
        TerminalPreviewOpenExternally() =>
          terminalPreviewNeedsConfirmation(
                userActivated: row['gesture'] == true,
                linkActivated: row['link'] == true,
                tapped: row['tap'] == true,
              )
              ? 'confirm'
              : 'external',
      };
      check(action).equals(row['action']);
      if (decision is TerminalPreviewLoad) {
        check(decision.uri.toString()).equals(row['target']);
      }
    }
    for (final row in rows('cookies')) {
      check(
        terminalPreviewCookieAssignments(
          (row['values'] as _Row).cast<String, String>(),
          Uri.parse(row['target'] as String),
        ),
      ).deepEquals(row['assignments']);
    }
  });
}
