import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:conduit_core/features/chat/views/answer_links.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

void main() {
  final at = DateTime.utc(2026);
  final direct = DirectModelId.encode('profile', 'model-1');
  const hermes = '${kHermesModelIdPrefix}main';

  Conversation chat(ChatStorageKind storage) => withChatStorageProvenance(
    Conversation(id: 'tides', title: 'Tides', createdAt: at, updatedAt: at),
    storage,
  );

  for (final (name, storage, model, transport, version, expected) in [
    ('an Open WebUI answer', ChatStorageKind.openWebUi, 'm', null, null, true),
    ('a Direct answer', ChatStorageKind.openWebUi, direct, null, null, false),
    (
      'a Direct run',
      ChatStorageKind.openWebUi,
      'm',
      kDirectTransport,
      null,
      false,
    ),
    ('a Hermes answer', ChatStorageKind.openWebUi, hermes, null, null, false),
    (
      'a Hermes run',
      ChatStorageKind.openWebUi,
      'm',
      kHermesTransport,
      null,
      false,
    ),
    (
      'an Open WebUI version of a Direct answer',
      ChatStorageKind.openWebUi,
      direct,
      kDirectTransport,
      'm',
      true,
    ),
    (
      'a Direct version of an Open WebUI answer',
      ChatStorageKind.openWebUi,
      'm',
      null,
      direct,
      false,
    ),
    (
      'a Hermes version of an Open WebUI answer',
      ChatStorageKind.openWebUi,
      'm',
      null,
      hermes,
      false,
    ),
    ('a LibreChat answer', ChatStorageKind.libreChat, 'm', null, null, false),
    (
      'a chat kept on the device',
      ChatStorageKind.directLocal,
      'm',
      null,
      null,
      false,
    ),
  ]) {
    test('whose links: $name', () {
      final message = ChatMessage(
        id: 'answer',
        role: 'assistant',
        content: '',
        timestamp: at,
        model: model,
        metadata: {'transport': ?transport},
        versions: [
          if (version != null)
            ChatMessageVersion(
              id: 'earlier',
              content: '',
              timestamp: at,
              model: version,
            ),
        ],
      );
      expect(
        answerLinksAreOpenWebUi(
          chat(storage),
          message,
          versionIndex: version == null ? -1 : 0,
        ),
        expected,
      );
    });
  }

  for (final (name, record, expected) in <(String, Map<String, dynamic>, bool)>[
    (
      'its stored type',
      {
        'filename': 'a',
        'meta': {'content_type': 'image/png'},
      },
      true,
    ),
    (
      'its name, with no type',
      {
        'filename': 'chart.PNG',
        'meta': {'content_type': null},
      },
      true,
    ),
    (
      'a declared video',
      {
        'filename': 'chart.png',
        'meta': {'content_type': 'video/mp4'},
      },
      false,
    ),
    (
      'another type, whatever its name',
      {
        'filename': 'tides.png',
        'meta': {'content_type': 'application/pdf'},
      },
      false,
    ),
    for (final type in [
      'application/octet-stream; name=chart.png',
      'binary/octet-stream',
    ])
      (
        'its name, with $type',
        {
          'filename': 'chart.png',
          'meta': {'content_type': type},
        },
        true,
      ),
    (
      'any of its names',
      {'filename': 'chart.png', 'name': 'Chart'},
      true,
    ),
    ('nothing to go by', {'filename': 'png'}, false),
    ('a name the viewer may not draw', {'filename': 'chart.tiff'}, false),
    (
      'its stored type, whatever its name',
      {
        'filename': 'chart.tiff',
        'meta': {'content_type': 'image/tiff'},
      },
      true,
    ),
  ]) {
    test('a file record is an image by $name: $expected', () {
      expect(isImageFileRecord(record), expected);
    });
  }
}
