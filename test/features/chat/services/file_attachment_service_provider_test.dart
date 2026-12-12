import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit_core/features/chat/composer/attach_owner.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart'
    show LocalAttachment;
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final Model _libreChatModel = libreChatCatalog(
  startupConfig: const <String, dynamic>{},
  endpoints: const <String, dynamic>{
    'Sample': <String, dynamic>{'order': 0},
  },
  models: const <String, List<String>>{
    'Sample': <String>['sample-model'],
  },
).single;

/// The pickers open through this service; with only a LibreChat account
/// there is no Open WebUI API, and its files go to LibreChat instead.
void main() {
  ProviderContainer containerFor(
    Model model, {
    required LibreChatApiService? libreChat,
  }) {
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWithValue(model),
        libreChatApiServiceProvider.overrideWithValue(libreChat),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('a signed-in LibreChat model opens the pickers without Open WebUI', () {
    final client = LibreChatHttpClient(
      server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
    );
    addTearDown(client.close);
    final container = containerFor(
      _libreChatModel,
      libreChat: LibreChatApiService(client),
    );

    expect(
      container.read(fileAttachmentServiceProvider),
      isA<FileAttachmentService>(),
    );
  });

  test('a LibreChat model with no signed-in server opens none', () {
    final container = containerFor(_libreChatModel, libreChat: null);

    expect(container.read(fileAttachmentServiceProvider), isNull);
  });

  group('a pick is taken as the composer takes its own', () {
    late Directory folder;
    late List<String> added;
    late List<String> uploaded;
    late List<String> discarded;

    setUp(() async {
      folder = await Directory.systemTemp.createTemp('picked-test');
      addTearDown(() => folder.delete(recursive: true));
      added = [];
      uploaded = [];
      discarded = [];
    });

    Future<LocalAttachment> picked(String name, int bytes) async {
      final file = File('${folder.path}/$name');
      await file.writeAsBytes(List.filled(bytes, 1));
      return LocalAttachment(file: file, displayName: name);
    }

    Future<bool> accept(
      List<LocalAttachment> picks, {
      bool convertImages = false,
      bool staged = true,
      bool Function()? owns,
    }) => acceptPickedAttachments(
      picks,
      convertImages: convertImages,
      owns: owns ?? () => true,
      convert: (pick) async => LocalAttachment(
        file: pick.file,
        displayName: '${pick.displayName}.jpg',
      ),
      addFiles: (attachments) =>
          added.addAll(attachments.map((a) => a.displayName)),
      upload: (attachment, size) async =>
          uploaded.add('${attachment.displayName} $size'),
      discardStaged: staged ? (path) async => discarded.add(path) : null,
    );

    test('files and photos are added and each uploads with its size', () async {
      final note = await picked('tides.txt', 12);
      final photo = await picked('shore.png', 30);
      check(await accept([note, photo])).isTrue();
      check(added).deepEquals(['tides.txt', 'shore.png']);
      check(uploaded).deepEquals(['tides.txt 12', 'shore.png 30']);
      check(discarded).isEmpty();
    });

    test('a pick that comes back after its chat, account or model changed is '
        'not taken, and its staged copies go', () async {
      final photo = await picked('shore.png', 30);
      var owned = true;
      check(
        await accept([photo], convertImages: true, owns: () => owned = false),
      ).isFalse();
      check(owned).isFalse();
      check(added).isEmpty();
      check(uploaded).isEmpty();
      check(discarded).deepEquals([photo.file.path]);
    });

    // The native page's paste is taken for the owner its generation was
    // issued with (`PasteOwners`), as a pick for the one its picker opened
    // with: the account and session too, which no generation tracks.
    test('a paste whose account changed before it arrived is not taken: '
        'nothing reaches the tray or uploads, and its copies go', () async {
      var account = 'paper/session-1';
      final generations = AttachGenerations()..observe(chat: null, model: 'm1');
      final pastes = PasteOwners<String>();
      final pasted = pastes.issue(
        generations,
        capture: () => account,
        holds: (owner) => owner == account,
      );
      final photo = await picked('pasted.png', 30);

      account = 'ink/session-1';
      final owner = pastes.owner(pasted);
      check(
        await accept([photo], owns: () => owner != null && owner == account),
      ).isFalse();
      check(added).isEmpty();
      check(uploaded).isEmpty();
      check(discarded).deepEquals([photo.file.path]);
    });

    test('a converted pick uploads before its staged original is cleaned up, '
        'so a removal meanwhile finds its upload', () async {
      final heic = await picked('shore.heic', 30);
      final converted = File('${folder.path}/converted.jpg');
      await converted.writeAsBytes(List.filled(20, 1));
      List<String>? uploadedAtCleanup;
      final accepted = await acceptPickedAttachments(
        [heic],
        convertImages: true,
        owns: () => true,
        convert: (pick) async =>
            LocalAttachment(file: converted, displayName: 'shore.jpg'),
        addFiles: (attachments) =>
            added.addAll(attachments.map((a) => a.displayName)),
        upload: (attachment, size) async =>
            uploaded.add(attachment.displayName),
        discardStaged: (path) async => uploadedAtCleanup ??= [...uploaded],
      );
      check(accepted).isTrue();
      check(uploadedAtCleanup).isNotNull().deepEquals(['shore.jpg']);
    });

    test('photos are converted first when the picker did not', () async {
      final photo = await picked('shore.heic', 30);
      check(await accept([photo], convertImages: true)).isTrue();
      check(added).deepEquals(['shore.heic.jpg']);
    });

    test('an image over 20 MB refuses the whole pick, silently, and the '
        "page's staged copies go", () async {
      final note = await picked('tides.txt', 12);
      final huge = await picked('cliff.png', 20 * 1024 * 1024 + 1);
      check(await accept([note, huge])).isFalse();
      check(added).isEmpty();
      check(uploaded).isEmpty();
      check(discarded).deepEquals([note.file.path, huge.file.path]);
    });

    test('a converted pick keeps only the converted file: the staged original '
        'goes at once, and a pick kept as it is loses nothing', () async {
      final heic = await picked('shore.heic', 30);
      final note = await picked('tides.txt', 12);
      final converted = File('${folder.path}/converted.jpg');
      await converted.writeAsBytes(List.filled(20, 1));
      final accepted = await acceptPickedAttachments(
        [heic, note],
        convertImages: true,
        owns: () => true,
        convert: (pick) async =>
            LocalAttachment(file: converted, displayName: 'shore.jpg'),
        addFiles: (attachments) =>
            added.addAll(attachments.map((a) => a.file.path)),
        upload: (attachment, size) async {},
        discardStaged: (path) async => discarded.add(path),
      );
      check(accepted).isTrue();
      check(added).deepEquals([converted.path, note.file.path]);
      check(discarded).deepEquals([heic.file.path]);
    });

    test(
      "the composer's own picks are left where its picker put them",
      () async {
        final huge = await picked('cliff.png', 20 * 1024 * 1024 + 1);
        check(await accept([huge], staged: false)).isFalse();
        check(await huge.file.exists()).isTrue();
      },
    );
  });
}
