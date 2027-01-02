import 'dart:convert';

import 'package:conduit_core/features/artifacts/made_item.dart';
import 'package:conduit_core/features/hermes/services/hermes_tool_details.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/message_blocks.dart';
import 'package:test/test.dart';

void main() {
  test('a note and a canvas come after the words, and say what a click does '
      'as it is now', () {
    const id = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
    List<Map<String, dynamic>> made(String kind, String title) => [
      {
        'type': 'function_call',
        'call_id': 'c-$kind',
        'name': 'manage_$kind',
        'tool_id': 'builtin:manage_$kind',
        'arguments': '{"method":"update"}',
      },
      {
        'type': 'function_call_output',
        'call_id': 'c-$kind',
        'output': jsonEncode({'status': 'success', 'id': id, 'title': title}),
      },
    ];
    final cache = MessageBlocks();
    List<MadeItemDto> items(String title, MadeItemOpening opening) =>
        MessageBlocks.opened(
          cache.forMessage(
            ChatMessage(
              id: 'a1',
              role: 'assistant',
              content: 'High at six.',
              timestamp: DateTime(2026),
              output: [...made('note', title), ...made('canvas', 'Harbour')],
            ),
          ),
          opening,
          ofHermes: false,
          hermesIsHere: false,
        ).singleWhere((b) => b.kind == MessageBlockKind.madeItems).madeItems!;

    const nothing = MadeItemOpening(notes: false, webClient: null);
    const note = MadeItemDto(
      kind: MadeItemKindDto.note,
      id: id,
      title: 'Tides',
    );
    const canvas = MadeItemDto(
      kind: MadeItemKindDto.canvas,
      id: id,
      title: 'Harbour',
    );
    expect(items('Tides', nothing), const [note, canvas]);
    expect(
      items(
        'Tides',
        MadeItemOpening(
          notes: true,
          webClient: Uri.parse('https://chat.example.com/ai/'),
        ),
      ),
      [
        note.copyWith(opens: true),
        canvas.copyWith(
          opens: true,
          webAddress: 'https://chat.example.com/ai/canvases/$id',
        ),
      ],
    );
    expect(items('High tides', nothing).first.title, 'High tides');
  });

  test('what Hermes wanted to show on its own computer opens here only while '
      'it runs here, without reading the answer again', () {
    final cache = MessageBlocks();
    Map<String, HermesShownPlaceDto> places({
      required bool hermesIsHere,
      bool ofHermes = true,
    }) => {
      for (final block in MessageBlocks.opened(
        cache.forMessage(
          ChatMessage(
            id: 'h1',
            role: 'assistant',
            content: 'I opened the tide table.',
            timestamp: DateTime(2026),
            statusHistory: [
              for (final url in [
                'http://localhost:3000/tides',
                '/srv/demo/tides.html',
                'https://tides.example.com',
              ])
                ChatStatusUpdate(
                  action: 'hermes_tool_desktop_preview',
                  description: 'desktop_preview',
                  done: true,
                  items: [
                    hermesToolArgumentsItem({'action': 'open', 'url': url})!,
                    hermesToolResultItem(
                      HermesToolDetail.result,
                      '{"success": true}',
                      sensitiveValues: const [],
                    )!,
                  ],
                ),
            ],
          ),
        ),
        const MadeItemOpening(notes: false, webClient: null),
        ofHermes: ofHermes,
        hermesIsHere: hermesIsHere,
      ))
        for (final shown in block.hermesShown ?? const <HermesShownDto>[])
          shown.target: shown.place,
    };

    expect(places(hermesIsHere: false), {
      'http://localhost:3000/tides': HermesShownPlaceDto.hermesComputer,
      '/srv/demo/tides.html': HermesShownPlaceDto.hermesComputer,
      'https://tides.example.com': HermesShownPlaceDto.web,
    });
    expect(places(hermesIsHere: true), {
      'http://localhost:3000/tides': HermesShownPlaceDto.web,
      '/srv/demo/tides.html': HermesShownPlaceDto.hermesComputer,
      'https://tides.example.com': HermesShownPlaceDto.web,
    });
    // A tool's name alone makes no answer Hermes's.
    expect(places(hermesIsHere: true, ofHermes: false), isEmpty);
    expect((cache.misses, cache.hits), (1, 2));
  });
}
