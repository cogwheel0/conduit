import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/composer_availability.dart';
import 'package:conduit_core/features/chat/composer/composer_mentions.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Skills are Open WebUI's: `$` offers them, and a picked one does something, only in a
/// message to a model its server runs. For any other the box says so.
void main() {
  Model direct(String adapterKey, String baseUrl) =>
      DirectModelRegistry().replaceProfileModels(
        DirectConnectionProfile(
          id: 'harbour',
          name: 'Harbour',
          adapterKey: adapterKey,
          baseUrl: baseUrl,
        ),
        [DirectRemoteModel(id: 'tides')],
      ).single;
  final libreChat = libreChatCatalog(
    startupConfig: const <String, dynamic>{},
    endpoints: const <String, dynamic>{
      'Ollama': {'order': 1, 'type': 'custom'},
    },
    models: const {
      'Ollama': ['llama3.2'],
    },
  ).single;
  const picked = [
    ComposerMention(
      start: 0,
      end: 12,
      id: 'tide-tables',
      label: 'Tide Tables',
      kind: ComposerMentionKind.skill,
    ),
    ComposerMention(start: 13, end: 20, id: 'kestrel', label: 'Kestrel'),
  ];

  for (final (backend, model, takes) in [
    ('no model yet', null, true),
    ('Open WebUI', const Model(id: 'kestrel', name: 'Kestrel'), true),
    ('LibreChat', libreChat, false),
    (
      'a Direct connection',
      direct(kOllamaAdapterKey, 'http://localhost:1'),
      false,
    ),
    ('Apple', direct(kApplePccAdapterKey, kApplePccBaseUrl), false),
    ('Hermes', hermesSyntheticModel(), false),
  ]) {
    test(backend, () {
      final container = ProviderContainer(
        overrides: [openWebUiAccountAvailableProvider.overrideWithValue(true)],
      );
      addTearDown(container.dispose);
      check(composerSkillsAvailable(container.read, model)).equals(takes);
      check(skillsLeftOut(picked, model))
          .deepEquals(takes ? const [] : const ['Tide Tables']);
    });
  }
}
