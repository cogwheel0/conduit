import 'dart:io';

import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

const _megabyte = 1024 * 1024;

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example.test',
  );
}

class _Selected extends SelectedModel {
  @override
  Model? build() => hermesSyntheticModel();
}

/// A PDF of [megabytes] MB, in memory.
class _Pdf extends Fake implements File {
  _Pdf(this.megabytes);

  final int megabytes;

  @override
  Stream<List<int>> openRead([int? start, int? end]) => Stream.fromIterable([
    for (var i = 0; i < megabytes; i++)
      List.filled(_megabyte, 0x20)..setAll(0, '%PDF-'.codeUnits),
  ]);
}

/// A Hermes API server, its model picked.
ProviderContainer hermesSelected() {
  final container = ProviderContainer(
    overrides: [
      hermesConfigProvider.overrideWith(_Hermes.new),
      hermesApiServiceProvider.overrideWithValue(null),
      hermesCapabilitiesProvider.overrideWith(
        (ref) async => const HermesCapabilities(inputFiles: true),
      ),
      selectedModelProvider.overrideWith(_Selected.new),
      temporaryChatEnforcedProvider.overrideWithValue(false),
      appSettingsProvider.overrideWithValue(const AppSettings()),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

/// A Hermes API server takes 8 MB in one file and 16 MB in all.
void main() {
  test('nothing is prepared for a Hermes model picked after the message went '
      'to another', () async {
    final prepared = await prepareHermesTurn(
      hermesSelected(),
      text: 'When is high tide?',
      attachmentIds: null,
      attachmentStates: const [],
      model: const Model(id: 'finch', name: 'Finch'),
    );
    expect(prepared, isNull);
  });

  for (final (sizes, refusal) in [
    // Any of the others gone, the last is still too large.
    (
      [6, 6, 9],
      const FileRefusal(
        FileRefusalReason.fileTooLarge,
        name: 'tides-2.pdf',
        limit: 8,
      ),
    ),
    (
      [6, 6, 5],
      const FileRefusal(FileRefusalReason.tooLargeTogether, limit: 16),
    ),
    ([8, 8], null),
  ]) {
    test('files of ${sizes.join(', ')} MB', () async {
      final container = hermesSelected();
      final files = [
        for (final (i, size) in sizes.indexed)
          FileUploadState(
            file: _Pdf(size),
            fileName: 'tides-$i.pdf',
            fileSize: size * _megabyte,
            progress: 1,
            status: FileUploadStatus.completed,
            fileId: 'hermes-local:$i',
          ),
      ];
      final prepared = prepareHermesTurn(
        container,
        text: 'When is high tide?',
        attachmentIds: [for (final file in files) file.fileId!],
        attachmentStates: files,
        model: hermesSyntheticModel(),
      );
      if (refusal == null) {
        expect((await prepared)?.input, isA<HermesMultimodalChatInput>());
        return;
      }
      await expectLater(
        prepared,
        throwsA(
          isA<HermesChatInputException>().having(
            (error) => error.refusal,
            'refusal',
            refusal,
          ),
        ),
      );
    });
  }
}
