import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'server-1',
  name: 'Home server',
  url: 'https://owui.example',
);

const _user = User(
  id: 'user-1',
  username: 'ava',
  email: 'ava@example.test',
  role: 'user',
);

const _enforced = <String, dynamic>{
  'chat': {'temporary': true, 'temporary_enforced': true},
};

final class _ActiveConversation extends ActiveConversationNotifier {
  _ActiveConversation(this._initial);

  final Conversation? _initial;

  @override
  Conversation? build() => _initial;
}

/// A composer's input and its draft binding, as the app's composer has them.
final class _Box implements ComposerDraftInput {
  _Box(ProviderContainer container, {String chatId = ''}) {
    binding = ComposerDraftBinding(
      this,
      onFailure: (_, _) {},
      boxes: container.read(messageBoxesProvider),
      listening: () => _listening,
    );
    addTearDown(binding.dispose);
    bound = binding.bind(
      ephemeralComposerDraftContext(
        scope: 'test',
        chatId: chatId,
        session: container,
      ),
    );
  }

  late final ComposerDraftBinding binding;
  late final Future<void> bound;
  void Function()? _changed;
  String _text = '';
  bool _listening = false;

  set listening(bool value) {
    _listening = value;
    binding.listeningChanged();
  }

  set text(String value) {
    _text = value;
    _changed?.call();
  }

  @override
  void addListener(void Function() listener) => _changed = listener;
  @override
  void removeListener(void Function() listener) => _changed = null;
  @override
  void replacePlainText(String value) => text = value;
  @override
  String snapshotDraft() => _text;
  @override
  bool restoreDraft(String snapshot) {
    text = snapshot;
    return true;
  }
}

final class _Settings extends AppSettingsNotifier {
  _Settings([this._byDefault = false]);

  final bool _byDefault;

  @override
  AppSettings build() => AppSettings(temporaryChatByDefault: _byDefault);

  void turn(bool on) => state = AppSettings(temporaryChatByDefault: on);
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => _gpt;

  void pick(Model? model) => state = model;
}

const _gpt = Model(id: 'gpt-5', name: 'GPT-5');

Model _direct(DirectModelSource source) =>
    DirectModelRegistry().replaceProfileModels(
      DirectConnectionProfile(
        id: 'shed',
        name: 'Shed',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'https://shed.example',
      ),
      [DirectRemoteModel(id: 'local-model')],
      source: source,
      openWebUiUrlIndex: source == DirectModelSource.openWebUi ? 0 : null,
    ).single;

const _switchedOff = <String, dynamic>{
  'chat': {'temporary': false, 'temporary_enforced': true},
};

/// Open WebUI 0.12 refuses to create chats for a non-admin with
/// `chat.temporary_enforced` on, so a new chat must start temporary rather
/// than queue a create the server will never accept.
void main() {
  late WorkerManager workerManager;
  late ApiService api;

  setUp(() {
    workerManager = WorkerManager();
    api = ApiService(serverConfig: _server, workerManager: workerManager);
  });

  tearDown(() {
    api.dispose();
    workerManager.dispose();
  });

  ProviderContainer containerWith({
    User user = _user,
    FutureOr<Map<String, dynamic>> Function()? permissions,
    Conversation? active,
    bool byDefault = false,
  }) {
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        currentUserProvider2.overrideWith((ref) => user),
        appSettingsProvider.overrideWith(() => _Settings(byDefault)),
        selectedModelProvider.overrideWith(_Selected.new),
        activeConversationProvider.overrideWith(
          () => _ActiveConversation(active),
        ),
        userPermissionsProvider.overrideWith(
          (ref) async => await (permissions ?? () => _enforced)(),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<void> settle(ProviderContainer container) async {
    await container.read(userPermissionsProvider.future);
    await container.pump();
  }

  test('is enforced only for a non-admin with both permissions on', () async {
    final enforced = containerWith();
    await settle(enforced);
    check(enforced.read(temporaryChatEnforcedProvider)).isTrue();

    final admin = containerWith(user: _user.copyWith(role: 'admin'));
    await settle(admin);
    check(admin.read(temporaryChatEnforcedProvider)).isFalse();

    final optional = containerWith(
      permissions: () => {
        'chat': {'temporary': true, 'temporary_enforced': false},
      },
    );
    await settle(optional);
    check(optional.read(temporaryChatEnforcedProvider)).isFalse();

    final unreported = containerWith(permissions: () => const {});
    await settle(unreported);
    check(unreported.read(temporaryChatEnforcedProvider)).isFalse();
  });

  test('may be started unless the server says no to a non-admin', () async {
    for (final (role, rights, may) in <(String, Map<String, dynamic>, bool)>[
      ('user', _switchedOff, false),
      ('admin', _switchedOff, true),
      ('user', _enforced, true),
      ('user', const {'chat': <String, dynamic>{}}, true),
      ('user', const {}, true),
    ]) {
      final c = containerWith(
        user: _user.copyWith(role: role),
        permissions: () => rights,
      );
      final because = '$role, $rights';
      // Not known yet.
      check(because: because, c.read(temporaryChatAllowedProvider)).isTrue();
      await settle(c);
      check(because: because, c.read(temporaryChatAllowedProvider)).equals(may);
      for (final (model, free) in <(Model?, bool)>[
        (null, false),
        (_gpt, false),
        (_direct(DirectModelSource.openWebUi), false),
        (_direct(DirectModelSource.device), true),
      ]) {
        check(
          because: '$because, ${model?.id}',
          mayStartTemporaryChat(c.read, model),
        ).equals(may || free);
      }
    }
  });

  test('without the right, the setting counts only for a model of the device, '
      'and a switch the user turned on stays', () async {
    final permissions = Completer<Map<String, dynamic>>();
    final c = containerWith(
      permissions: () => permissions.future,
      byDefault: true,
    );
    c.listen(temporaryChatEnabledProvider, (_, _) {});
    final selected = c.read(selectedModelProvider.notifier) as _Selected;
    bool on() => c.read(temporaryChatEnabledProvider);
    check(on()).isTrue();

    permissions.complete(_switchedOff);
    await settle(c);
    check(on()).isFalse();
    selected.pick(_direct(DirectModelSource.device));
    await c.pump();
    check(on()).isTrue();
    selected.pick(_gpt);
    await c.pump();
    check(on()).isFalse();

    // Never turned off for them: the message would be saved.
    c.read(temporaryChatEnabledProvider.notifier).set(true);
    selected.pick(null);
    await c.pump();
    check(on()).isTrue();

    c.read(temporaryChatEnabledProvider.notifier).startNewChat();
    check(on()).isFalse();
  });

  group('a new chat the setting started temporary', () {
    late ProviderContainer c;
    late Completer<Map<String, dynamic>> permissions;
    late _Box box;
    bool on() => c.read(temporaryChatEnabledProvider);
    void pick(Model? model) =>
        (c.read(selectedModelProvider.notifier) as _Selected).pick(model);

    setUp(() async {
      permissions = Completer<Map<String, dynamic>>();
      c = containerWith(
        permissions: () => permissions.future,
        byDefault: true,
      );
      c.listen(temporaryChatEnabledProvider, (_, _) {});
      check(on()).isTrue();
      box = _Box(c);
      await box.bound;
    });

    Future<void> denied() async {
      permissions.complete(_switchedOff);
      await settle(c);
      check(c.read(temporaryChatAllowedProvider)).isFalse();
    }

    // Words begun as temporary are never saved unasked: the switch stays on,
    // and the send is refused.
    for (final (what, begin) in <(String, void Function())>[
      ('a letter', () => box.text = 'H'),
      ('dictation', () => box.listening = true),
      (
        'a file',
        () => c.read(attachedFilesProvider.notifier).addFiles([
          LocalAttachment(
            file: File('pubspec.yaml'),
            displayName: 'tides.txt',
          ),
        ]),
      ),
      (
        'a page',
        () => c
            .read(contextAttachmentsProvider.notifier)
            .addWeb(
              displayName: 'Tides',
              content: 'High at six.',
              url: 'https://tides.example',
            ),
      ),
    ]) {
      test('stays so with $what in it, when the denial comes after', () async {
        begin();
        await denied();
        check(on()).isTrue();
        pick(_direct(DirectModelSource.openWebUi));
        await c.pump();
        check(on()).isTrue();

        c.read(temporaryChatEnabledProvider.notifier).startNewChat();
        check(on()).isFalse();
      });

      test('is none when the denial comes before $what', () async {
        await denied();
        check(on()).isFalse();
        begin();
        pick(_direct(DirectModelSource.device));
        await c.pump();
        check(on()).isFalse();
      });
    }

    // Asked of the boxes there are, as they are: nothing of an earlier one
    // stays behind.
    for (final (what, left) in <(String, Future<void> Function())>[
      (
        'dictation that ended without words',
        () async {
          box.listening = true;
          check(c.read(messageBoxesProvider).beginNewChat).isTrue();
          box.listening = false;
        },
      ),
      (
        'words taken out again',
        () async {
          box.text = 'H';
          check(c.read(messageBoxesProvider).beginNewChat).isTrue();
          box.text = '';
        },
      ),
      (
        'a composer that has gone with its words',
        () async {
          box.text = 'H';
          check(c.read(messageBoxesProvider).beginNewChat).isTrue();
          await box.binding.dispose();
          await _Box(c).bound;
        },
      ),
    ]) {
      test('follows the account after $what', () async {
        await left();
        await denied();
        check(on()).isFalse();
      });
    }

    for (final (what, begin, end)
        in <(String, void Function(), void Function())>[
          ('words', () => box.text = 'H', () => box.text = ''),
          (
            'dictation without words',
            () => box.listening = true,
            () => box.listening = false,
          ),
          (
            'a page',
            () => c
                .read(contextAttachmentsProvider.notifier)
                .addWeb(
                  displayName: 'Tides',
                  content: 'High at six.',
                  url: 'https://tides.example',
                ),
            () => c.read(contextAttachmentsProvider.notifier).clear(),
          ),
          (
            'a file',
            () => c.read(attachedFilesProvider.notifier).addFiles([
              LocalAttachment(
                file: File('pubspec.yaml'),
                displayName: 'tides.txt',
              ),
            ]),
            () => c.read(attachedFilesProvider.notifier).clearAll(),
          ),
        ]) {
      test('follows the account again as $what in it ends', () async {
        begin();
        await denied();
        check(on()).isTrue();
        end();
        await pumpEventQueue();
        check(on()).isFalse();
      });
    }

    test('is what a new chat is once emptied, by the setting of now', () async {
      box.text = 'H';
      await denied();
      final settings = c.read(appSettingsProvider.notifier) as _Settings;
      settings.turn(false);
      pick(_direct(DirectModelSource.device));
      await c.pump();
      check(on()).isTrue();
      box.text = '';
      await pumpEventQueue();
      check(on()).isFalse();
      settings.turn(true);
      box.text = 'H';
      await pumpEventQueue();
      check(on()).isFalse();
      box.text = '';
      await pumpEventQueue();
      check(on()).isTrue();
    });

    // The native page empties the box before the message is handed over.
    test('stays so while its words are on their way', () async {
      box.text = 'H';
      await denied();
      box.binding.emptyFor(1);
      await pumpEventQueue();
      check(on()).isTrue();
      pick(_direct(DirectModelSource.openWebUi));
      await c.pump();
      check(on()).isTrue();
      // Refused, they come back.
      box.text = 'H';
      await pumpEventQueue();
      check(on()).isTrue();
    });

    test('follows again after a saved chat was on show', () async {
      c.read(temporaryChatEnabledProvider.notifier).set(false);
      final active = c.read(activeConversationProvider.notifier);
      active.set(
        Conversation(
          id: 'chat-1',
          title: 'Saved',
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        ),
      );
      await c.pump();
      check(on()).isFalse();
      // Deleted, say.
      active.clear();
      await c.pump();
      check(on()).isTrue();
      pick(_direct(DirectModelSource.device));
      await c.pump();
      check(on()).isTrue();
    });

    test('is what the user sets it to right as the new chat starts', () async {
      for (final on in [false, true]) {
        c.read(temporaryChatEnabledProvider.notifier)
          ..startNewChat()
          ..set(on);
        await c.pump();
        check(c.read(temporaryChatEnabledProvider)).equals(on);
      }
    });

    test('stays as the user set it when the box is emptied', () async {
      c.read(temporaryChatEnabledProvider.notifier).set(true);
      box.text = 'H';
      await denied();
      box.text = '';
      await pumpEventQueue();
      check(on()).isTrue();
    });

    test("follows the account whatever another chat's box holds", () async {
      final other = _Box(c, chatId: 'chat-1');
      await other.bound;
      other.text = 'And egrets?';
      await denied();
      check(on()).isFalse();
    });
  });

  test('a new chat starts temporary once the permissions arrive', () async {
    final permissions = Completer<Map<String, dynamic>>();
    final container = containerWith(permissions: () => permissions.future);
    final sub = container.listen(temporaryChatEnabledProvider, (_, _) {});
    addTearDown(sub.close);
    check(container.read(temporaryChatEnabledProvider)).isFalse();

    permissions.complete(_enforced);
    await settle(container);

    check(container.read(temporaryChatEnabledProvider)).isTrue();

    container.read(temporaryChatEnabledProvider.notifier).set(false);
    container.read(temporaryChatEnabledProvider.notifier).startNewChat();
    check(container.read(temporaryChatEnabledProvider)).isTrue();
  });

  test('an open saved chat stays saved when the permissions arrive', () async {
    final permissions = Completer<Map<String, dynamic>>();
    final container = containerWith(
      permissions: () => permissions.future,
      active: Conversation(
        id: 'chat-1',
        title: 'Saved',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ),
    );
    final sub = container.listen(temporaryChatEnabledProvider, (_, _) {});
    addTearDown(sub.close);

    permissions.complete(_enforced);
    await settle(container);

    check(container.read(temporaryChatEnabledProvider)).isFalse();
  });
}
