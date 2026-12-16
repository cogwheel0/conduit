import 'package:conduit_protocol/conduit_protocol.dart';

final sectionGroupFixtures = <String, Object>{
  'messageBlockGrouped': const MessageBlockDto(
    kind: MessageBlockKind.reasoning,
    title: ReasoningTitle.thinking,
    pending: true,
    body: 'Comparing the two tide tables.',
    group: SectionGroupDto(
      id: '1',
      step: 2,
      tools: <ToolCountDto>[ToolCountDto(name: 'tide_table')],
    ),
  ),
  'sectionGroup': const SectionGroupDto(
    id: '0',
    step: 3,
    tools: <ToolCountDto>[
      ToolCountDto(name: 'web_search', count: 2),
      ToolCountDto(name: 'fetch_page'),
    ],
    analyses: 1,
    failed: 1,
    denied: 1,
  ),
  'toolCount': const ToolCountDto(name: 'web_search', count: 2),
};
