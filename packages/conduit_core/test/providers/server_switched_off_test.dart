import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _model = Model(id: 'tide', name: 'Tide');
const _member = User(
  id: 'm',
  username: 'Member',
  email: 'm@example.test',
  role: 'user',
);
final _admin = _member.copyWith(role: 'admin');

final class _Config extends BackendConfigNotifier {
  _Config(this.config);

  final BackendConfig? config;

  @override
  Future<BackendConfig?> build() async => config;
}

final _resolvedCall = FutureProvider<VoiceCallEligibility>(
  resolveVoiceCallEligibility,
);

final _mayAttach = Provider<bool>(
  (ref) => attachingAllowedFor(ref.watch, ref.watch(selectedModelProvider)),
);
final _mayAddWebPages = Provider<bool>(
  (ref) => webPagesAllowedFor(ref.watch, ref.watch(selectedModelProvider)),
);

void main() {
  final libreChat = libreChatCatalog(
    startupConfig: const <String, dynamic>{},
    endpoints: const <String, dynamic>{
      'Sample': <String, dynamic>{'order': 0},
    },
    models: const <String, List<String>>{
      'Sample': <String>['sample-model'],
    },
  ).single;
  final registry = DirectModelRegistry();
  Model direct(DirectModelSource source) {
    final profile = DirectConnectionProfile(
      id: source.name,
      name: 'Rig',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://models.example.test/v1',
    );
    return registry
        .replaceProfileModels(
          profile,
          [DirectRemoteModel(id: 'reef', name: 'Reef')],
          source: source,
          openWebUiUrlIndex: source == DirectModelSource.openWebUi ? 0 : null,
        )
        .single;
  }

  /// [permissions] null: they could not be read.
  Future<ProviderContainer> account({
    User? user,
    Model? model = _model,
    BackendConfig? config,
    Map<String, dynamic>? permissions = const {},
  }) async {
    final container = ProviderContainer(
      overrides: [
        currentUserProvider2.overrideWithValue(user ?? _member),
        selectedModelProvider.overrideWithValue(model),
        directModelRegistryProvider.overrideWithValue(registry),
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 'harbour',
            name: 'Harbour',
            url: 'https://harbour.example.test',
          ),
        ),
        backendConfigProvider.overrideWith(() => _Config(config)),
        reviewerModeProvider.overrideWithValue(false),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        userPermissionsProvider.overrideWith(
          (ref) async => permissions ?? (throw StateError('unreadable')),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    await container.read(backendConfigProvider.future);
    try {
      await container.read(userPermissionsProvider.future);
    } on StateError {
      // Unreadable.
    }
    return container;
  }

  const off = BackendConfig(serverId: 'harbour', enableImageGeneration: false);
  const on = BackendConfig(serverId: 'harbour', enableImageGeneration: true);
  final incapable = _model.copyWith(
    metadata: {
      'info': {
        'meta': {
          'capabilities': {'image_generation': false},
        },
      },
    },
  );

  group('image generation of an Open WebUI model', () {
    for (final (what, user, model, config, permission, shown) in [
      ('all on', _member, _model, on, true, true),
      ('switched off on the server', _member, _model, off, true, false),
      (
        'switched off on the server, for an admin',
        _admin,
        _model,
        off,
        true,
        false,
      ),
      ('not allowed to the account', _member, _model, on, false, false),
      ('not allowed, for an admin', _admin, _model, on, false, true),
      ('a model without it', _member, incapable, on, true, false),
      ('a model without it, for an admin', _admin, incapable, on, true, false),
      (
        'an old server that says nothing',
        _member,
        _model,
        const BackendConfig(),
        null,
        true,
      ),
      ('a server not read yet', _member, _model, null, null, true),
      (
        'another server\'s configuration, kept on the device',
        _member,
        _model,
        off.copyWith(serverId: 'inland'),
        null,
        true,
      ),
    ]) {
      test(what, () async {
        final c = await account(
          user: user,
          model: model,
          config: config,
          permissions: {
            'features': {'image_generation': ?permission},
          },
        );
        check(c.read(imageGenerationAvailableProvider)).equals(shown);
      });
    }

    test('is asked of a window\'s own model', () async {
      for (final (selected, shown) in [
        (_model, incapable),
        (incapable, _model),
      ]) {
        final c = await account(model: selected, config: on);
        check(imageGenerationAvailableFor(c.read, shown))
            .equals(shown == _model);
      }
    });

    test('has its row in Settings whatever the model can do', () async {
      final c = await account(model: incapable, config: on);
      check(c.read(openWebUiImageGenerationSwitchedOnProvider)).isTrue();
      final gone = await account(config: off);
      check(gone.read(openWebUiImageGenerationSwitchedOnProvider)).isFalse();
    });
  });

  group('what goes to a model', () {
    for (final (permission, provider) in [
      ('stt', dictationAllowedProvider),
      ('call', voiceCallAllowedProvider),
      ('file_upload', _mayAttach),
      ('web_upload', _mayAddWebPages),
    ]) {
      Map<String, dynamic> says(Object? value) => {
        'chat': {permission: ?value},
      };
      for (final (what, user, permissions, allowed) in [
        ('off', _member, says(false), false),
        ('off, for an admin', _admin, says(false), true),
        ('on', _member, says(true), true),
        ('missing', _member, says(null), true),
        ('no chat permissions', _member, const <String, dynamic>{}, true),
        ('unreadable', _member, null, true),
      ]) {
        test('$permission $what', () async {
          final c = await account(user: user, permissions: permissions);
          check(c.read(provider)).equals(allowed);
        });
      }

      test('$permission off says nothing of another backend', () async {
        for (final (model, allowed) in [
          (null, true),
          (hermesSyntheticModel(), true),
          (libreChat, true),
          (direct(DirectModelSource.device), true),
          // One the account itself holds answers to its server.
          (direct(DirectModelSource.openWebUi), false),
        ]) {
          final c = await account(model: model, permissions: says(false));
          check(because: '${model?.id}', c.read(provider)).equals(allowed);
        }
      });
    }
  });

  group('chats and their messages', () {
    // By the name each permission has on the server.
    Map<String, bool> named(OpenWebUiChatPermissions p) => {
      'delete': p.delete,
      'delete_message': p.deleteMessage,
      'edit': p.edit,
      'rate_response': p.rate,
      'regenerate_response': p.regenerate,
      'share': p.share,
      'tts': p.readAloud,
    };
    final every = named(kEveryChatPermission);

    test('each permission switches off its own', () async {
      for (final permission in every.keys) {
        final chat = {
          'chat': {permission: false},
        };
        final c = await account(permissions: chat);
        check(because: permission, named(c.read(openWebUiChatPermissionsProvider)))
            .deepEquals({...every, permission: false});
        final admin = await account(user: _admin, permissions: chat);
        check(
          because: '$permission, for an admin',
          named(admin.read(openWebUiChatPermissionsProvider)),
        ).deepEquals(every);
      }
    });

    test('what the server has not said is permitted', () async {
      for (final permissions in <Map<String, dynamic>?>[
        null,
        const {},
        const {'chat': <String, dynamic>{}},
      ]) {
        final c = await account(permissions: permissions);
        check(named(c.read(openWebUiChatPermissionsProvider)))
            .deepEquals(every);
      }
    });

    test('a server that takes no ratings takes none from an admin', () async {
      for (final (serverId, rate) in [('harbour', false), ('other', true)]) {
        final c = await account(
          user: _admin,
          config: BackendConfig(serverId: serverId, enableMessageRating: false),
        );
        check(c.read(openWebUiChatPermissionsProvider).rate).equals(rate);
      }
    });
  });

  group('a call from outside the app', () {
    ProviderContainer cold(
      Future<Map<String, dynamic>> Function() read, {
      Model model = _model,
    }) {
      final container = ProviderContainer(
        overrides: [
          currentUserProvider2.overrideWithValue(_member),
          selectedModelProvider.overrideWithValue(model),
          reviewerModeProvider.overrideWithValue(false),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.authenticated,
          ),
          userPermissionsProvider.overrideWith((ref) => read()),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    test('waits for the permissions, and says it is not allowed', () async {
      final permissions = Completer<Map<String, dynamic>>();
      final call = cold(() => permissions.future).read(_resolvedCall.future);
      permissions.complete({
        'chat': {'call': false},
      });
      check((await call).refusal).equals(VoiceCallRefusal.notAllowed);
    });

    test('of a LibreChat model asks no Open WebUI permissions', () async {
      final asked = <void>[];
      final c = cold(() {
        asked.add(null);
        return Completer<Map<String, dynamic>>().future;
      }, model: libreChat);
      check((await c.read(_resolvedCall.future)).refusal)
          .equals(VoiceCallRefusal.backendUnsupported);
      check(asked).isEmpty();
    });

    test('starts when the permissions cannot be read', () async {
      final c = cold(() async => throw StateError('unreadable'));
      check((await c.read(_resolvedCall.future)).canStart).isTrue();
    });
  });
}
