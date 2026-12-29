/// What was picked in a new chat that something from outside waits in is there
/// again once the next one brings the user back to it from another chat.
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/composer/from_outside.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _filter = ToggleFilter(id: 'f1', name: 'Tides');

/// The account's default model, with tools and a terminal of its own.
const _default = Model(
  id: 'default',
  name: 'Default',
  toolIds: ['t1', 't2'],
  filters: [_filter],
  metadata: {
    'info': {
      'meta': {'terminalId': 'desk'},
    },
  },
);

/// The other chat's: no tools, no terminal, no code interpreter.
const _plain = Model(id: 'plain', name: 'Plain');
const _next = Model(id: 'next', name: 'Next', toolIds: ['t2', 't4']);

final class _SignedIn extends AuthStateManager {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated, token: 'token');
}

final class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => [
    for (final id in ['t1', 't2', 't3', 't4']) Tool(id: id, name: id),
  ];
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => _default;
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
}

/// The kind of account in use, which a test changes.
final _kind = NotifierProvider<_Kind, PrimaryAccountKind>(_Kind.new);

final class _Kind extends Notifier<PrimaryAccountKind> {
  @override
  PrimaryAccountKind build() => PrimaryAccountKind.openWebUi;

  void use(PrimaryAccountKind kind) => state = kind;
}

/// Kept on the device: it stays open without a server.
final _other = withChatStorageProvenance(
  Conversation(
    id: 'direct-local:harbour',
    title: 'Harbour',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  ChatStorageKind.directLocal,
);

void main() {
  late ProviderContainer container;
  late File file;

  /// The answer to which model a new chat starts on, while that is asked.
  late Completer<void> asked;

  setUp(() async {
    asked = Completer<void>()..complete();
    final folder = Directory.systemTemp.createTempSync('from-outside');
    addTearDown(() => folder.deleteSync(recursive: true));
    file = File('${folder.path}/tides.txt')..writeAsStringSync('Low');
    container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(_SignedIn.new),
        openWebUiAuthSessionEpochProvider.overrideWithValue('session'),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'user-1',
            username: 'ada',
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        activeServerProvider.overrideWith((_) async => null),
        apiServiceProvider.overrideWithValue(null),
        primaryAccountKindProvider.overrideWith((ref) => ref.watch(_kind)),
        toolsListProvider.overrideWith(_Tools.new),
        appSettingsProvider.overrideWith(_Settings.new),
        temporaryChatEnforcedProvider.overrideWithValue(false),
        selectedModelProvider.overrideWith(_Selected.new),
        codeInterpreterBlockProvider.overrideWith(
          (ref) => ref.watch(selectedModelProvider) == _plain
              ? CodeInterpreterBlock.modelUnsupported
              : null,
        ),
        defaultModelProvider.overrideWith((ref) async {
          await asked.future;
          if (!ref.read(isManualModelSelectionProvider) &&
              ref.read(activeConversationProvider) == null) {
            ref.read(selectedModelProvider.notifier).set(_default);
          }
          return _default;
        }),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await container.read(toolsListProvider.future);
    await container.read(activeServerProvider.future);
    container
      ..listen(modelToolsAutoSelectionProvider, (_, _) {})
      ..listen(modelTerminalAutoSelectionProvider, (_, _) {})
      ..listen(modelFiltersAutoSelectionProvider, (_, _) {});
  });

  FromOutside outside() => container.read(fromOutsideProvider);
  List<String> tools() => container.read(selectedToolIdsProvider);

  /// Something shared in is waiting in New Chat, with a file.
  Future<void> shareFirst() async {
    outside().openNewChat();
    container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: file, displayName: 'tides.txt'),
    ]);
    await pumpEventQueue();
  }

  Future<void> openOther() async {
    container.read(draftBoxesProvider).opening(_other);
    clearSelectedFiltersForConversationBoundary(container);
    container.read(activeConversationProvider.notifier).set(_other);
    container.read(selectedModelProvider.notifier).set(_plain);
    await pumpEventQueue();
  }

  /// The next one comes in, and the server says a moment later which model a
  /// new chat starts on.
  Future<void> shareNext() async {
    asked = Completer<void>();
    outside().openNewChat();
    await pumpEventQueue();
    asked.complete();
    await pumpEventQueue();
  }

  test('what was picked on the default model is there again, and stays through '
      'a switch of model', () async {
    await shareFirst();
    check(tools()).deepEquals(['t1', 't2']);
    container.read(selectedToolIdsProvider.notifier).set(['t1', 't3']);
    container.read(selectedFilterIdsProvider.notifier).set(['f1']);
    container.read(selectedTerminalIdProvider.notifier).clear();
    container.read(webSearchEnabledProvider.notifier).set(true);
    container.read(codeInterpreterEnabledProvider.notifier).set(true);
    await openOther();
    check(tools()).isEmpty();
    check(container.read(codeInterpreterEnabledProvider)).isFalse();

    await shareNext();
    check(container.read(selectedModelProvider)).equals(_default);
    check(tools()).unorderedEquals(['t1', 't3']);
    check(container.read(selectedFilterIdsProvider)).deepEquals(['f1']);
    check(container.read(webSearchEnabledProvider)).isTrue();
    check(container.read(codeInterpreterEnabledProvider)).isTrue();
    // The other chat had none either: it is none by choice here.
    check(container.read(selectedTerminalIdProvider)).isNull();

    container.read(selectedModelProvider.notifier).set(_next);
    await pumpEventQueue();
    // t2 was turned off, t3 on; t4 is the next model's own.
    check(tools()).unorderedEquals(['t3', 't4']);
    container.read(selectedModelProvider.notifier).set(_default);
    await pumpEventQueue();
    check(container.read(selectedTerminalIdProvider)).isNull();
  });

  test('a terminal picked by hand is there again, also with a model picked by '
      'hand', () async {
    await shareFirst();
    container.read(selectedModelProvider.notifier).set(_next);
    container.read(isManualModelSelectionProvider.notifier).set(true);
    await pumpEventQueue();
    container.read(selectedTerminalIdProvider.notifier).set('mine');
    container.read(selectedToolIdsProvider.notifier).set(['t4']);
    await openOther();
    container.read(selectedTerminalIdProvider.notifier).set('mine');
    await shareNext();
    check(container.read(selectedModelProvider)).equals(_next);
    check(container.read(selectedTerminalIdProvider)).equals('mine');
    check(tools()).deepEquals(['t4']);
    container.read(selectedModelProvider.notifier).set(_default);
    await pumpEventQueue();
    check(container.read(selectedTerminalIdProvider)).equals('mine');
  });

  test('picks not given back yet wait on when another chat is opened '
      'meanwhile', () async {
    await shareFirst();
    container.read(selectedToolIdsProvider.notifier).set(['t3']);
    await openOther();
    asked = Completer<void>();
    outside().openNewChat();
    await pumpEventQueue();
    await openOther();
    asked.complete();
    await pumpEventQueue();
    check(tools()).isEmpty();
    await shareNext();
    check(tools()).deepEquals(['t3']);
  });

  test('a plain New Chat asked for before the model is settled gets none of '
      'them', () async {
    await shareFirst();
    container.read(selectedToolIdsProvider.notifier).set(['t3']);
    container.read(webSearchEnabledProvider.notifier).set(true);
    await openOther();
    asked = Completer<void>();
    outside().openNewChat();
    startNewChat(container);
    asked.complete();
    await pumpEventQueue();
    check(tools()).deepEquals(['t1', 't2']);
    check(container.read(webSearchEnabledProvider)).isFalse();
  });

  test('another account gets nothing of what was picked in the last one\'s '
      'new chat', () async {
    await shareFirst();
    container.read(selectedToolIdsProvider.notifier).set(['t3']);
    container.read(webSearchEnabledProvider.notifier).set(true);
    await openOther();
    container.read(_kind.notifier).use(PrimaryAccountKind.libreChat);
    await shareNext();
    check(tools()).deepEquals(['t1', 't2']);
    check(container.read(webSearchEnabledProvider)).isFalse();
  });
}
