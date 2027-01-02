import 'package:conduit_protocol/conduit_protocol.dart';

/// What is written and not sent, of a chat or a channel.
final Map<String, Object> draftFixtures = <String, Object>{
  'draftRef': const DraftRef(folderId: 'folder-1'),
  'draftSave': const DraftSave(chatId: 'chat-7c1f0b2a', text: 'Half a thought'),
  'draftSaveItems': const DraftSave(
    folderId: 'folder-1',
    items: <DraftItemDto>[
      DraftItemDto(
        file: DraftFileDto(
          name: 'tides.csv',
          size: 2048,
          kept: '5b1c-tides.csv',
          destination: 'openWebUi',
          account: 'srv-1',
          failed: true,
          error: 'No answer',
        ),
      ),
    ],
    account: 'srv-1',
  ),
  'draft': const Draft(text: 'Half a thought'),
  'draftRefChannel': const DraftRef(
    channelId: 'channel-1',
    threadId: 'message-1',
    account: 'account-1',
  ),
  'draftSaveChannel': const DraftSave(
    channelId: 'channel-1',
    text: 'Yes, at six',
    account: 'account-1',
    answers: DraftAnswerDto(
      id: 'message-1',
      name: 'Robin',
      text: 'When is low tide?',
    ),
  ),
  'draftChannel': const Draft(
    text: 'Yes, at six',
    answers: DraftAnswerDto(id: 'message-1'),
  ),
  'draftAnswerDto': const DraftAnswerDto(id: 'message-1', name: 'Robin'),
  'draftItems': const Draft(
    text: 'Half a thought',
    items: <DraftItemDto>[
      DraftItemDto(file: DraftFileDto(name: 'tides.csv', fileId: 'file-2')),
      DraftItemDto(
        context: ContextAttachmentDto(
          id: 'note-1',
          kind: ContextAttachmentKind.note,
          name: 'Harbour',
        ),
      ),
    ],
  ),
  'draftItemDto': const DraftItemDto(
    file: DraftFileDto(name: 'tides.csv', kept: '5b1c-tides.csv'),
  ),
  'draftFileDto': const DraftFileDto(
    name: 'tides.csv',
    size: 2048,
    fileId: 'file-2',
    destination: 'openWebUi',
  ),
  'keptDraftFile': const KeptDraftFile(name: '5b1c-tides.csv'),
  'draftUnstored': const Draft(stored: false),
  'draftReturned': const Draft(
    text: 'And the ebb?',
    returned: ['5b1f0a52-7c1e-4f0e-9a53-0d2f6f0c9d11'],
  ),
  'draftSaveReturned': const DraftSave(
    chatId: 'chat-7c1f0b2a',
    returned: ['5b1f0a52-7c1e-4f0e-9a53-0d2f6f0c9d11'],
  ),
  'draftModel': const Draft(
    text: 'Half a thought',
    model: DraftModelDto(
      id: 'hermes:agent:default',
      name: 'Harbour',
      state: 'offered',
    ),
  ),
  'draftModelDto': const DraftModelDto(id: ''),
  'draftSaveModel': const DraftSave(
    text: 'Half a thought',
    model: 'hermes:agent:default',
  ),
  'composerInsertText': const ComposerInsertText(
    chatId: 'chat-7c1f0b2a',
    text: 'Summarise the packing list',
  ),
};
