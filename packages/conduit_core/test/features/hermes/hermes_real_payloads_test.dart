import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/transcript_time_lines.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/models/hermes_toolset.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show kHermesModelSwitchKeptKey, kHermesRowIdMeta;
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_stream_parser.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

/// These fixtures are real responses captured from a live Hermes Agent server
/// (hermes.cogwheel.app), so the parsers stay locked to the actual wire format.
void main() {
  test('capabilities: real payload resolves suffixed flags', () {
    final caps = HermesCapabilities.fromJson({
      'features': {
        'run_approval_response': true,
        'approval_events': true,
        'responses_api': true,
        'responses_streaming': true,
        'skills_api': true,
        'session_resources': true,
        'session_fork': true,
        'jobs_admin': false,
      },
      'endpoints': {
        'toolsets': {'method': 'GET', 'path': '/v1/toolsets'},
        'responses': {'method': 'POST', 'path': '/v1/responses'},
        'sessions': {'method': 'GET', 'path': '/api/sessions'},
      },
    });
    check(caps.runApproval).isTrue();
    check(caps.skills).isTrue();
    check(caps.sessions).isTrue();
    check(caps.toolsets).isTrue();
    check(caps.jobs).isTrue(); // list surface shown
    // `jobs_admin: false` is static on every API server; /api/jobs writes
    // still work with the bearer key.
    check(caps.jobsAdmin).isTrue();
    check(caps.inputImages).isTrue();
    check(caps.inputFiles).isFalse(); // /v1/responses rejects file parts
  });

  test('toolsets: real payload parses tools', () {
    final ts = HermesToolset.fromJson({
      'name': 'web',
      'label': '🔍 Web Search & Scraping',
      'description': 'web_search, web_extract',
      'enabled': true,
      'configured': true,
      'tools': ['web_extract', 'web_search'],
    });
    check(ts!.tools).deepEquals(['web_extract', 'web_search']);
    check(ts.enabled).isTrue();
  });

  test('session summary: float-epoch last_active + preview', () {
    final s = HermesSessionSummary.fromJson({
      'id': '20260620_092744_a2de784a',
      'source': 'telegram',
      'title': 'Troubleshooting Missing Handoff File',
      'started_at': 1781947664.2978716,
      'last_active': 1781947724.5275855,
      'preview': 'cat: /Users/cogwheel/... No such file',
    });
    check(s!.updatedAt).isNotNull();
    check(s.updatedAt!.millisecondsSinceEpoch).equals(1781947724528);
    check(s.preview).equals('cat: /Users/cogwheel/... No such file');
    check(s.source).equals('telegram');
  });

  test('session summary: null title falls back', () {
    final s = HermesSessionSummary.fromJson({
      'id': 'cron_x',
      'source': 'cron',
      'title': null,
      'last_active': 1781946301.77,
    });
    check(s!.title).equals('Untitled session');
  });

  test(
    'message mapper: skips session_meta, parses numeric-string timestamps',
    () {
      final messages = hermesMessagesToChatMessages([
        {
          'id': '367',
          'role': 'user',
          'content': 'hi',
          'timestamp': '1781947673.7',
        },
        {
          'id': '368',
          'role': 'assistant',
          'content': 'hello',
          'timestamp': '1781947673.71',
        },
        {'id': '369', 'role': 'session_meta', 'content': 'None'},
      ], modelId: 'hermes:agent:default');
      check(messages).has((m) => m.length, 'length').equals(2);
      check(messages[0].timestamp.year).equals(2026);
      check(messages[1].role).equals('assistant');
    },
  );

  test('job: nested schedule object + name', () {
    final job = HermesJob.fromJson({
      'id': '2baeace557ae',
      'name': 'Monitor mentions',
      'prompt': 'long prompt...',
      'schedule': {'kind': 'cron', 'expr': '0 9 * * *', 'display': '0 9 * * *'},
      'schedule_display': '0 9 * * *',
      'enabled': true,
      'last_status': 'ok',
      'next_run_at': '2026-06-21T09:00:00+00:00',
    });
    check(job!.schedule).equals('0 9 * * *');
    check(job.displayName).equals('Monitor mentions');
    check(job.enabled).isTrue();
    check(job.nextRun).isNotNull();
  });

  test(
    'SSE: decodes a Uint8List byte stream (Dio shape) without variance error',
    () async {
      // Dio delivers Stream<Uint8List>; runEvents casts to Stream<List<int>>.
      final bytes = utf8.encode(
        'data: {"event":"message.delta","delta":"hi"}\n\n'
        'data: {"event":"run.completed","output":"hi"}\n\n',
      );
      final uint8Stream = Stream<Uint8List>.value(Uint8List.fromList(bytes));
      final events = await parseHermesRunStream(uint8Stream.cast<List<int>>())
          .toList();
      check(events.first)
          .isA<HermesTokenDelta>()
          .has((e) => e.content, 'content')
          .equals('hi');
      check(events.last).isA<HermesRunDone>();
    },
  );

  test('SSE: real tool.started / tool.completed events', () async {
    final frames = [
      'data: {"event":"tool.started","tool":"terminal","preview":"python3 ..."}\n\n',
      'data: {"event":"tool.completed","tool":"terminal","duration":"0.3","error":"False"}\n\n',
    ];
    final events = await parseHermesRunStream(
      Stream<List<int>>.fromIterable(frames.map(utf8.encode)),
    ).toList();

    check(events[0]).isA<HermesToolProgress>()
      ..has((e) => e.toolName, 'toolName').equals('terminal')
      ..has((e) => e.done, 'done').isFalse()
      ..has((e) => e.detail, 'detail').equals('python3 ...');
    check(events[1]).isA<HermesToolProgress>()
      ..has((e) => e.toolName, 'toolName').equals('terminal')
      ..has((e) => e.done, 'done').isTrue();
  });

  test(
    'SSE: real message.delta / reasoning.available / run.completed',
    () async {
      final frames = [
        'data: {"event":"message.delta","run_id":"r","delta":"pong"}\n\n',
        'data: {"event":"reasoning.available","run_id":"r","text":"pong"}\n\n',
        'data: {"event":"run.completed","run_id":"r","output":"pong","usage":{"total_tokens":1}}\n\n',
      ];
      final events = await parseHermesRunStream(
        Stream<List<int>>.fromIterable(frames.map(utf8.encode)),
      ).toList();

      // message.delta → token; reasoning.available skipped (would duplicate);
      // run.completed → final output fallback + done.
      check(events[0])
          .isA<HermesTokenDelta>()
          .has((e) => e.content, 'content')
          .equals('pong');
      check(events.any((e) => e is HermesReasoningDelta)).isFalse();
      check(events.whereType<HermesFinalOutput>().single.text).equals('pong');
      check(events.last).isA<HermesRunDone>();
    },
  );

  test('SSE: real Responses created / delta / completed envelopes', () async {
    final created = {
      'type': 'response.created',
      'sequence_number': 0,
      'response': {
        'id': 'resp_123',
        'object': 'response',
        'status': 'in_progress',
        'created_at': 1781947673,
        'model': 'hermes-agent',
        'output': <dynamic>[],
      },
    };
    final delta = {
      'type': 'response.output_text.delta',
      'sequence_number': 1,
      'item_id': 'msg_123',
      'output_index': 0,
      'content_index': 0,
      'delta': 'hello',
      'logprobs': <dynamic>[],
    };
    final completed = {
      'type': 'response.completed',
      'sequence_number': 2,
      'response': {
        'id': 'resp_123',
        'object': 'response',
        'status': 'completed',
        'created_at': 1781947673,
        'model': 'hermes-agent',
        'output': [
          {
            'type': 'message',
            'role': 'assistant',
            'content': [
              {'type': 'output_text', 'text': 'hello'},
            ],
          },
        ],
        'usage': {'input_tokens': 1, 'output_tokens': 1, 'total_tokens': 2},
      },
    };
    final frames = [
      'event: response.created\n'
          'data: ${jsonEncode(created)}\n\n',
      'event: response.output_text.delta\n'
          'data: ${jsonEncode(delta)}\n\n',
      'event: response.completed\n'
          'data: ${jsonEncode(completed)}\n\n',
    ];

    final events = await parseHermesResponseStream(
      Stream<List<int>>.fromIterable(frames.map(utf8.encode)),
    ).toList();

    check(events.whereType<HermesResponseCreated>().map((e) => e.responseId))
        .deepEquals(['resp_123', 'resp_123']);
    check(events.whereType<HermesLifecycle>().single.status).equals('created');
    check(events.whereType<HermesTokenDelta>().single.content).equals('hello');
    check(events.whereType<HermesFinalOutput>().single.text).equals('hello');
    check(events.last).isA<HermesRunDone>();
  });

  group('message ids across reads', () {
    ChatMessage message(
      String id,
      String role,
      String text, {
      String? error,
    }) => ChatMessage(
          id: id,
          role: role,
          content: text,
          timestamp: DateTime.utc(2026, 11, 11),
          error: error == null ? null : ChatMessageError(content: error),
        );

    test('a chat read again keeps its names turn by turn, for Retry', () {
      // The chat's scope: one answer a turn, the last one a live failure.
      final scope = <ChatMessage>[
        message('q1', 'user', 'Make a plan for the picnic'),
        message('a1', 'assistant', 'The plan is drafted.'),
        message('q2', 'user', 'Book the ferry'),
        message('a2', 'assistant', '', error: 'Rate limit exceeded'),
      ];
      // Hermes' record: a row a tool step, and the row it closes a failed
      // turn with (its own notice).
      final read = <ChatMessage>[
        message('r1', 'user', 'Make a plan for the picnic'),
        message('r2', 'assistant', ''),
        message('r3', 'assistant', ''),
        message('r4', 'assistant', 'The plan is drafted.'),
        message('r5', 'user', 'Book the ferry'),
        message(
          'r6',
          'assistant',
          'The provider is rate limiting requests.',
          error: 'Rate limit exceeded',
        ),
      ];
      // The questions and answers keep the scope's names; the steps, the
      // last read's.
      final earlier = <ChatMessage>[
        message('q1', 'user', 'Make a plan for the picnic'),
        message('s1', 'assistant', ''),
        message('s2', 'assistant', ''),
        message('a1', 'assistant', 'The plan is drafted.'),
      ];
      check(
        keepHermesMessageIds(read, scope, earlier: earlier).map((m) => m.id),
      ).deepEquals(['q1', 's1', 's2', 'a1', 'q2', 'a2']);
      // Read again with nothing new: the same names.
      final named = keepHermesMessageIds(read, scope, earlier: earlier);
      check(
        keepHermesMessageIds(read, named).map((m) => m.id),
      ).deepEquals(named.map((m) => m.id));
      // Where a question differs, the turns no longer line up.
      final edited = <ChatMessage>[
        ...read.take(4),
        message('r5', 'user', 'Book the train'),
        read[5],
      ];
      check(
        keepHermesMessageIds(edited, scope).map((m) => m.id).skip(4),
      ).deepEquals(['r5', 'r6']);
    });

    // The gateway's rows carry integer ids, which the mapper does not keep:
    // each read names every message anew. A chat read again while it shows
    // the same turns keeps the names on screen, so its pinned prompt, rows
    // and scroll anchor are the same messages after the read.
    test('a transcript read again keeps the ids the chat shows', () {
      Map<String, dynamic> row(int id, String role, String text) => {
        'id': id,
        'session_id': 'session-1',
        'role': role,
        'content': text,
        'message_uid': 'uid-$id',
      };
      final raw = [
        row(41, 'user', 'Which knot ties a kite line?'),
        row(42, 'assistant', 'A bowline holds well.'),
        row(43, 'user', 'Which knot ties a kite line?'),
        row(44, 'assistant', 'A bowline, tied twice.'),
      ];
      final first = hermesMessagesToChatMessages(raw);
      final second = hermesMessagesToChatMessages(raw);
      check(
        second.map((m) => m.id),
      ).not((ids) => ids.deepEquals(first.map((m) => m.id)));

      // On screen: the turns sent here (two with the same question), the
      // second answer as it streamed, and a decision card added after the
      // read. Each was written at a time of its own.
      final shown = <ChatMessage>[
        for (final (index, shown) in [
          message('sent-q1', 'user', 'Which knot ties a kite line?'),
          message('sent-a1', 'assistant', 'A bowline holds well.'),
          message('sent-q2', 'user', 'Which knot ties a kite line?'),
          message('sent-a2', 'assistant', 'A bowline, tied'),
          message('card-1', 'assistant', '').copyWith(
            metadata: const {'restoredDesktopDecision': true},
          ),
        ].indexed)
          shown.copyWith(timestamp: DateTime.utc(2026, 11, 11, 9, index)),
      ];
      check(
        keepShownHermesMessageIds(second, shown).map((m) => m.id),
      ).deepEquals(['sent-q1', 'sent-a1', 'sent-q2', 'sent-a2']);
      // These rows have no time: the one each was sent at stays.
      check(
        keepShownHermesMessageIds(second, shown).map(knownMessageTime),
      ).deepEquals(shown.take(4).map(knownMessageTime));
      check(shown.map(knownMessageTime)).not((it) => it.contains(null));

      // A turn sent from elsewhere comes after them, under its own ids.
      final longer = hermesMessagesToChatMessages([
        ...raw,
        row(45, 'user', 'And to join two lines?'),
        row(46, 'assistant', 'A double fisherman.'),
      ]);
      final kept = keepShownHermesMessageIds(longer, shown);
      check(
        kept.take(4).map((m) => m.id),
      ).deepEquals(['sent-q1', 'sent-a1', 'sent-q2', 'sent-a2']);
      check(
        kept.skip(4).map((m) => m.id),
      ).deepEquals(longer.skip(4).map((m) => m.id));

      // The last turn undone elsewhere: what remains keeps its ids, and the
      // undone prompt is not given to anything.
      final shorter = keepShownHermesMessageIds(
        hermesMessagesToChatMessages(raw.take(2).toList()),
        shown,
      );
      check(shorter.map((m) => m.id)).deepEquals(['sent-q1', 'sent-a1']);
    });

    // What Hermes stores for a prompt sent with files is the typed words
    // with what the files add after them (a file's `@file:` reference and
    // the context it attaches, an image's `@image:` line or hint, a PDF's
    // `[User attached PDF: …]` line), or a placeholder for files sent
    // without words. Read again, the bubble shows the words with the files
    // as chips; read while the chat shows the prompt as sent, it keeps
    // that prompt, its id and its files.
    test('a prompt sent with files keeps its id, its words and its files', () {
      const png = 'data:image/png;base64,iVBORw0KGgo=';
      const page2 = 'data:image/png;base64,iVBORw0KGgA=';
      const home = '/home/owl/.hermes';
      const context = '\n\n--- Attached Context ---\n\n';
      Map<String, dynamic> sentFile(String name, String type) => {
        'type': 'file',
        'source': 'hermes_desktop_file',
        'name': name,
        'content_type': type,
      };
      const sentImage = {
        'type': 'image',
        'source': 'hermes_inline',
        'url': png,
      };
      Map<String, dynamic> withImages(String text, List<String> urls) => {
        'content': [
          {'type': 'text', 'text': text},
          for (final url in urls)
            {
              'type': 'image_url',
              'image_url': {'url': url},
            },
        ],
      };
      // (stored row, what was typed, the files sent, what the bubble shows
      // after a read, the chips it shows by name, its pictures).
      final cases =
          <
            (
              Map<String, dynamic>,
              String,
              List<Map<String, dynamic>>,
              String,
              List<String>,
              List<String>,
            )
          >[
            // A text file with words.
            (
              {
                'content':
                    'Summarize this.\n@file:$home/attachments/tides.txt'
                    '$context📄 @file:$home/attachments/tides.txt (5 tokens)\n'
                    '```\nHigh tide at noon.\n```',
              },
              'Summarize this.',
              [sentFile('tides.txt', 'text/plain')],
              'Summarize this.',
              ['tides.txt'],
              [],
            ),
            // A text file alone, staged in the workspace.
            (
              {
                'content':
                    '@file:.hermes/attachments/tides.txt$context'
                    '📄 @file:.hermes/attachments/tides.txt (5 tokens)\n'
                    '```\nHigh tide at noon.\n```',
              },
              '',
              [sentFile('tides.txt', 'text/plain')],
              '',
              ['tides.txt'],
              [],
            ),
            // An image the model reads by its path.
            (
              {
                'content':
                    'What bird is this?\n@image:$home/images/upload_ab12.png',
              },
              'What bird is this?',
              [sentImage],
              'What bird is this?',
              ['upload_ab12.png'],
              [],
            ),
            // An image the model sees: the row carries it.
            (
              withImages(
                'What bird is this?\n@image:$home/images/upload_cd.png',
                [png],
              ),
              'What bird is this?',
              [sentImage],
              'What bird is this?',
              [],
              [png],
            ),
            // An image alone.
            (
              {
                'content':
                    '$kHermesFilesOnlyPrompt\n@image:$home/images/upload_ef.png',
              },
              '',
              [sentImage],
              '',
              ['upload_ef.png'],
              [],
            ),
            // A PDF sent as its pages: one chip, named by Hermes's line.
            (
              {
                'content':
                    'Summarize this.\n[User attached PDF: ferry.pdf (2 page(s))]'
                    '\n@image:$home/images/pdf_p1_x1.png'
                    '\n@image:$home/images/pdf_p2_x2.png',
              },
              'Summarize this.',
              [sentFile('ferry.pdf', 'application/pdf')],
              'Summarize this.',
              ['ferry.pdf'],
              [],
            ),
            // A PDF sent as a file (a gateway without `pdftoppm`).
            (
              {
                'content':
                    'Summarize it.\n@file:$home/attachments/ferry.pdf$context'
                    '📎 @file:$home/attachments/ferry.pdf (application/pdf, '
                    '12.0 KB) — binary file, not inlined as text.',
              },
              'Summarize it.',
              [sentFile('ferry.pdf', 'application/pdf')],
              'Summarize it.',
              ['ferry.pdf'],
              [],
            ),
            // Several files, and an image after their context.
            (
              {
                'content':
                    'Compare them.\n@file:$home/attachments/a.txt\n'
                    '@file:$home/attachments/b.csv$context'
                    '📄 @file:$home/attachments/a.txt (2 tokens)\n```\nalpha\n```'
                    '\n\n📄 @file:$home/attachments/b.csv (2 tokens)\n```csv\n'
                    'x,y\n```\n@image:$home/images/upload_gh.png',
              },
              'Compare them.',
              [
                sentFile('a.txt', 'text/plain'),
                sentFile('b.csv', 'text/csv'),
                sentImage,
              ],
              'Compare them.',
              ['a.txt', 'b.csv', 'upload_gh.png'],
              [],
            ),
            // A long paste sent as a file, its path quoted.
            (
              {
                'content':
                    'Tidy this up.\n'
                    '@file:`/Users/owl/.hermes/attachments/Pasted text.txt`'
                    '$context📄 @file:`/Users/owl/.hermes/attachments/Pasted '
                    'text.txt` (9 tokens)\n```\nlorem ipsum dolor\n```',
              },
              'Tidy this up.',
              [sentFile('Pasted text.txt', 'text/plain')],
              'Tidy this up.',
              ['Pasted text.txt'],
              [],
            ),
            // A session authority's image hint, the image carried.
            (
              withImages(
                'Which heron?\n\n'
                '[Image attached at: $home/cache/images/upload_ij.png]',
                [page2],
              ),
              'Which heron?',
              [sentImage],
              'Which heron?',
              [],
              [page2],
            ),
            // The same, stored as text: Hermes's caption for no words, and
            // its stand-in for the picture.
            (
              {
                'text':
                    'What do you see in this image?\n\n'
                    '[Image attached at: $home/cache/images/upload_kl.png]\n'
                    '[screenshot]',
              },
              '',
              [sentImage],
              '',
              ['upload_kl.png'],
              [],
            ),
            // The home is wherever HERMES_HOME points: the Docker image's
            // /opt/data, or any folder. The staging folder's name tells.
            (
              {
                'content':
                    'Summarize this.\n@file:/opt/data/attachments/tides.txt'
                    '$context📄 @file:/opt/data/attachments/tides.txt '
                    '(5 tokens)\n```\nHigh tide at noon.\n```',
              },
              'Summarize this.',
              [sentFile('tides.txt', 'text/plain')],
              'Summarize this.',
              ['tides.txt'],
              [],
            ),
            (
              {
                'content':
                    '@file:/srv/agents/owl/attachments/tide-notes.txt$context'
                    '📄 @file:/srv/agents/owl/attachments/tide-notes.txt '
                    '(32 tokens)\n```\nLow tide at 12:50.\n\n```',
              },
              '',
              [sentFile('tide-notes.txt', 'text/plain')],
              '',
              ['tide-notes.txt'],
              [],
            ),
            (
              {
                'content':
                    'What bird is this?\n'
                    '@image:/opt/data/images/upload_cd34.png',
              },
              'What bird is this?',
              [sentImage],
              'What bird is this?',
              ['upload_cd34.png'],
              [],
            ),
            // A reference outside Hermes's folders stays text, and still
            // keeps the id.
            (
              {
                'content':
                    'Check this.\n@file:/staged/report.pdf$context'
                    'Quarterly numbers are up.',
              },
              'Check this.',
              [sentFile('report.pdf', 'application/pdf')],
              'Check this.\n@file:/staged/report.pdf',
              [],
              [],
            ),
          ];

      final rows = <Map<String, dynamic>>[];
      final shown = <ChatMessage>[];
      for (final (i, (stored, typed, sent, _, _, _)) in cases.indexed) {
        rows
          ..add({'id': 100 + 2 * i, 'role': 'user', ...stored})
          ..add({'id': 101 + 2 * i, 'role': 'assistant', 'content': 'A$i'});
        shown
          ..add(message('sent-q$i', 'user', typed).copyWith(files: sent))
          ..add(message('sent-a$i', 'assistant', 'A$i'));
      }
      rows.add({'id': 99, 'role': 'user', 'content': 'Thanks'});
      shown.add(message('sent-q', 'user', 'Thanks'));

      final read = hermesMessagesToChatMessages(rows);
      check(read).length.equals(shown.length);
      for (final (i, (_, _, _, shows, chips, images)) in cases.indexed) {
        final question = read[2 * i];
        check(because: 'case $i', question.content).equals(shows);
        final files = question.files ?? const <Map<String, dynamic>>[];
        check(because: 'case $i', [
          for (final file in files)
            if (file['source'] == 'hermes_desktop_file') file['name'],
        ]).deepEquals(chips);
        check(because: 'case $i', [
          for (final file in files)
            if (file['type'] == 'image') file['url'],
        ]).deepEquals(images);
        check(
          because: 'case $i',
          question.attachmentIds ?? const <String>[],
        ).deepEquals(images);
      }
      check(read.last.content).equals('Thanks');

      final kept = keepShownHermesMessageIds(read, shown);
      check(kept.map((m) => m.id)).deepEquals([for (final m in shown) m.id]);
      for (final (i, message) in shown.indexed) {
        if (message.role != 'user') continue;
        check(because: 'message $i', kept[i].content).equals(message.content);
        check(because: 'message $i', kept[i].files).equals(message.files);
      }
    });

    // A message that already carries the row's id is matched by it, and
    // still keeps what it was sent with: the record names no file.
    test('a question with a row id keeps what it was sent with', () {
      const sentFile = {
        'type': 'file',
        'source': 'hermes_desktop_file',
        'name': 'ferries.txt',
        'content_type': 'text/plain',
      };
      final earlier = ChatMessage(
        id: 'sent-q',
        role: 'user',
        content: 'Ferry times?',
        files: const [sentFile],
        metadata: const {'hermesRowId': 7},
        timestamp: DateTime(2026),
      );
      final read = hermesMessagesToChatMessages([
        {
          'id': 7,
          'role': 'user',
          'content': 'Ferry times?\n@file:/home/owl/.hermes/attachments/ferries.txt',
        },
        {'id': 8, 'role': 'assistant', 'content': 'At 09:00.'},
      ]);

      final kept = keepShownHermesMessageIds(read, [
        earlier,
        ChatMessage(
          id: 'sent-a',
          role: 'assistant',
          content: 'At 09:00.',
          timestamp: DateTime(2026),
        ),
      ]);

      check(kept.first.id).equals('sent-q');
      check(kept.first.content).equals('Ferry times?');
      check(kept.first.files).isNotNull().deepEquals(const [sentFile]);
    });

    // The files a question was sent with are kept over a read only while
    // the read shows the same files: another device may have replaced the
    // turn with the same words and other files, or none.
    test('a question read again keeps its files only when they are the same', () {
      const home = '/home/owl/.hermes';
      Map<String, dynamic> sentFile(String name, String type) => {
        'type': 'file',
        'source': 'hermes_desktop_file',
        'name': name,
        'content_type': type,
      };
      const sentImage = {
        'type': 'image',
        'source': 'hermes_inline',
        'url': 'data:image/png;base64,iVBORw0KGgo=',
      };
      List<ChatMessage> kept(String stored, ChatMessage shown) =>
          keepShownHermesMessageIds(
            hermesMessagesToChatMessages([
              {'id': 1, 'role': 'user', 'content': stored},
              {'id': 2, 'role': 'assistant', 'content': 'Done.'},
              {'id': 3, 'role': 'user', 'content': 'Thanks'},
            ]),
            [
              shown,
              message('sent-a', 'assistant', 'Done.'),
              message('sent-next', 'user', 'Thanks'),
            ],
          );
      List<Object?> chips(ChatMessage question) => [
        for (final file in question.files ?? const <Map<String, dynamic>>[])
          file['name'],
      ];

      // The same file, renamed by the gateway on a name it already held.
      final same = kept(
        'Summarize\n@file:$home/attachments/tides-2.txt',
        message(
          'sent-q',
          'user',
          'Summarize',
        ).copyWith(files: [sentFile('tides.txt', 'text/plain')]),
      );
      check(same.map((m) => m.id)).deepEquals(['sent-q', 'sent-a', 'sent-next']);
      check(chips(same.first)).deepEquals(['tides.txt']);

      // Another file under the same words.
      final replaced = kept(
        'Summarize\n@file:$home/attachments/ferries.txt',
        message(
          'sent-q',
          'user',
          'Summarize',
        ).copyWith(files: [sentFile('tides.txt', 'text/plain')]),
      );
      check(replaced.first.content).equals('Summarize');
      check(chips(replaced.first)).deepEquals(['ferries.txt']);
      // Each message remembers the row it was read from, whatever it shows.
      check(
        same.map((m) => m.metadata?[kHermesRowIdMeta]),
      ).deepEquals([1, 2, 3]);

      // Its row on screen is the same row, repainted: an id names a place
      // in the chat, not an upload.
      check(
        replaced.map((m) => m.id),
      ).deepEquals(['sent-q', 'sent-a', 'sent-next']);

      // More typed after the same words is another turn, whatever the turn
      // on screen was sent with.
      final retyped = kept(
        'Summarize\nNo file',
        message(
          'sent-q',
          'user',
          'Summarize',
        ).copyWith(files: [sentFile('report.pdf', 'application/pdf')]),
      );
      check(retyped.first.content).equals('Summarize\nNo file');
      check(retyped.first.files).isNull();
      check(retyped.first.id).not((it) => it.equals('sent-q'));

      // And so is more typed after them with a file that is no PDF.
      final other = kept(
        'Summarize\nCompare these\n@file:$home/attachments/ferries.txt',
        message(
          'sent-q',
          'user',
          'Summarize',
        ).copyWith(files: [sentFile('report.pdf', 'application/pdf')]),
      );
      check(other.first.content).equals('Summarize\nCompare these');
      check(chips(other.first)).deepEquals(['ferries.txt']);
      check(other.first.id).not((it) => it.equals('sent-q'));
      check(other[1].id).not((it) => it.equals('sent-a'));

      // The same words sent again without the file.
      final bare = kept(
        'Summarize',
        message(
          'sent-q',
          'user',
          'Summarize',
        ).copyWith(files: [sentFile('tides.txt', 'text/plain')]),
      );
      check(bare.first.files).isNull();

      // A legacy gateway stores a PDF sent without words as its text, then
      // its pages: the chat still shows the PDF, and later turns keep their
      // ids.
      final pdf = kept(
        'Q3 revenue rose.\n@image:$home/images/pdf_p1_ab.png',
        message(
          'sent-q',
          'user',
          '',
        ).copyWith(files: [sentFile('report.pdf', 'application/pdf')]),
      );
      check(pdf.map((m) => m.id)).deepEquals(['sent-q', 'sent-a', 'sent-next']);
      check(pdf.first.content).equals('');
      check(chips(pdf.first)).deepEquals(['report.pdf']);

      // The gateway's default caption, typed by the person with a picture.
      final caption = kept(
        'What do you see in this image?\n@image:$home/images/upload_ab.png',
        message(
          'sent-q',
          'user',
          'What do you see in this image?',
        ).copyWith(files: [sentImage]),
      );
      check(
        caption.map((m) => m.id),
      ).deepEquals(['sent-q', 'sent-a', 'sent-next']);
      check(caption.first.content).equals('What do you see in this image?');

      // A number that is part of the file's own name is not the gateway's.
      final numbered = kept(
        'Summarize\n@file:$home/attachments/report-2026-2.pdf',
        message(
          'sent-q',
          'user',
          'Summarize',
        ).copyWith(files: [sentFile('report-2026.pdf', 'application/pdf')]),
      );
      check(chips(numbered.first)).deepEquals(['report-2026.pdf']);

      // The default caption with two pictures is not the turn that was
      // sent with one.
      final twoPictures = kept(
        'What do you see in this image?\n@image:$home/images/upload_ab.png\n'
            '@image:$home/images/upload_cd.png',
        message(
          'sent-q',
          'user',
          'What do you see in this image?',
        ).copyWith(files: [sentImage]),
      );
      check(
        chips(twoPictures.first),
      ).deepEquals(['upload_ab.png', 'upload_cd.png']);

      // A PDF's pages carried for a model that sees them stay pictures
      // beside the PDF's chip: they are what a replayed history gives the
      // model, so a read keeps them and is not replaced by the prompt as
      // sent, which held the PDF alone.
      final pages = hermesMessagesToChatMessages([
        {
          'role': 'user',
          'content': [
            {
              'type': 'text',
              'text':
                  'Summarize\n[User attached PDF: ferry.pdf (2 page(s))]\n'
                  '@image:$home/images/pdf_p1_ab.png\n'
                  '@image:$home/images/pdf_p2_cd.png',
            },
            for (var page = 0; page < 2; page++)
              {
                'type': 'image_url',
                'image_url': {'url': 'data:image/png;base64,iVBORw0KGgo='},
              },
          ],
        },
      ]).single;
      check(pages.content).equals('Summarize');
      check(chips(pages).whereType<String>()).deepEquals(['ferry.pdf']);
      check(
        pages.attachmentIds,
      ).isNotNull().deepEquals(['data:image/png;base64,iVBORw0KGgo=']);
      final carried = keepShownHermesMessageIds(
        [pages.copyWith(id: 'read-q')],
        [
          message(
            'sent-q',
            'user',
            'Summarize',
          ).copyWith(files: [sentFile('ferry.pdf', 'application/pdf')]),
        ],
      ).single;
      check(carried.id).equals('sent-q');
      check(
        carried.attachmentIds,
      ).isNotNull().deepEquals(['data:image/png;base64,iVBORw0KGgo=']);

      // The gateway's caption for a picture sent alone, typed with a file
      // that is no picture, is the person's words.
      final asked = hermesMessagesToChatMessages([
        {
          'role': 'user',
          'content':
              'What do you see in this image?\n'
              '@file:$home/attachments/tides.txt',
        },
      ]).single;
      check(asked.content).equals('What do you see in this image?');
      check(chips(asked)).deepEquals(['tides.txt']);

      // A picture dropped into Hermes's own terminal with no words: its
      // caption stands for the words and is not a second file.
      final dropped = hermesMessagesToChatMessages([
        {
          'role': 'user',
          'content':
              '[User attached image: cat.png]\n'
              '@image:$home/images/upload_cd.png',
        },
      ]).single;
      check(dropped.content).equals('');
      check(chips(dropped)).deepEquals(['upload_cd.png']);
    });

    // Only Hermes's own attachment paths become chips: a reference the
    // person typed as the last line, and the gateway's delimiter typed in
    // a prompt with no reference before it, stay as written. A prompt
    // without files reads as it always did.
    test('a prompt Hermes added nothing to reads as it was typed', () {
      const typed = [
        'Look at\n@image:/tmp/cat.png',
        'Read\n@file:src/main.dart',
        'Notes\n\n--- Attached Context ---\n\nmore notes',
        kHermesFilesOnlyPrompt,
        'What do you see in this image?',
        '## Plan\n- [ ] ferry at nine\n\n```dart\nfinal a = 1;\n```',
        'Mail ana@example.org\n[User sent a note]',
        // An address is no reference: the delimiter after it is typed.
        'Mail ana@example.org\n\n--- Attached Context ---\n\nKeep these notes',
      ];
      final read = hermesMessagesToChatMessages([
        for (final (i, text) in typed.indexed)
          {'id': i + 1, 'role': 'user', 'content': text},
      ]);
      check(read.map((m) => m.content)).deepEquals(typed);
      check(read.every((m) => m.files == null)).isTrue();

      // A workspace file the person referenced: its context is Hermes's.
      final referenced = hermesMessagesToChatMessages([
        {
          'role': 'user',
          'content':
              'Read\n@file:src/main.dart\n\n--- Context Warnings ---\n'
              '- @file:gone.txt: not found\n\n--- Attached Context ---\n\n'
              '📄 @file:src/main.dart (3 tokens)\n```\nvoid main() {}\n```',
        },
      ]).single;
      check(referenced.content).equals('Read\n@file:src/main.dart');
      check(referenced.files).isNull();

      // The delimiter typed before any reference stays the person's: the
      // gateway's own comes after the reference.
      final delimited = hermesMessagesToChatMessages([
        {
          'role': 'user',
          'content':
              'Notes\n\n--- Attached Context ---\n\nmore notes\n'
              '@file:/home/owl/.hermes/attachments/a.txt\n\n'
              '--- Attached Context ---\n\n📄 @file:/home/owl/.hermes/'
              'attachments/a.txt (2 tokens)\n```\nalpha\n```',
        },
      ]).single;
      check(delimited.content)
          .equals('Notes\n\n--- Attached Context ---\n\nmore notes');
      check(delimited.files!.map((f) => f['name'])).deepEquals(['a.txt']);
    });

    test('a different question still stops the matching', () {
      final read = <ChatMessage>[
        message('r1', 'user', 'Hi\nAre the ferries running?'),
        message('r2', 'assistant', 'They are.'),
      ];
      final shown = <ChatMessage>[
        message('q1', 'user', 'Hi'),
        message('a1', 'assistant', 'They are.'),
      ];

      check(
        keepShownHermesMessageIds(read, shown).map((m) => m.id),
      ).deepEquals(['r1', 'r2']);
    });

    // A prompt kept off a declined model switch, with its note, never
    // reached Hermes: the same words sent next are the stored turn.
    test('a prompt that was never sent names nothing', () {
      final read = <ChatMessage>[
        message('r1', 'user', 'Book the ferry'),
        message('r2', 'assistant', 'Booked for nine.'),
      ];
      final shown = <ChatMessage>[
        message('kept-q', 'user', 'Book the ferry'),
        message('kept-note', 'assistant', '').copyWith(
          metadata: const {kHermesModelSwitchKeptKey: true},
        ),
        message('sent-q', 'user', 'Book the ferry'),
        message('sent-a', 'assistant', 'Booked for nine.'),
      ];

      check(
        keepShownHermesMessageIds(read, shown).map((m) => m.id),
      ).deepEquals(['sent-q', 'sent-a']);
    });

    // A prompt kept off a declined model switch never reached Hermes, so no
    // read of the server holds it: a refresh that takes a fresh page alone
    // keeps it and its note where the chat shows them.
    test('a refreshed page keeps a prompt that never reached Hermes', () {
      final read = <ChatMessage>[
        message('r1', 'user', 'Book the ferry'),
        message('r2', 'assistant', 'Booked for nine.'),
      ];
      final shown = <ChatMessage>[
        message('kept-q', 'user', 'Book the ferry'),
        message('kept-note', 'assistant', '').copyWith(
          metadata: const {kHermesModelSwitchKeptKey: true},
        ),
        message('sent-q', 'user', 'Book the ferry'),
        message('sent-a', 'assistant', 'Booked for nine.'),
      ];

      final kept = keepUnsentHermesPrompts(
        keepShownHermesMessageIds(read, shown),
        shown,
      );
      check(kept.map((m) => m.id)).deepEquals([
        'kept-q',
        'kept-note',
        'sent-q',
        'sent-a',
      ]);
    });

    // Two turns of the same words in rows with their own durable ids are
    // different turns: a read never gives one the other's name.
    test('a turn of the same words keeps no id from another row', () {
      final read = hermesMessagesToChatMessages([
        {'id': 40, 'role': 'user', 'content': 'Again'},
        {'id': 41, 'role': 'assistant', 'content': 'Done again.'},
      ]);
      final shown = <ChatMessage>[
        message('sent-q', 'user', 'Again').copyWith(
          metadata: const {kHermesRowIdMeta: 10},
        ),
        message('sent-a', 'assistant', 'Done before.').copyWith(
          metadata: const {kHermesRowIdMeta: 11},
        ),
      ];

      check(
        keepShownHermesMessageIds(read, shown).map((m) => m.content),
      ).deepEquals(['Again', 'Done again.']);
      // Its own names, not the other turn's.
      check(
        keepShownHermesMessageIds(read, shown).map((m) => m.id),
      ).deepEquals(read.map((m) => m.id));
    });

    // A reset page replaces the window with what the server holds, so a
    // finished answer is the page's own even where the page words it
    // differently. What only this device has — a prompt kept off a declined
    // model switch, with its note — stays where the chat shows it.
    test('a reset page shows a finished answer once and keeps a kept prompt', () {
      final read = <ChatMessage>[
        message('r2', 'user', 'And splicing two lines?').copyWith(
          metadata: const {kHermesRowIdMeta: 40},
        ),
        message('r3', 'assistant', 'A double fisherman, tied twice.'),
      ];
      final shown = <ChatMessage>[
        message('q1', 'user', 'Which knot ties a kite line?').copyWith(
          metadata: const {kHermesRowIdMeta: 10},
        ),
        message('a1', 'assistant', 'A bowline holds well.'),
        message('kept-q', 'user', 'Try the other model'),
        message('kept-note', 'assistant', '').copyWith(
          metadata: const {kHermesModelSwitchKeptKey: true},
        ),
        message('q2', 'user', 'And joining two lines?').copyWith(
          metadata: const {kHermesRowIdMeta: 40},
        ),
        message('a2', 'assistant', 'A double fisherman.'),
      ];

      final merged = mergeHermesTranscriptResetPage(read, shown);

      check(merged.map((m) => m.content)).deepEquals([
        'Try the other model',
        '',
        'And splicing two lines?',
        'A double fisherman, tied twice.',
      ]);
      check(merged.map((m) => m.id)).deepEquals([
        'kept-q',
        'kept-note',
        'q2',
        'r3',
      ]);
    });

    // The turn this device is still waiting on is nobody else's: its prompt
    // reached no server, or its answer has not been written yet.
    test('a reset page keeps the turn still in flight', () {
      final read = <ChatMessage>[
        message('r1', 'user', 'Which knot ties a kite line?'),
        message('r2', 'assistant', 'A bowline holds well.'),
      ];
      final shown = <ChatMessage>[
        message('q1', 'user', 'Which knot ties a kite line?'),
        message('a1', 'assistant', 'A bowline holds well.'),
        message('q2', 'user', 'And joining two lines?'),
        message('a2', 'assistant', 'A double').copyWith(isStreaming: true),
      ];

      check(
        mergeHermesTranscriptResetPage(read, shown).map((m) => m.id),
      ).deepEquals(['q1', 'a1', 'q2', 'a2']);
    });

    // A page read mid-turn holds at most the steps written so far, and the
    // stream keeps writing to this device's copy: while the turn streams
    // here, it is this device's, and the page's rows for it are dropped.
    // While a turn streams here, it is this device's: a page read mid-turn
    // holds at most the steps written so far, never the answer the stream is
    // writing, and the stream keeps writing to this device's copy. A page
    // that starts past the prompt still says by row id which rows came after
    // it.
    test('a reset page keeps the live answer of a streaming turn', () {
      final shown = <ChatMessage>[
        message('q1', 'user', 'Which knot ties a kite line?').copyWith(
          metadata: const {kHermesRowIdMeta: 10},
        ),
        message('a1', 'assistant', 'A bowline holds well.'),
        message('q2', 'user', 'And joining two lines?').copyWith(
          metadata: const {kHermesRowIdMeta: 40},
        ),
        message('a2', 'assistant', 'A double').copyWith(isStreaming: true),
      ];
      final pages = <String, List<ChatMessage>>{
        'the finished answer': [
          message('r_q2', 'user', 'And joining two lines?').copyWith(
            metadata: const {kHermesRowIdMeta: 40},
          ),
          message('r_a2', 'assistant', 'A double fisherman.'),
        ],
        'a tool step': [
          message('r_q2', 'user', 'And joining two lines?').copyWith(
            metadata: const {kHermesRowIdMeta: 40},
          ),
          message('r_step', 'assistant', 'Reading notes.txt'),
        ],
        'a page past the prompt': [
          for (var step = 0; step < 5; step++)
            message('r_step$step', 'assistant', 'Reading notes.txt').copyWith(
              metadata: {kHermesRowIdMeta: 41 + step},
            ),
          message('r_a2', 'assistant', 'A double fisherman.').copyWith(
            metadata: const {kHermesRowIdMeta: 90},
          ),
        ],
      };

      for (final MapEntry(key: name, value: read) in pages.entries) {
        final merged = mergeHermesTranscriptResetPage(read, shown);
        check(because: name, merged.map((m) => m.id)).deepEquals([
          'q2',
          'a2',
        ]);
        // The live copy, not the page's: its text and its stream are what the
        // chat is showing.
        check(because: name, merged.last.content).equals('A double');
        check(because: name, merged.last.isStreaming).isTrue();
      }
    });

    // Words or files alone say nothing about another device's turn in that
    // place: only what Hermes stores for files (the app's stand-in for no
    // words, a file's `@file:` reference, an image's `@image:` line) shows
    // the stored question is the prompt sent here.
    test('a prompt with files replaced by another question keeps no ids', () {
      const notes = [
        {'type': 'file', 'name': 'notes.txt'},
      ];
      const report = [
        {
          'type': 'file',
          'source': 'hermes_desktop_file',
          'name': 'report.pdf',
          'content_type': 'application/pdf',
        },
      ];
      List<String> idsAfter(List<ChatMessage> read, ChatMessage shown) =>
          keepShownHermesMessageIds(read, [
            shown,
            message('sent-a', 'assistant', 'Answer.'),
          ]).map((m) => m.id).toList();

      // Files alone, the turn removed and another question asked in its
      // place.
      check(
        idsAfter([
          message('r1', 'user', 'Is the ferry running?'),
          message('r2', 'assistant', 'Answer.'),
        ], message('sent-q', 'user', '').copyWith(files: notes)),
      ).deepEquals(['r1', 'r2']);
      // Words and files, replaced by a longer question in the same words.
      check(
        idsAfter([
          message('r1', 'user', 'Hi\nAre the ferries running?'),
          message('r2', 'assistant', 'Answer.'),
        ], message('sent-q', 'user', 'Hi').copyWith(files: notes)),
      ).deepEquals(['r1', 'r2']);
      // A PDF alone, replaced by another question.
      check(
        idsAfter([
          message('r1', 'user', 'Is the ferry running?'),
          message('r2', 'assistant', 'Answer.'),
        ], message('sent-q', 'user', '').copyWith(files: report)),
      ).deepEquals(['r1', 'r2']);
      // Words and a PDF, replaced by a question in other words.
      check(
        idsAfter([
          message('r1', 'user', 'Summarize that.\nQ3 revenue rose.'),
          message('r2', 'assistant', 'Answer.'),
        ], message('sent-q', 'user', 'Summarize this.').copyWith(
          files: report,
        )),
      ).deepEquals(['r1', 'r2']);
      // Files alone, unchanged: the stored reference keeps the ids.
      check(
        idsAfter([
          message(
            'r1',
            'user',
            '@file:/staged/notes.txt\n\n--- Attached Context ---\n\n'
                'High tide at noon.',
          ),
          message('r2', 'assistant', 'Answer.'),
        ], message('sent-q', 'user', '').copyWith(files: notes)),
      ).deepEquals(['sent-q', 'sent-a']);
    });

    // A legacy gateway that renders a PDF's pages is sent the PDF's text
    // after the words (or in their place), and stores the pages as
    // `@image:` lines. Unmatched, that turn ended the pairing for every
    // later turn of the chat.
    test('a prompt with a PDF read as text keeps its id, and so do the turns '
        'after it', () {
      const report = [
        {
          'type': 'file',
          'source': 'hermes_desktop_file',
          'name': 'report.pdf',
          'content_type': 'application/pdf',
        },
      ];
      final read = <ChatMessage>[
        message(
          'r1',
          'user',
          'Summarize this.\nQ3 revenue rose.\n@image:/staged/page-1.png',
        ),
        message('r2', 'assistant', 'Revenue rose.'),
        message('r3', 'user', 'Q3 revenue rose.\n@image:/staged/page-1.png'),
        message('r4', 'assistant', 'It did.'),
        message('r5', 'user', 'And costs?'),
        message('r6', 'assistant', 'Flat.'),
        message('r7', 'user', 'Thanks'),
        message('r8', 'assistant', 'Any time.'),
      ];
      final shown = <ChatMessage>[
        message('q1', 'user', 'Summarize this.').copyWith(files: report),
        message('a1', 'assistant', 'Revenue rose.'),
        message('q2', 'user', '').copyWith(files: report),
        message('a2', 'assistant', 'It did.'),
        message('q3', 'user', 'And costs?'),
        message('a3', 'assistant', 'Flat.'),
        message('q4', 'user', 'Thanks'),
        message('a4', 'assistant', 'Any time.'),
      ];

      check(
        keepShownHermesMessageIds(read, shown).map((m) => m.id),
      ).deepEquals([for (final m in shown) m.id]);
    });
  });
}
