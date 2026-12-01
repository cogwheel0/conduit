import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/models/hermes_toolset.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show kHermesModelSwitchKeptKey;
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
      // read.
      final shown = <ChatMessage>[
        message('sent-q1', 'user', 'Which knot ties a kite line?'),
        message('sent-a1', 'assistant', 'A bowline holds well.'),
        message('sent-q2', 'user', 'Which knot ties a kite line?'),
        message('sent-a2', 'assistant', 'A bowline, tied'),
        message('card-1', 'assistant', '').copyWith(
          metadata: const {'restoredDesktopDecision': true},
        ),
      ];
      check(
        keepShownHermesMessageIds(second, shown).map((m) => m.id),
      ).deepEquals(['sent-q1', 'sent-a1', 'sent-q2', 'sent-a2']);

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
    // the context it attaches, an image's `@image:` line), or a placeholder
    // for files sent without words.
    test('a prompt sent with files keeps its id', () {
      Map<String, dynamic> row(int id, String role, String text) => {
        'id': id,
        'role': role,
        'content': text,
      };
      final read = hermesMessagesToChatMessages([
        row(
          41,
          'user',
          'Summarize this.\n@file:/staged/report.pdf\n\n'
              '--- Attached Context ---\n\nQuarterly numbers are up.',
        ),
        row(42, 'assistant', 'Numbers rose this quarter.'),
        row(43, 'user', '$kHermesFilesOnlyPrompt\n@image:/staged/photo.png'),
        row(44, 'assistant', 'A tide pool at dusk.'),
        row(45, 'user', 'What bird is this?\n@image:/staged/bird.png'),
        row(46, 'assistant', 'A heron.'),
        row(47, 'user', 'Thanks'),
        row(48, 'assistant', 'Any time.'),
      ]);
      const report = [
        {'type': 'file', 'name': 'report.pdf'},
      ];
      const photo = [
        {'type': 'image', 'url': 'data:image/png;base64,AAAA'},
      ];
      final shown = <ChatMessage>[
        message('sent-q1', 'user', 'Summarize this.').copyWith(files: report),
        message('sent-a1', 'assistant', 'Numbers rose this quarter.'),
        message('sent-q2', 'user', '').copyWith(files: photo),
        message('sent-a2', 'assistant', 'A tide pool at dusk.'),
        message('sent-q3', 'user', 'What bird is this?').copyWith(files: photo),
        message('sent-a3', 'assistant', 'A heron.'),
        message('sent-q4', 'user', 'Thanks'),
        message('sent-a4', 'assistant', 'Any time.'),
      ];

      check(
        keepShownHermesMessageIds(read, shown).map((m) => m.id),
      ).deepEquals([for (final m in shown) m.id]);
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
