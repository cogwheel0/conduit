@TestOn('vm')
library;

import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

final class _Catalog extends Models {
  static List<core.Model> _offers(bool images, [String name = 'A']) => [
    core.Model(
      id: 'a',
      name: name,
      capabilities: {'openrouter': true, 'image_generation': images},
    ),
    const core.Model(
      id: 'b',
      name: 'B',
      capabilities: {'image_generation': true},
    ),
  ];

  @override
  Future<List<core.Model>> build() async => _offers(false);

  void rename(String name) => state = AsyncData(_offers(false, name));

  void updateImages(bool images) => state = AsyncData(_offers(images));
}

void main() {
  test('stable ids announce image support and model name changes', () async {
    final container = ProviderContainer(
      overrides: [...signedOut, modelsProvider.overrideWith(_Catalog.new)],
    );
    addTearDown(container.dispose);
    final bus = EventBus();
    final changes = <String>[];
    bus.tap((name, _, _) {
      if (name == ConduitEvents.modelsChanged) changes.add(name);
    });
    final models = ModelsService(container, events: bus);
    addTearDown(models.dispose);
    final catalog = container.read(modelsProvider.notifier) as _Catalog;
    Future<bool> offered() async =>
        (await models.list()).showImageGenerationModel;
    expect(await offered(), isFalse);
    changes.clear();
    catalog.updateImages(true);
    expect(changes, [ConduitEvents.modelsChanged]);
    expect(await offered(), isTrue);
    changes.clear();
    catalog.updateImages(true);
    expect(changes, isEmpty);
    catalog.updateImages(false);
    expect(changes, [ConduitEvents.modelsChanged]);
    expect(await offered(), isFalse);
    changes.clear();
    catalog.rename('Tide');
    expect(changes, [ConduitEvents.modelsChanged]);
  });
}
