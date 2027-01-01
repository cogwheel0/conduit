import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;

/// A Hermes Agent API server (Responses mode) on loopback, in the shapes
/// the core's parsers read from a real one.
///
/// Sessions, jobs, skills and toolsets are held in memory. A run answers
/// `Echo: <input>` a word at a time; an input that mentions "approve"
/// first asks for approval and answers with what the approval was; one that
/// mentions "slow" answers a word every 200 ms for about half a minute (for
/// a real-app pass that changes accounts mid-reply).
///
/// As Hermes v0.22.1+, it says the API server owns its sessions
/// (`run_unknown_resolution`) and refuses a run into a session another
/// Hermes app started (`source` other than `api_server`) with
/// `409 permission_denied`. [seedForeign] adds such a session.
///
/// Read state is kept as the API server keeps it: a `last_read_at`
/// watermark per session (none: never tracked, so read), each row saying
/// `unread` when activity came after it, and `PATCH` with `unread` moving
/// it. A seed (the E2E's, through `POST /api/sessions`) may say a session
/// is `unread`, or that `PATCH` requests to it are refused (`refuse_changes`,
/// as a real server refuses them while its session store is unavailable).
final class FakeHermesServer {
  FakeHermesServer._(this._server, this.key);

  final HttpServer _server;
  String key;

  final Map<String, Map<String, dynamic>> sessions = {};
  final Map<String, List<Map<String, dynamic>>> messages = {};
  final Map<String, Map<String, dynamic>> jobs = {};
  final List<Map<String, dynamic>> runRequests = [];
  final List<Map<String, dynamic>> approvals = [];

  /// The runs that a client stopped.
  final List<String> stopped = [];

  /// Once the first was.
  final Completer<void> firstStop = Completer<void>();

  /// Every request to the Conduit push plugin
  /// (`POST /api/platforms/conduit/events`), oldest first. While
  /// [pluginMissing], each is answered as a Hermes without the plugin is.
  final List<Map<String, dynamic>> pluginOps = [];
  bool pluginMissing = false;

  /// While set, a session's messages are answered only once it completes;
  /// [messagesAsked] completes when such a request has come in.
  Completer<void>? holdMessages;

  /// While set, a new session waits for it before it is made;
  /// [newSessionAsked] completes as one is asked for.
  Completer<void>? holdNewSessions;
  Completer<void> newSessionAsked = Completer<void>();
  Completer<void> messagesAsked = Completer<void>();

  /// While true, the jobs list is refused (409, an answer the daemon does
  /// not retry), as a server that made a job but fails the read after it.
  bool refuseJobList = false;

  /// How many times the jobs list was asked for.
  int jobListReads = 0;

  /// While set, the jobs list is answered only once it completes;
  /// [jobListAsked] completes when such a request has come in.
  Completer<void>? holdJobList;
  Completer<void> jobListAsked = Completer<void>();

  /// While set, the skills are listed only once it completes;
  /// [skillsAsked] completes when such a request has come in.
  Completer<void>? holdSkills;
  Completer<void> skillsAsked = Completer<void>();

  /// Run (once) when `/v1/capabilities` is asked, before it is answered.
  Future<void> Function()? onCapabilities;

  /// The status an answer to an approval is met with, as by a proxy that gave up
  /// on Hermes: nothing says whether it arrived.
  int? approvalLost;

  /// What an approval names itself by, as Hermes does from v0.22.1 on.
  int? approvalGeneration;

  /// Run (once) when the sessions are listed, before they are.
  void Function()? onSessionList;

  /// Told of each session marked read or unread.
  void Function(String id, bool unread)? onReadState;

  /// Whether `/v1/capabilities` says a run takes an approval's answer.
  bool runApprovalResponse = true;
  /// Every request's headers (names in lower case), oldest first.
  final List<Map<String, String>> requestHeaders = [];

  /// Runs waiting on an approval, by run id.
  final Map<String, Completer<bool>> _waiting = {};
  final Map<String, void Function(String)> _asks = {};

  /// The approval each waiting run waits on was answered on another device, and
  /// it asks for the next, [description]: as the runs API tells both, without a
  /// word that names the prompt, which has its run's id.
  void askNext(String description) {
    for (final runId in _waiting.keys) {
      _asks[runId]!(description);
    }
  }

  /// Runs whose input starts `hold:<key>` stream their first word, then
  /// wait for [release] of `<key>`. [runHeld] completes as one reaches the
  /// wait; [heldDone] with true once it streamed to the end, false once the
  /// client went away first.
  final Map<String, Completer<void>> _holds = {};
  final Map<String, Completer<void>> _heldReached = {};
  final Map<String, Completer<bool>> _heldDone = {};
  Future<void> runHeld(String key) =>
      _heldReached.putIfAbsent(key, Completer<void>.new).future;
  Future<bool> heldDone(String key) =>
      _heldDone.putIfAbsent(key, Completer<bool>.new).future;
  void release(String key) {
    final hold = _holds.putIfAbsent(key, Completer<void>.new);
    if (!hold.isCompleted) hold.complete();
  }

  void _settleHeld(String key, bool finished) {
    final done = _heldDone.putIfAbsent(key, Completer<bool>.new);
    if (!done.isCompleted) done.complete(finished);
  }
  final Map<String, Map<String, dynamic>> _runs = {};
  var _next = 0;

  /// Responses' chains: the session each stored response was answered in.
  /// A seeded row's `response_id` belongs here too.
  final Map<String, String> responseSessions = {};

  /// Sessions Hermes has moved their chain out of (deleted, or compressed
  /// under a new lineage root): a response chained onto one of them is
  /// answered in a fresh session, which `X-Hermes-Session-Id` names.
  final Set<String> movedChains = {};

  /// Every `/v1/responses` body, oldest first.
  final List<Map<String, dynamic>> responseRequests = [];

  String get baseUrl => 'http://127.0.0.1:${_server.port}/v1';

  /// Listens on [port], or on a free one when it is 0.
  static Future<FakeHermesServer> start({
    String key = 'hermes-key',
    int port = 0,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    final fake = FakeHermesServer._(server, key);
    server.listen((request) => unawaited(fake._handle(request)));
    return fake;
  }

  Future<void> close() {
    for (final hold in _holds.values) {
      if (!hold.isCompleted) hold.complete();
    }
    return _server.close(force: true);
  }

  /// A session another Hermes app ([source]) started, with [turns] as its
  /// questions and answers; answers with its id.
  String seedForeign({
    required String title,
    String source = 'cli',
    List<(String, String)> turns = const <(String, String)>[],
    bool rowIds = true,
  }) {
    final id = _id('sess');
    sessions[id] = <String, dynamic>{
      'id': id,
      'title': title,
      'source': source,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
      'last_active': _now(),
    };
    messages[id] = <Map<String, dynamic>>[
      for (final (question, answer) in turns) ...<Map<String, dynamic>>[
        <String, dynamic>{
          if (rowIds) 'id': _id('msg'),
          'role': 'user',
          'content': question,
        },
        <String, dynamic>{
          if (rowIds) 'id': _id('msg'),
          'role': 'assistant',
          'content': answer,
        },
      ],
    ];
    return id;
  }

  String _id(String prefix) =>
      '${prefix}_${(++_next).toString().padLeft(6, '0')}';

  static double _now() => DateTime.now().microsecondsSinceEpoch / 1e6;

  /// [session] as a list or a read answers it: unread when activity came
  /// after its watermark (none: read), without what only this fake keeps.
  static Map<String, dynamic> _row(Map<String, dynamic> session) {
    final lastRead = session['last_read_at'] as num?;
    final active = (session['last_active'] as num?) ?? 0;
    return <String, dynamic>{
      for (final MapEntry(:key, :value) in session.entries)
        if (key != 'refuse_changes') key: value,
      'unread': lastRead != null && active > lastRead,
    };
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    Future<void> json(Object? body, [int status = 200]) async {
      response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await response.close();
    }

    final headers = <String, String>{};
    request.headers.forEach((name, values) => headers[name] = values.join(','));
    requestHeaders.add(headers);
    if (path == '/health') return json(<String, dynamic>{'status': 'ok'});
    if (request.headers.value('authorization') != 'Bearer $key') {
      return json(<String, dynamic>{'error': 'unauthorized'}, 401);
    }
    Future<Map<String, dynamic>> body() async {
      final text = await utf8.decoder.bind(request).join();
      return text.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>;
    }

    final segments = request.uri.pathSegments;
    switch ((request.method, path)) {
      case ('POST', '/api/platforms/conduit/events'):
        pluginOps.add(await body());
        if (pluginMissing) {
          return json(<String, dynamic>{
            'error': <String, dynamic>{'code': 'platform_unavailable'},
          }, 503);
        }
        return json(<String, dynamic>{'ok': true, 'expires': 1});
      case ('GET', '/health/detailed'):
        return json(<String, dynamic>{
          'status': 'ok',
          'active_sessions': sessions.length,
        });
      case ('GET', '/v1/capabilities'):
        final hook = onCapabilities;
        onCapabilities = null;
        await hook?.call();
        return json(<String, dynamic>{
          'features': <String, dynamic>{
            'run_approval_response': runApprovalResponse,
            'skills_api': true,
            'toolsets': true,
            'jobs': true,
            'jobs_admin': true,
            'session_resources': true,
            'run_unknown_resolution': true,
          },
        });
      case ('GET', '/v1/models'):
        return json(<String, dynamic>{
          'data': <Map<String, dynamic>>[
            <String, dynamic>{'id': 'hermes-agent'},
          ],
        });
      case ('GET', '/v1/skills'):
        if (holdSkills case final hold?) {
          if (!skillsAsked.isCompleted) skillsAsked.complete();
          await hold.future;
        }
        return json(<String, dynamic>{
          'skills': <Map<String, dynamic>>[
            <String, dynamic>{'name': 'review', 'description': 'Reviews code'},
          ],
        });
      case ('GET', '/v1/toolsets'):
        return json(<String, dynamic>{
          'toolsets': <Map<String, dynamic>>[
            <String, dynamic>{
              'name': 'web',
              'label': 'Web',
              'description': 'Search and fetch',
              'enabled': true,
              'tools': <String>['search', 'fetch'],
            },
          ],
        });
      case ('POST', '/api/sessions'):
        final created = await body();
        if (!newSessionAsked.isCompleted) newSessionAsked.complete();
        await holdNewSessions?.future;
        final id = _id('sess');
        // Untitled when none is given, as a real server leaves it.
        final title = created['title'] as String?;
        // A seed (the E2E's) may say which Hermes app started it and what
        // was said; a real server takes neither.
        sessions[id] = <String, dynamic>{
          'id': id,
          'title': title,
          'source': created['source'] as String? ?? 'api_server',
          'updated_at': DateTime.now().toUtc().toIso8601String(),
          'last_active': _now(),
          if (created['unread'] == true) 'last_read_at': 0.0,
          if (created['refuse_changes'] == true) 'refuse_changes': true,
        };
        messages[id] = <Map<String, dynamic>>[
          for (final m in (created['messages'] as List? ?? const <Object>[]))
            <String, dynamic>{
              'id': _id('msg'),
              ...(m as Map).cast<String, dynamic>(),
            },
        ];
        return json(<String, dynamic>{'id': id});
      case ('GET', '/api/sessions'):
        onSessionList?.call();
        onSessionList = null;
        // The API server lists no archived sessions.
        return json(<String, dynamic>{
          'sessions': [
            for (final s in sessions.values)
              if (s['archived'] != true) _row(s),
          ],
        });
      case ('POST', '/v1/runs'):
        final run = await body();
        final into = sessions[run['session_id']];
        final source = into?['source'] as String?;
        if (into != null && source != null && source != 'api_server') {
          return json(<String, dynamic>{
            'error': <String, dynamic>{
              'code': 'permission_denied',
              'message': 'this session belongs to another Hermes app',
            },
          }, 409);
        }
        runRequests.add(run);
        into?['last_active'] = _now();
        final id = _id('run');
        _runs[id] = run;
        return json(<String, dynamic>{'run_id': id, 'status': 'queued'});
      case ('POST', '/v1/responses'):
        return _respond(await body(), response);
      case ('GET', '/api/jobs'):
        jobListReads++;
        if (holdJobList case final hold?) {
          if (!jobListAsked.isCompleted) jobListAsked.complete();
          await hold.future;
        }
        if (refuseJobList) {
          return json(<String, dynamic>{'error': 'busy'}, 409);
        }
        return json(<String, dynamic>{'jobs': jobs.values.toList()});
      case ('POST', '/api/jobs'):
        final job = await body();
        final id = _id('job');
        jobs[id] = <String, dynamic>{...job, 'id': id, 'enabled': true};
        return json(jobs[id]);
    }
    if (segments.length >= 3 &&
        segments[0] == 'api' &&
        segments[1] == 'sessions') {
      final id = segments[2];
      if (!sessions.containsKey(id)) return json(null, 404);
      if (segments.length == 4 && segments[3] == 'messages') {
        if (holdMessages case final hold?) {
          if (!messagesAsked.isCompleted) messagesAsked.complete();
          await hold.future;
        }
        return json(<String, dynamic>{'messages': messages[id]});
      }
      if (segments.length == 4 && segments[3] == 'fork') {
        final copy = _id('sess');
        sessions[copy] = <String, dynamic>{
          ...sessions[id]!,
          'id': copy,
          'title': '${sessions[id]!['title']} (fork)',
          'source': 'api_server',
          'pinned': false,
          'archived': false,
          'hidden': false,
        };
        messages[copy] = <Map<String, dynamic>>[...?messages[id]];
        return json(<String, dynamic>{'id': copy});
      }
      if (request.method == 'PATCH') {
        // A title, the sidebar flags (pinned, archived, hidden), or read
        // state (unread: the watermark moved).
        final changes = await body();
        final session = sessions[id]!;
        if (session['refuse_changes'] == true) {
          return json(<String, dynamic>{
            'error': <String, dynamic>{
              'message': 'Session store unavailable',
              'code': 'session_db_unavailable',
            },
          }, 503);
        }
        for (final key in <String>['title', 'pinned', 'archived', 'hidden']) {
          if (changes.containsKey(key)) session[key] = changes[key];
        }
        if (changes['unread'] case final bool unread) {
          final active = (session['last_active'] as num?) ?? 0;
          session['last_read_at'] = unread ? 0.0 : max(_now(), active.toDouble());
          onReadState?.call(id, unread);
        }
        return json(<String, dynamic>{
          'object': 'hermes.session',
          'session': _row(session),
        });
      }
      if (request.method == 'DELETE') {
        sessions.remove(id);
        messages.remove(id);
        return json(<String, dynamic>{'ok': true});
      }
      if (request.method == 'GET' && segments.length == 3) {
        return json(<String, dynamic>{'session': _row(sessions[id]!)});
      }
    }
    if (segments.length >= 3 && segments[0] == 'v1' && segments[1] == 'runs') {
      final runId = segments[2];
      final run = _runs[runId];
      if (run == null) return json(null, 404);
      if (segments.length == 4 && segments[3] == 'approval') {
        final answer = await body();
        approvals.add(answer);
        if (approvalLost case final status?) return json(null, status);
        _waiting.remove(runId)?.complete(answer['choice'] != 'deny');
        return json(<String, dynamic>{'ok': true});
      }
      if (segments.length == 4 && segments[3] == 'stop') {
        stopped.add(runId);
        if (!firstStop.isCompleted) firstStop.complete();
        return json(<String, dynamic>{'run_id': runId, 'status': 'stopping'});
      }
      if (segments.length == 4 && segments[3] == 'events') {
        return _stream(runId, run, response);
      }
      if (segments.length == 3) {
        final held = RegExp(r'^hold:(\S+)').firstMatch('${run['input']}')?[1];
        final goesOn =
            held != null &&
            !stopped.contains(runId) &&
            !(_holds[held]?.isCompleted ?? false);
        return json(<String, dynamic>{
          'run_id': runId,
          'status': goesOn
              ? 'running'
              : stopped.contains(runId)
              ? 'cancelled'
              : 'completed',
          if (held != null && !goesOn)
            'output': '${run['input']}'.substring('hold:$held '.length),
        });
      }
    }
    if (segments.length >= 3 && segments[0] == 'api' && segments[1] == 'jobs') {
      final id = segments[2];
      final job = jobs[id];
      if (job == null) return json(null, 404);
      if (segments.length == 4) {
        switch (segments[3]) {
          case 'pause':
            job['enabled'] = false;
          case 'resume':
            job['enabled'] = true;
          case 'run':
            job['last_status'] = 'ok';
        }
        return json(job);
      }
      if (request.method == 'PATCH') {
        job.addAll(await body());
        return json(job);
      }
      if (request.method == 'DELETE') {
        jobs.remove(id);
        return json(<String, dynamic>{'ok': true});
      }
    }
    return json(<String, dynamic>{'error': 'not found'}, 404);
  }

  /// A `/v1/responses` turn: answered in the session its chain lives in
  /// (a new chain's, or the one Hermes moved it to), streamed as Responses
  /// events. `hold:<key>` holds it after its first word as a run is held.
  Future<void> _respond(
    Map<String, dynamic> body,
    HttpResponse response,
  ) async {
    responseRequests.add(body);
    final previous = body['previous_response_id'] as String?;
    var sessionId = previous == null ? null : responseSessions[previous];
    if (sessionId == null || movedChains.contains(sessionId)) {
      sessionId = _id('sess');
      sessions[sessionId] = <String, dynamic>{
        'id': sessionId,
        'title': null,
        'source': 'api_server',
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      };
      messages[sessionId] = <Map<String, dynamic>>[];
    }
    sessions[sessionId]?['last_active'] = _now();
    final responseId = _id('resp');
    responseSessions[responseId] = sessionId;
    final rawInput = body['input'];
    final input = rawInput is String ? rawInput : jsonEncode(rawInput);
    var answer = 'Echo: $input';
    String? hold;
    if (input.startsWith('hold:')) {
      final space = input.indexOf(' ');
      hold = space < 0 ? input.substring(5) : input.substring(5, space);
      answer = space < 0 ? hold : input.substring(space + 1);
    }
    response
      ..statusCode = 200
      ..headers.contentType = ContentType('text', 'event-stream')
      ..headers.set('x-hermes-session-id', sessionId);
    response.bufferOutput = false;
    void send(Map<String, dynamic> event) =>
        response.write('data: ${jsonEncode(event)}\n\n');
    send(<String, dynamic>{
      'type': 'response.created',
      'response': <String, dynamic>{'id': responseId, 'status': 'in_progress'},
    });
    final words = answer.split(' ');
    try {
      for (final (index, word) in words.indexed) {
        send(<String, dynamic>{
          'type': 'response.output_text.delta',
          'delta': index == words.length - 1 ? word : '$word ',
        });
        await response.flush();
        if (index == 0 && hold != null) {
          final reached = _heldReached.putIfAbsent(hold, Completer<void>.new);
          if (!reached.isCompleted) reached.complete();
          // The client going away ends the hold too, as a cut-off reply.
          final gone = response.done.then<bool>(
            (_) => true,
            onError: (Object _) => true,
          );
          final released = _holds
              .putIfAbsent(hold, Completer<void>.new)
              .future
              .then((_) => false);
          if (await Future.any(<Future<bool>>[released, gone])) {
            _settleHeld(hold, false);
            return;
          }
        }
      }
      send(<String, dynamic>{
        'type': 'response.completed',
        'response': <String, dynamic>{
          'id': responseId,
          'status': 'completed',
          'output': <Map<String, dynamic>>[
            <String, dynamic>{
              'type': 'message',
              'role': 'assistant',
              'content': <Map<String, dynamic>>[
                <String, dynamic>{'type': 'output_text', 'text': answer},
              ],
            },
          ],
        },
      });
      await response.close();
    } on Object {
      // The client went away mid-answer: nothing is recorded.
      if (hold != null) _settleHeld(hold, false);
      return;
    }
    messages[sessionId]!
      ..add(<String, dynamic>{
        'id': _id('msg'),
        'role': 'user',
        'content': input,
      })
      ..add(<String, dynamic>{
        'id': _id('msg'),
        'role': 'assistant',
        'content': answer,
        'response_id': responseId,
      });
    if (hold != null) _settleHeld(hold, true);
  }

  Future<void> _stream(
    String runId,
    Map<String, dynamic> run,
    HttpResponse response,
  ) async {
    response.headers
      ..contentType = ContentType('text', 'event-stream')
      ..set('cache-control', 'no-cache');
    response.bufferOutput = false;
    void send(Map<String, dynamic> event) {
      response.write(
        'data: ${jsonEncode(<String, dynamic>{...event, 'run_id': runId})}\n\n',
      );
    }

    final input = run['input'] as String? ?? '';
    var answer = 'Echo: $input';
    if (input.contains('approve')) {
      final decided = Completer<bool>();
      _waiting[runId] = decided;
      void asks(String description) => send(<String, dynamic>{
        'event': 'approval.request',
        'command': 'rm -rf build',
        'description': description,
        if (approvalGeneration case final generation?) ...{
          'prompt_id': 'approval-$generation',
          'execution_generation': generation,
          'choices': const ['once', 'session', 'always', 'deny'],
        },
      });
      _asks[runId] = (description) {
        send(const <String, dynamic>{'event': 'approval.responded'});
        asks(description);
        unawaited(response.flush());
      };
      asks('Clean the build folder');
      await response.flush();
      answer = await decided.future ? 'Approved and done.' : 'Not approved.';
    }
    final slow = input.toLowerCase().contains('slow');
    if (slow) {
      answer = List<String>.filled(
        15,
        'The tide turns past the harbour wall.',
      ).join(' ');
    }
    String? hold;
    if (input.startsWith('hold:')) {
      final space = input.indexOf(' ');
      hold = space < 0 ? input.substring(5) : input.substring(5, space);
      answer = space < 0 ? hold : input.substring(space + 1);
    }
    final words = answer.split(' ');
    try {
      if (input.startsWith('think:')) {
        for (final delta in const ['The moon ', 'decides.']) {
          send(<String, dynamic>{'event': 'reasoning.delta', 'delta': delta});
        }
        await response.flush();
      }
      for (final (index, word) in words.indexed) {
        final delta = index == words.length - 1 ? word : '$word ';
        send(<String, dynamic>{'event': 'message.delta', 'delta': delta});
        await response.flush();
        if (index == 0 && hold != null) {
          final reached = _heldReached.putIfAbsent(hold, Completer<void>.new);
          if (!reached.isCompleted) reached.complete();
          // The client going away ends the hold too, as a cut-off reply.
          final gone = response.done.then<bool>(
            (_) => true,
            onError: (Object _) => true,
          );
          final released = _holds
              .putIfAbsent(hold, Completer<void>.new)
              .future
              .then((_) => false);
          if (await Future.any(<Future<bool>>[released, gone])) {
            _settleHeld(hold, false);
            return;
          }
        }
        await Future<void>.delayed(Duration(milliseconds: slow ? 200 : 20));
      }
      send(<String, dynamic>{'event': 'run.completed', 'output': answer});
      await response.close();
      if (hold != null) _settleHeld(hold, true);
    } on Object {
      if (hold != null) _settleHeld(hold, false);
      return;
    }

    final sessionId = run['session_id'] as String?;
    if (sessionId != null && messages.containsKey(sessionId)) {
      messages[sessionId]!
        ..add(<String, dynamic>{
          'id': _id('msg'),
          'role': 'user',
          'content': input,
        })
        ..add(<String, dynamic>{
          'id': _id('msg'),
          'role': 'assistant',
          'content': answer,
          if (input.startsWith('think:')) 'reasoning': 'The moon decides.',
        });
    }
  }
}
