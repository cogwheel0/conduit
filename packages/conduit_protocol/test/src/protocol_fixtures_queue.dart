import 'package:conduit_protocol/conduit_protocol.dart';

/// The samples of `queue.*`, spread into `protocolFixtures` where they have
/// always stood.
final Map<String, Object> queueFixtures = <String, Object>{
  'queuedDraftDto': const QueuedDraftDto(
    id: 'draft-1',
    text: 'And the north side?',
    files: <ChatFileDto>[ChatFileDto(id: 'file-2', name: 'budget.csv')],
    frozen: true,
  ),
  'queueState': const QueueState(
    chatId: 'chat-7c1f0b2a',
    drafts: <QueuedDraftDto>[
      QueuedDraftDto(id: 'draft-1', text: 'And the north side?'),
    ],
    phase: QueuePhase.admitting,
    admissionFailed: true,
    offer: true,
    sendNowOffered: true,
  ),
  'queueStateHeld': const QueueState(
    chatId: 'direct-local:5d2e',
    drafts: <QueuedDraftDto>[
      QueuedDraftDto(id: 'draft-3', text: 'And the east side?'),
    ],
    admissionFailed: true,
    refusal: 'This model takes at most 4 pictures in one message.',
    held: true,
  ),
  'queueStateFileRefused': const QueueState(
    chatId: 'chat-7c1f0b2a',
    drafts: <QueuedDraftDto>[
      QueuedDraftDto(id: 'draft-4', text: 'And the west side?'),
    ],
    admissionFailed: true,
    refusal: 'tides.txt is larger than 8 MB. Attach a smaller file.',
    refusalArgs: <String, String>{
      'reason': 'fileRefused',
      'refusal': 'fileTooLarge',
      'name': 'tides.txt',
      'limit': '8',
    },
  ),
  'queueAdd': const QueueAdd(
    chatId: 'chat-7c1f0b2a',
    text: 'And the north side?',
    fileIds: <String>['file-2'],
  ),
  'queueDraftRef': const QueueDraftRef(
    chatId: 'chat-7c1f0b2a',
    draftId: 'draft-1',
  ),
  'queueEdit': const QueueEdit(
    chatId: 'chat-7c1f0b2a',
    draftId: 'draft-1',
    text: 'And the south side?',
  ),
  'queueSendNowResult': const QueueSendNowResult(
    outcome: 'admitted',
    queue: QueueState(chatId: 'chat-7c1f0b2a'),
  ),
  'queuedAttachmentDto': const QueuedAttachmentDto(
    key: 'held-1',
    name: 'kiln-log.txt',
    status: QueuedAttachmentStatus.uploading,
  ),
  'queuedDraftDtoAttachments': const QueuedDraftDto(
    id: 'draft-2',
    text: 'And the glaze firing?',
    attachments: <QueuedAttachmentDto>[
      QueuedAttachmentDto(key: 'held-1', name: 'kiln-log.txt', image: true),
      QueuedAttachmentDto(key: 'held-2', status: QueuedAttachmentStatus.failed),
    ],
    readiness: QueueDraftReadiness.failed,
  ),
  'queueStateBusy': const QueueState(
    chatId: 'local:hermes_stored-1',
    answering: true,
    stop: true,
    hermes: QueueHermes.steer,
    firstInSession: true,
  ),
  'queueAddOpenChat': const QueueAdd(
    chatId: 'chat-7c1f0b2a',
    text: 'And the glaze firing?',
    openChat: true,
    shownTray: <String>['file:/tmp/kiln-log.txt', 'context:note-1'],
  ),
  'queueFileRef': const QueueFileRef(
    chatId: 'chat-7c1f0b2a',
    draftId: 'draft-2',
    key: 'held-1',
  ),
};
