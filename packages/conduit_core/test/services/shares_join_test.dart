import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/share_import.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Selected extends SelectedModel {
  _Selected(this.model);

  final Model model;

  @override
  Model? build() => model;
}

/// No discovery prunes the test's model.
final class _IdleDiscovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

void main() {
  test('a share that came behind another adds its words and files to the same '
      'new chat, but not to one opened since', () async {
    final root = await Directory.systemTemp.createTemp('synthetic-shares-');
    addTearDown(() => root.delete(recursive: true));
    final registry = DirectModelRegistry();
    final model = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'device',
        name: 'Device',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://provider.example/v1',
      ),
      [DirectRemoteModel(id: 'model')],
    ).single;
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        appDatabaseProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(_IdleDiscovery.new),
        selectedModelProvider.overrideWith(() => _Selected(model)),
        defaultModelProvider.overrideWith((_) async => model),
      ],
    );
    addTearDown(container.dispose);
    container
      ..listen(activeConversationProvider, (_, _) {})
      ..listen(attachedFilesProvider, (_, _) {})
      ..listen(prefilledInputTextProvider, (_, _) {});
    final uploads = Provider(
      (ref) => MediaUploadCoordinator(
        ref,
        convertImage: (_) async => null,
        encodeImage: (_) async => null,
        imageSize: (_) async => null,
        cacheImage: (_, _, _, _) {},
      ),
    );
    var copies = 0;
    IncomingShare share(String words) => IncomingShare(
      text: words,
      filePaths: [
        (File('${root.path}/$words.txt')..writeAsStringSync(words)).path,
      ],
    );
    Future<void> take(IncomingShare share, {IncomingShare? after}) async {
      final result = await container.read(shareImportProvider).process(
        share,
        after: after,
        attachmentsAvailable: () => true,
        nativeStagingRootResolver: () async => null,
        incomingFileStager: (path) async {
          final copy = '${root.path}/${copies++}-${path.split('/').last}';
          return (file: await File(path).copy(copy), copied: true);
        },
        stagedFileRollback: (path) async {
          await File(path).delete();
          return ShareStagingFileCleanupResult.removed;
        },
        uploads: () => container.read(uploads),
      );
      check(result).equals(SharedPayloadProcessResult.processed);
    }

    int files() => container.read(attachedFilesProvider).length;
    final prefilled = container.read(prefilledInputTextProvider.notifier);
    // What the message box is given, and whether below what it holds.
    (String?, bool) words() =>
        (container.read(prefilledInputTextProvider), prefilled.below);

    final [tides, lamps, nets, sails] = [
      for (final words in ['Tides', 'Lamps', 'Nets', 'Sails']) share(words),
    ];
    await take(tides);
    await take(lamps, after: tides);
    check(words()).equals(('Tides\n\nLamps', false));
    check(files()).equals(2);

    // Tried again once the message box has them, they do not come again.
    prefilled.clear();
    await take(lamps, after: tides);
    check(words().$1).isNull();

    void open() => container
        .read(activeConversationProvider.notifier)
        .set(
          withChatStorageProvenance(
            Conversation(
              id: 'direct-local:1',
              title: 'Harbour',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
            ChatStorageKind.directLocal,
          ),
        );
    // And in a chat of its own once another is open.
    open();
    await take(lamps, after: tides);
    check(container.read(activeConversationProvider)).isNull();
    check(words()).equals(('Lamps', false));

    // One that joins goes below what the message box holds by then.
    prefilled.clear();
    await take(nets, after: lamps);
    check(words()).equals(('Nets', true));
    check(files()).equals(2);

    // Not in the new chat the user began since.
    prefilled.clear();
    startNewChat(container);
    await take(sails, after: nets);
    check(words()).equals(('Sails', false));
  });
}
