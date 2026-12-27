@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/answer_presentations.dart'
    show writtenAnswerNames;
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
  test('a running answer goes by the id it was told of', () {
    final container = ProviderContainer(
      overrides: [modelsProvider.overrideWith(_Named.new)],
    );
    addTearDown(container.dispose);
    // LibreChat's server has named it since.
    final answer = ChatMessage(
      id: 'server-id',
      role: 'assistant',
      content: 'Basil',
      timestamp: DateTime.utc(2026),
      model: 'lab/cedar',
    );
    check(writtenAnswerNames(container, null, {'told-id': answer}))
        .deepEquals({'told-id': 'cedar'});
  });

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
      Future<(int, List<String>)> heard() async {
        await pumpEventQueue();
        final now = told;
        told = 0;
        final answer = await chats.answerNames(
          const AnswerNamesQuery(
            chatId: 'chat-1',
            answers: [
              AnswerToName(model: 'juniper-7b', modelName: 'Older'),
              AnswerToName(model: 'lab/retired'),
              AnswerToName(model: 'lab/retired', modelName: 'Sage'),
            ],
          ),
        );
        return (now, answer.names);
      }

      void list(List<core.Model> models) =>
          (container.read(modelsProvider.notifier) as _Named).show(models);
      const others = ['retired', 'Sage'];

      await container.read(modelsProvider.future);
      var (times, names) = await heard();
      check(times).equals(1);
      check(names).deepEquals(['Juniper', ...others]);
      // What a model can do names nothing.
      list(const [
        core.Model(id: 'juniper-7b', name: 'Juniper', isMultimodal: true),
      ]);
      check((await heard()).$1).equals(0);
      list(const [core.Model(id: 'juniper-7b', name: 'Juniper XL')]);
      (times, names) = await heard();
      check(times).equals(1);
      check(names).deepEquals(['Juniper XL', ...others]);
      list(const []);
      (times, names) = await heard();
      check(times).equals(1);
      check(names).deepEquals(['Older', ...others]);
    },
  );
}
