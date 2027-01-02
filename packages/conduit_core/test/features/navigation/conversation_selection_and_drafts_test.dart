import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:drift/native.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

final _selection =
    NotifierProvider<
      ConversationSelectionController,
      ConversationSelectionState
    >(ConversationSelectionController.new);

class _Isolation extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
}

class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

Conversation _chat(String id, ChatStorageKind storage) {
  final date = DateTime.utc(2026);
  return withChatStorageProvenance(
    Conversation(id: id, title: id, createdAt: date, updatedAt: date),
    storage,
  );
}

Future<void> _select(_Row row) async {
  const server = ServerConfig(
    id: 'red',
    name: 'Red',
    url: 'https://red.example.invalid',
  );
  final database = AppDatabase(NativeDatabase.memory());
  addTearDown(database.close);
  final target = _chat(
    'nova',
    ChatStorageKind.values.byName(row['storage'] as String),
  );
  final other = _chat('zenith', ChatStorageKind.directLocal);
  final gate = Completer<Conversation>();
  final loading = Completer<void>();
  final event = row['event'];
  var loads = 0;
  var account = 'red';
  final container = ProviderContainer(
    overrides: [
      appSettingsProvider.overrideWithValue(const AppSettings()),
      isAuthenticatedProvider2.overrideWithValue(true),
      authTokenProvider3.overrideWithValue('synthetic'),
      currentUserProvider2.overrideWithValue(null),
      openWebUiAuthSessionEpochProvider.overrideWith((_) => Object()),
      primaryAccountProvider.overrideWith(
        (_) => PrimaryAccountRef(PrimaryAccountKind.libreChat, account),
      ),
      activeServerProvider.overrideWith((_) async => server),
      activeConversationProvider.overrideWith(_Active.new),
      apiServiceProvider.overrideWithValue(null),
      appDatabaseProvider.overrideWithValue(database),
      openWebUiAccountStorageIsolationProvider.overrideWith(_Isolation.new),
      if (event == 'deadline')
        conversationSelectionTimeoutProvider.overrideWithValue(Duration.zero),
      loadConversationProvider(conversationScopedId(target)).overrideWith((_) {
        loads++;
        if (!loading.isCompleted) loading.complete();
        return gate.future;
      }),
      loadConversationProvider(conversationScopedId(other))
          .overrideWith((_) async => other),
    ],
  );
  addTearDown(container.dispose);
  await container.read(activeServerProvider.future);
  void certify() {
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set(server.id);
    container.read(openWebUiDatabaseAccessProvider.notifier).open();
  }

  if (row['certified'] == true) certify();
  final controller = container.read(_selection.notifier);
  final pending = controller.select(target);
  var settled = false;
  unawaited(pending.whenComplete(() => settled = true));
  expect(
    container.read(_selection).pendingConversationId,
    conversationScopedId(target),
  );
  expect(container.read(_selection).pendingTitle, target.title);
  if (row['loadsBefore'] == 1) {
    await loading.future;
  } else {
    await container.pump();
  }
  expect(loads, row['loadsBefore']);
  switch (event) {
    case 'certify':
      certify();
    case 'cancel':
      controller.cancel();
    case 'sessionChanged':
      container.invalidate(openWebUiAuthSessionEpochProvider);
      await container.pump();
    case 'accountChanged':
    case 'returnToAccount':
      account = 'blue';
      container.invalidate(primaryAccountProvider);
      expect(container.read(primaryAccountProvider).id, 'blue');
      if (event == 'returnToAccount') {
        account = 'red';
        container.invalidate(primaryAccountProvider);
        expect(container.read(primaryAccountProvider).id, 'red');
      }
    case 'supersede':
      await controller.select(other);
  }
  if (row['result'] == 'canceled' && event != 'sessionChanged') {
    // Cancellation answers at once, not when the load it left finishes. An
    // Open WebUI session change is still only seen once the load returns.
    await pumpEventQueue();
    expect(settled, isTrue);
  }
  gate.complete(target);
  final result = await pending;
  expect(result.disposition.name, row['result']);
  if (event == 'deadline') expect(result.error, isA<TimeoutException>());
  expect(container.read(activeConversationProvider)?.id, row['active']);
  expect(container.read(_selection).generation, row['generation']);
  expect(container.read(_selection).isLoading, isFalse);
  expect(loads, row['loads']);
}

class _Input implements ComposerDraftInput {
  String value = '';
  void Function()? listener;
  @override
  void addListener(void Function() listener) => this.listener = listener;
  @override
  void removeListener(void Function() listener) => this.listener = null;
  @override
  void replacePlainText(String text) {
    value = text;
    listener?.call();
  }

  @override
  String snapshotDraft() => value;
  @override
  bool restoreDraft(String snapshot) {
    replacePlainText(snapshot);
    return true;
  }
}

class _Store extends Fake implements ComposerDraftStore {
  _Store(this.rows);
  final Map<String, String> rows;
  Completer<String?>? pending;
  final started = Completer<void>();

  @override
  Future<String?> read(String scope, String chatId) async {
    final gate = pending;
    if (gate != null) {
      pending = null;
      started.complete();
      return gate.future;
    }
    return rows[chatId];
  }

  @override
  Future<void> saveOver(
    String scope,
    String chatId,
    String Function(String row) content, {
    Set<String> instead = const {},
  }) => save(scope, chatId, content(rows[chatId] ?? ''));

  @override
  Future<void> save(
    String scope,
    String chatId,
    String content, {
    Object? along,
  }) async {
    rows[chatId] = content;
  }

  @override
  Future<void> remap(String scope, String from, String to) async {
    rows[to] = rows.remove(from)!;
  }

  @override
  Future<String> resolveChatId(String scope, String chatId) async => chatId;
  @override
  Future<void> flush() async {}
}

void main() {
  final data = jsonDecode(
    File('test/fixtures/conversation_selection_and_drafts.json')
        .readAsStringSync(),
  ) as _Row;
  Iterable<_Row> rows(String key) => (data[key] as List).cast<_Row>();
  for (final row in rows('selection')) {
    test('selection ${row['storage']} ${row['event']}', () => _select(row));
  }

  final inputs = data['draftInputs'] as _Row;
  String inputValue(String key) => inputs[key] as String;
  late _Store red;
  late _Store blue;
  ComposerDraftContext context(
    String account,
    String chat, {
    bool temporary = false,
  }) => (
    owner: (
      backend: 'account',
      account: account,
      principal: 'artist',
      session: null,
    ),
    scope: 'chat',
    chatId: chat,
    store: temporary
        ? null
        : account == 'red'
        ? red
        : blue,
    temporary: temporary,
  );
  late ComposerDraftContext origin;
  late _Input input;
  late ComposerDraftBinding binding;
  late List<String> bound;
  group('binding', () {
    setUp(() {
      red = _Store(Map<String, String>.from(inputs['red'] as Map));
      blue = _Store(Map<String, String>.from(inputs['blue'] as Map));
      origin = context(inputValue('sourceAccount'), inputValue('sourceChat'));
      input = _Input();
      bound = [];
      binding = ComposerDraftBinding(
        input,
        onBound: () {
          final current = binding.context!;
          bound.add('${current.owner.account}/${current.chatId}');
        },
        onFailure: (_, _) => fail('Unexpected draft failure'),
      );
      addTearDown(binding.dispose);
    });
    for (final row in rows('pendingRead')) {
      test('pending read ${row['event']}', () async {
        final gate = Completer<String?>();
        red.pending = gate;
        final first = binding.bind(origin);
        Future<bool>? prefilled;
        await red.started.future;
        expect(binding.isLoading, isTrue);
        expect(binding.settled, isFalse);
        switch (row['event']) {
          case 'edit':
            input.replacePlainText(inputValue('edit'));
          case 'prefill':
            prefilled = binding.applyPrefill(origin, inputValue('prefill'));
          case 'switchChat':
            await binding.bind(context('red', 'b'));
          case 'switchAccount':
            await binding.bind(context('blue', 'a'));
          case 'returnToChat':
            await binding.bind(context('red', 'b'));
            await binding.bind(origin);
          case 'dispose':
            await binding.dispose();
        }
        gate.complete(inputValue('pending'));
        await first;
        await prefilled;
        expect(input.value, row['visible']);
        expect(bound, row['bound']);
        expect(binding.settled, row['event'] != 'dispose');
      });
    }
    for (final row in rows('rebind')) {
      test('rebind $row', () async {
        await binding.bind(origin);
        input.replacePlainText(inputValue('edit'));
        await binding.bind(
          context(
            row['account'] as String,
            row['chat'] as String,
            temporary: row['temporary'] == true,
          ),
          remapped: row['remap'] == true,
          preserveInput: row['preserve'] == true,
        );
        expect(input.value, row['visible']);
        if (row.containsKey('persisted')) {
          expect(red.rows['a'], row['persisted']);
        }
        if (row['stored'] case final _Row stored) {
          for (final MapEntry(:key, :value) in stored.entries) {
            expect(red.rows[key], value, reason: 'red/$key');
          }
        }
      });
    }
    for (final row in rows('dictation')) {
      test('dictation ${row['event']}', () async {
        await binding.bind(origin);
        final event = row['event'];
        if (event == 'edited' || event == 'editedThenSwitched') {
          input.replacePlainText(inputValue('edit'));
        }
        if (event == 'switched' || event == 'editedThenSwitched') {
          await binding.bind(context('red', 'b'));
        }
        expect(
          await binding.applyDictation(
            origin,
            (inputs['red'] as _Row)['a'] as String,
            inputValue('dictation'),
          ),
          row['accepted'],
        );
        expect(input.value, row['visible']);
        expect(red.rows['a'], row['origin']);
      });
    }
  });
}
