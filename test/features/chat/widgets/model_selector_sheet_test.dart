import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conduit_core/features/chat/models/model_selector_layout.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/utils/model_sort_utils.dart';
import 'package:conduit/features/chat/widgets/model_selector_sheet.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/model_logo_catalog.dart';
import 'package:conduit/l10n/app_localizations_en.dart';

void main() {
  final l10n = AppLocalizationsEn();

  group('sortModelsWithPinnedOrder', () {
    const models = [
      Model(id: 'alpha', name: 'Alpha'),
      Model(id: 'bravo', name: 'Bravo'),
      Model(id: 'charlie', name: 'Charlie'),
      Model(id: 'delta', name: 'Delta'),
    ];

    test('moves pinned models to the top in pinned order', () {
      final sorted = sortModelsWithPinnedOrder(models, ['charlie', 'alpha']);

      check(sorted.map((model) => model.id).toList())
          .deepEquals(['charlie', 'alpha', 'bravo', 'delta']);
    });

    test('ignores stale pinned ids and keeps unpinned order stable', () {
      final sorted = sortModelsWithPinnedOrder(models, ['missing', 'delta']);

      check(sorted.map((model) => model.id).toList())
          .deepEquals(['delta', 'alpha', 'bravo', 'charlie']);
    });

    test('deduplicates pinned ids using the first pinned position', () {
      final sorted = sortModelsWithPinnedOrder(models, [
        'bravo',
        'charlie',
        ' bravo ',
      ]);

      check(sorted.map((model) => model.id).toList())
          .deepEquals(['bravo', 'charlie', 'alpha', 'delta']);
    });
  });

  test('model selector search keeps a section whose label matches', () {
    const section = ModelSelectorSection(
      label: 'Ollama',
      models: [
        Model(id: 'llama', name: 'llama3.2'),
        Model(id: 'qwen', name: 'qwen3'),
      ],
    );

    check(modelSelectorSectionForQuery(l10n, section, '')).identicalTo(section);
    check(modelSelectorSectionForQuery(l10n, section, 'olla'))
        .identicalTo(section);
    check(
      modelSelectorSectionForQuery(
        l10n,
        section,
        'qwen',
      )?.models.map((model) => model.id).toList(),
    ).isNotNull().deepEquals(['qwen']);
    check(modelSelectorSectionForQuery(l10n, section, 'gpt')).isNull();
  });

  test('model selector search matches a displayed Direct source label', () {
    final profile = DirectConnectionProfile(
      id: 'home',
      name: 'Home Ollama',
      adapterKey: 'ollama',
      baseUrl: 'http://localhost:11434',
    );
    final model = DirectModelRegistry().replaceProfileModels(profile, [
      DirectRemoteModel(id: 'shared-name'),
    ]).single;

    check(modelSelectorQueryMatches(l10n, model, 'home ollama')).isTrue();
  });

  test('model selector search finds what a row shows', () {
    final previous = installedModelLogoCatalog;
    addTearDown(() => installedModelLogoCatalog = previous);
    installedModelLogoCatalog = ModelLogoCatalog(
      logos: const {'openai': 'OpenAI'},
      names: const {'gpt-5-mini': 'GPT-5 Mini'},
    );
    const named = Model(id: 'openai/gpt-5-mini', name: 'gpt-5-mini');
    const described = Model(
      id: 'harbour',
      name: 'Harbour',
      description: 'Knows the tides',
    );

    check(modelSelectorQueryMatches(l10n, named, 'gpt-5 mini')).isTrue();
    check(modelSelectorQueryMatches(l10n, described, 'tides')).isTrue();
    check(modelSelectorQueryMatches(l10n, described, 'gpt')).isFalse();
  });

  test('custom server reasoning effort uses its configured level name', () {
    check(reasoningEffortLabelForTest(AppLocalizationsEn(), 'vendor_ultra'))
        .equals('vendor_ultra');
  });
}
