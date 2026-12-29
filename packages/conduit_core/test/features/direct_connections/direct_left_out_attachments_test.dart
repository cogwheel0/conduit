import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:test/test.dart';

void main() {
  final words = CoreStrings.of('en');
  Map<String, dynamic> picture(int byte, [String? name]) => {
    'type': 'image',
    'url': 'data:image/png;base64,AAA$byte',
    'name': ?name,
  };
  final lostPdf = {
    'type': 'file',
    'source': 'direct_openrouter_pdf',
    'url': '${kDirectOpenRouterPdfAttachmentPrefix}lost',
    'name': 'tides.pdf',
  };
  // Came with the chat from another device: without its text, signed there.
  final foreignDocument = {
    'type': 'file',
    'source': 'direct_local',
    'id': 'ddoc_0123456789abcdef01234567',
    'url': '${kDirectLocalDocumentAttachmentPrefix}foreign',
    'name': 'moon.txt',
  };
  ChatMessage message(
    String role, {
    List<Map<String, dynamic>>? files,
    List<ChatStatusUpdate> statuses = const [],
  }) => ChatMessage(
    id: '$role-${files.hashCode}-${statuses.hashCode}',
    role: role,
    content: 'Text',
    timestamp: DateTime.utc(2026),
    files: files,
    statusHistory: statuses,
  );

  ChatStatusUpdate? of(
    List<DirectChatMessage> request,
    List<ChatMessage> messages,
  ) => attachmentsLeftOutStatus(
    directAttachmentsLeftOut(request, messages: messages),
    messages: messages,
    words: words,
  );

  /// What the request for the answer to the last of [messages] says it left
  /// out, with room for one picture.
  Future<ChatStatusUpdate?> left(List<ChatMessage> messages) async {
    final request = await buildDirectChatMessages(
      messages: messages,
      maxImages: 1,
      directDocumentVerificationKey: List.filled(32, 7),
    );
    return of(request, messages);
  }

  test('names one attachment and counts several, as the request left them '
      'out', () async {
    final question = message('user', files: [picture(9, 'egret.png')]);
    for (final (files, said) in [
      ([picture(1, 'heron.png')], words.attachmentLeftOut('heron.png')),
      ([lostPdf], words.attachmentLeftOut('tides.pdf')),
      ([foreignDocument], words.attachmentLeftOut('moon.txt')),
      ([picture(1)], words.attachmentsLeftOut(1)),
      ([picture(1, 'heron.png'), lostPdf], words.attachmentsLeftOut(2)),
    ]) {
      final status = await left([message('user', files: files), question]);
      check(status).isNotNull()
        ..has((s) => s.description, 'description').equals(said)
        ..has((s) => s.done, 'done').equals(true);
    }
    check(await left([message('user'), question])).isNull();
  });

  test('a file that is not on this device refuses the answer to its own '
      'question', () async {
    for (final (file, name) in [
      (lostPdf, 'tides.pdf'),
      (foreignDocument, 'moon.txt'),
    ]) {
      await check(left([message('user', files: [file])]))
          .throws<DirectFileRefusedException>(
            (it) => it.has((e) => e.refusal, 'refusal')
              ..has((r) => r.reason, 'reason')
                  .equals(FileRefusalReason.fileUnreadable)
              ..has((r) => r.name, 'name').equals(name),
          );
    }
  });

  test('a picture goes by its id where its address is no text', () async {
    final heron = {
      ...picture(1, 'heron.png'),
      'url': {'path': '/heron.png'},
      'id': picture(1)['url'],
    };
    check(await left([message('user', files: [heron])])).isNull();
    final said = await left([
      message('user', files: [heron]),
      message('user', files: [picture(2)]),
    ]);
    check(said?.description).equals(words.attachmentLeftOut('heron.png'));

    // As Open WebUI stores the chat, and it is read from there.
    final question = {
      'id': 'u1',
      'parentId': null,
      'childrenIds': <String>[],
      'role': 'user',
      'content': 'Which bird?',
      'timestamp': 1,
      'files': [heron],
    };
    final read = parseFullConversationModel({
      'id': 'c1',
      'title': 'Birds',
      'updated_at': 1,
      'created_at': 1,
      'chat': {
        'history': {
          'messages': {'u1': question},
          'currentId': 'u1',
        },
        'messages': [question],
      },
    }).messages;
    check(read.single.files).isNotNull().length.equals(1);
    check(read.single.attachmentIds).isNull();
    check(await left(read)).isNull();
  });

  test('says each once: an earlier answer has said the ones before', () async {
    final chat = [
      message('user', files: [picture(1, 'heron.png')]),
      message('assistant'),
      message('user', files: [picture(2, 'egret.png')]),
    ];
    final first = await left(chat);
    chat.add(message('assistant', statuses: [first!]));

    check(await left([...chat, message('user')])).isNull();
    final next = await left([
      ...chat,
      message('user', files: [picture(3, 'ibis.png')]),
    ]);
    check(next?.description).equals(words.attachmentLeftOut('egret.png'));
  });

  test('tells two attachments of one name apart', () async {
    final chat = [
      message('user', files: [picture(1, 'photo.png')]),
      message('user', files: [picture(2, 'photo.png')]),
    ];
    final first = (await left(chat))!;
    // As it comes back from storage.
    chat.add(
      message(
        'assistant',
        statuses: [
          ChatStatusUpdate.fromJson(
            jsonDecode(jsonEncode(first)) as Map<String, dynamic>,
          ),
        ],
      ),
    );
    final next = await left([
      ...chat,
      message('user', files: [picture(3, 'photo.png')]),
    ]);
    check(next?.description).equals(words.attachmentLeftOut('photo.png'));
  });

  test(
    'counts a picture once that a message lists as file and by id',
    () async {
      final listed = message(
        'user',
        files: [
          {
            'type': 'image',
            'id': 'heron',
            'url': '/files/heron',
            'name': 'h.png',
          },
        ],
      ).copyWith(attachmentIds: ['heron']);
      final status = await left([
        listed,
        message('user', files: [picture(9)]),
      ]);
      check(status?.description).equals(words.attachmentLeftOut('h.png'));
    },
  );

  test('counts a picture sent twice that has no room as two', () async {
    final messages = [
      message(
        'user',
        files: [
          for (final id in ['one', 'two']) {'type': 'image', 'url': id},
        ],
      ),
      message('user'),
    ];
    final request = await buildDirectChatMessages(
      messages: messages,
      resolveImage: (_, _) async => picture(1)['url'] as String,
      maxDecodedImageBytes: 1,
    );
    check(of(request, messages)?.description)
        .equals(words.attachmentsLeftOut(2));
  });

  test('names what went with a turn cut to fit the context', () async {
    final messages = [
      message('user', files: [picture(1, 'heron.png')]),
      message('assistant'),
      message('user'),
    ];
    final request = await buildDirectChatMessages(messages: messages);
    check(of(request, messages)).isNull();
    final cut = fitDirectContextMessages(request, maxTokens: 100);
    check(of(cut, messages)?.description)
        .equals(words.attachmentLeftOut('heron.png'));
  });
}
