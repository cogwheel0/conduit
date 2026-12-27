@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// Lists one model, then whatever it is told to.
final class _Named extends Models {
  @override
  Future<List<core.Model>> build() async => const [
    core.Model(id: 'juniper-7b', name: 'Juniper'),
  ];

  void show(List<core.Model> models) => state = AsyncData(models);
}

void main() {
  test(
    'a list that names models otherwise is told once, the first one too',
    () async {
      final dir = Directory.systemTemp.createTempSync('answer-names');
      addTearDown(() => dir.delete(recursive: true));
      final runtime = await startTestCore(
        dir,
        overrides: [modelsProvider.overrideWith(_Named.new)],
      );
      addTearDown(runtime.dispose);
      final container = runtime.container;
      final bus = EventBus();
      var told = 0;
      bus.tap((event, _, _) {
        if (event == ConduitEvents.modelsRenamed) told++;
      });
      final models = ModelsService(container, events: bus);
      addTearDown(models.dispose);
      final chats = ChatsService(container, events: bus);
      Future<(int, Map<String, String>)> heard() async {
        await pumpEventQueue();
        final now = told;
        told = 0;
        final answer = await chats.answerNames(
          const AnswerNamesQuery(
            chatId: 'chat-1',
            answers: [
              AnswerToName(id: 'a', model: 'juniper-7b', modelName: 'Older'),
              AnswerToName(id: 'gone', model: 'lab/retired'),
              AnswerToName(id: 'kept', model: 'lab/retired', modelName: 'Sage'),
            ],
          ),
        );
        return (now, answer.names);
      }

      void list(List<core.Model> models) =>
          (container.read(modelsProvider.notifier) as _Named).show(models);
      const others = {'gone': 'retired', 'kept': 'Sage'};

      await container.read(modelsProvider.future);
      var (times, names) = await heard();
      check(times).equals(1);
      check(names).deepEquals({'a': 'Juniper', ...others});
      // What a model can do names nothing.
      list(const [
        core.Model(id: 'juniper-7b', name: 'Juniper', isMultimodal: true),
      ]);
      check((await heard()).$1).equals(0);
      list(const [core.Model(id: 'juniper-7b', name: 'Juniper XL')]);
      (times, names) = await heard();
      check(times).equals(1);
      check(names).deepEquals({'a': 'Juniper XL', ...others});
      list(const []);
      (times, names) = await heard();
      check(times).equals(1);
      check(names).deepEquals({'a': 'Older', ...others});
    },
  );
}
