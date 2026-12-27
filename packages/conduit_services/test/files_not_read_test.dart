@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/workspace/providers/workspace_knowledge_files.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// A base whose first [away] reads fail.
final class _Files extends WorkspaceKnowledgeFiles {
  static var reads = 0;
  static var away = 0;

  @override
  Future<WorkspaceKnowledgeBrowserState> build(String knowledgeId) async {
    if (reads++ < away) throw StateError('the server is away');
    return const WorkspaceKnowledgeBrowserState(total: 3);
  }

  @override
  Future<void> refresh() async {}
}

/// Lists with Try Again are told of the first failure: the server is asked
/// once, not for as long as a failed read is repeated.
void main() {
  test("Try Again asks for a knowledge base's files anew, once the failed "
      'read is no longer repeated', () async {
    _Files.reads = 0;
    _Files.away = 2;
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        workspaceKnowledgeFilesProvider('k1').overrideWith(_Files.new),
      ],
    );
    addTearDown(container.dispose);
    final workspace = WorkspaceService(container);
    const query = WorkspaceFilesQuery(knowledgeId: 'k1');

    await check(workspace.files(query)).throws<Object>();
    await check(workspace.files(query)).throws<Object>();
    check(_Files.reads).equals(2);
    check((await workspace.files(query)).total).equals(3);
    // What was read is not read again for another look.
    await workspace.files(query);
    check(_Files.reads).equals(3);
  });

  test("the server's files and a knowledge base's, while it is away", () async {
    final temporary = Directory.systemTemp.createTempSync('files-not-read');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    final accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Studio', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final composer = ComposerService(runtime.container);
    final workspace = WorkspaceService(runtime.container);
    await owui.close();

    await check(composer.serverFiles('')).throws<Object>();
    await check(composer.serverFiles('tides')).throws<Object>();
    await check(workspace.files(const WorkspaceFilesQuery(knowledgeId: 'k1')))
        .throws<Object>();
    // Repeated, each takes more than half a minute.
  }, timeout: const Timeout(Duration(seconds: 20)));
}
