part of 'hermes_desktop_api_service.dart';

/// The most side tasks a chat keeps; the oldest answered ones go first.
const int _kMaxHermesSideTasks = 20;

/// The most characters of an answer kept; a longer one is cut.
const int _kMaxHermesSideAnswerCharacters = 200000;

/// The most answers kept that came before their task's id.
const int _kMaxHermesEarlySideAnswers = 32;

/// The most completions a menu is given.
const int _kMaxHermesCompletions = 200;

@visibleForTesting
bool hermesSlashNeedsCommandDispatch(HermesDesktopRpcException error) =>
    error.code == -32601 || error.code == 4018;

@visibleForTesting
String hermesExpandedAliasCommand(String target, String original) {
  final argument = original
      .replaceFirst(RegExp(r'^/+'), '')
      .split(' ')
      .skip(1)
      .join(' ')
      .trim();
  return argument.isEmpty ? target : '$target $argument';
}

extension _HermesDesktopSideTaskEvents on HermesDesktopApiService {
  /// Keeps the answer [event] carries for a side task this client asked.
  void _observeSideTaskEvent(HermesDesktopEvent event) {
    final kind = switch (event.type) {
      'btw.complete' => HermesSideTaskKind.btw,
      'background.complete' => HermesSideTaskKind.background,
      _ => null,
    };
    final runtimeId = event.sessionId;
    if (kind == null || runtimeId == null || _closed) return;
    final storedId = _storedIdForRuntime(runtimeId) ?? runtimeId;
    final taskId = validateHermesOpaqueIdentifier(event.payload['task_id']);
    if (taskId == null) return;
    final raw = event.payload['text'];
    var text = raw is String ? raw.trim() : '';
    if (text.length > _kMaxHermesSideAnswerCharacters) {
      text = '${text.substring(0, _kMaxHermesSideAnswerCharacters)}…';
    }
    final tasks = _sideTasks[storedId];
    final index =
        tasks?.indexWhere(
          (task) => task.id == taskId && task.kind == kind && task.running,
        ) ??
        -1;
    if (index < 0) {
      // Hermes starts the side agent before it answers with the task id:
      // a quick answer can come first, and Hermes keeps no other copy.
      _earlySideAnswers[taskId] = text;
      while (_earlySideAnswers.length > _kMaxHermesEarlySideAnswers) {
        _earlySideAnswers.remove(_earlySideAnswers.keys.first);
      }
      return;
    }
    tasks![index] = tasks[index].answered(text);
    _sideTaskChanges.add(storedId);
  }
}

/// A Hermes chat's `/` commands as Hermes Desktop runs them over a Desktop
/// Gateway: the command catalog, the gateway's completions, side questions
/// and background runs, and the approval mode.
extension HermesDesktopChatCommands on HermesDesktopApiService {
  /// The rows of a Hermes chat's `/` menu
  /// ([hermesSlashCommandsFromCatalog]).
  Future<List<HermesSlashCommand>> slashCommands() async {
    await _ensureConnected();
    return hermesSlashCommandsFromCatalog(
      await _rpc.request<Object?>('commands.catalog'),
    );
  }

  /// The gateway's completions for a command's words: [text] is the
  /// message so far. In [storedId]'s session when given (its skills and
  /// folder), else the connection's.
  Future<HermesCompletions> completeSlash(String text, {String? storedId}) =>
      _complete('complete.slash', {'text': text}, storedId);

  /// The gateway's completions for an `@` [word]: paths in the chat's
  /// folder on the gateway's machine, and references (`@diff`, `@file:`).
  Future<HermesCompletions> completePath(String word, {String? storedId}) =>
      _complete('complete.path', {'word': word}, storedId);

  Future<HermesCompletions> _complete(
    String method,
    Map<String, Object?> params,
    String? storedId,
  ) async {
    await _ensureConnected();
    final binding = storedId == null ? null : await _resume(storedId);
    final result = _object(
      await _rpc.request<Object?>(
        method,
        params: {
          ...params,
          if (binding != null) ...{
            'session_id': binding.runtimeId,
            ..._sessionScope(binding.storedId),
          },
        },
      ),
    );
    final rows = result['items'];
    final items = <HermesCompletion>[
      if (rows is List)
        for (final row in rows.take(_kMaxHermesCompletions))
          if (row is Map)
            if (validateHermesBoundedString(
                  row['text'],
                  maxCharacters: 4096,
                  trim: false,
                )
                case final text?)
              HermesCompletion(
                text: text,
                display:
                    validateHermesBoundedString(
                      row['display'],
                      maxCharacters: 4096,
                    ) ??
                    text,
                meta:
                    validateHermesBoundedString(
                      row['meta'],
                      maxCharacters: 4096,
                      allowEmpty: true,
                    ) ??
                    '',
              ),
    ];
    final from = result['replace_from'];
    return (items: items, replaceFrom: from is int && from >= 0 ? from : null);
  }

  /// Asks [text] of [storedId] apart from its turns: a side question
  /// answered from a snapshot of the chat, or a run in a separate
  /// background session. The answer comes later ([sideTaskChanges]).
  Future<HermesSideTask> askAside(
    String storedId,
    HermesSideTaskKind kind,
    String text,
  ) async {
    final prompt = text.trim();
    if (prompt.isEmpty) throw ArgumentError.value(text, 'text', 'is empty');
    final binding = await _resume(storedId);
    // A running task is never dropped (its answer would be lost): past the
    // limit, no more are asked until one is answered or dismissed. One
    // being asked holds its place, so two asked at once never take one.
    final running =
        _sideTasks[binding.storedId]?.where((task) => task.running).length ?? 0;
    final asked = _sideTasksAsked[binding.storedId] ?? 0;
    if (running + asked >= _kMaxHermesSideTasks) {
      throw StateError('Too many side questions are still being answered.');
    }
    _sideTasksAsked[binding.storedId] = asked + 1;
    final Map<String, dynamic> result;
    try {
      result = _object(
        await _rpc.request<Object?>(
          kind == HermesSideTaskKind.btw ? 'prompt.btw' : 'prompt.background',
          params: {
            'session_id': binding.runtimeId,
            'text': prompt,
            ..._sessionScope(binding.storedId),
          },
        ),
      );
    } finally {
      final left = (_sideTasksAsked[binding.storedId] ?? 1) - 1;
      if (left > 0) {
        _sideTasksAsked[binding.storedId] = left;
      } else {
        _sideTasksAsked.remove(binding.storedId);
      }
    }
    final id = validateHermesOpaqueIdentifier(result['task_id']);
    if (id == null) {
      throw const FormatException('Hermes returned no task id.');
    }
    final sent = HermesSideTask(id: id, kind: kind, prompt: prompt);
    final early = _earlySideAnswers.remove(id);
    final task = early == null ? sent : sent.answered(early);
    final tasks = _sideTasks.putIfAbsent(
      binding.storedId,
      () => <HermesSideTask>[],
    )..add(task);
    while (tasks.length > _kMaxHermesSideTasks) {
      final answered = tasks.indexWhere((task) => !task.running);
      if (answered < 0) break;
      tasks.removeAt(answered);
    }
    _sideTaskChanges.add(binding.storedId);
    return task;
  }

  /// [storedId]'s side tasks, oldest first.
  List<HermesSideTask> sideTasksFor(String storedId) =>
      List<HermesSideTask>.unmodifiable(
        _sideTasks[_bindings[storedId]?.storedId ?? storedId] ??
            const <HermesSideTask>[],
      );

  /// Stored ids of chats whose side tasks changed.
  Stream<String> get sideTaskChanges => _sideTaskChanges.stream;

  /// Puts away [storedId]'s side task [taskId]. False when there was none.
  bool dismissSideTask(String storedId, String taskId) {
    final key = _bindings[storedId]?.storedId ?? storedId;
    final tasks = _sideTasks[key];
    if (tasks == null) return false;
    final before = tasks.length;
    tasks.removeWhere((task) => task.id == taskId);
    if (tasks.length == before) return false;
    if (tasks.isEmpty) _sideTasks.remove(key);
    _sideTaskChanges.add(key);
    return true;
  }

  /// When the agent asks before acting; null where it cannot be read and
  /// set from here (a session authority, or a gateway that refuses it).
  Future<HermesApprovalMode?> approvalMode() async {
    await _ensureConnected();
    if (_canonical) return null;
    try {
      return _approvalModeFrom(
        await _rpc.request<Object?>(
          'config.get',
          params: {'key': 'approvals.mode'},
        ),
      );
    } on HermesDesktopRpcException catch (error) {
      if (error.deliveryAmbiguous) rethrow;
      return null;
    }
  }

  /// Sets when the agent asks before acting; answers with the mode the
  /// gateway kept.
  Future<HermesApprovalMode> setApprovalMode(HermesApprovalMode mode) async {
    await _ensureConnected();
    if (_canonical) {
      throw StateError('This Hermes gateway does not take approval modes.');
    }
    return _approvalModeFrom(
          await _rpc.request<Object?>(
            'config.set',
            params: {'key': 'approvals.mode', 'value': mode.name},
          ),
        ) ??
        mode;
  }

  HermesApprovalMode? _approvalModeFrom(Object? result) {
    final value = _object(result)['value']?.toString().trim().toLowerCase();
    return HermesApprovalMode.values
        .where((mode) => mode.name == value)
        .firstOrNull;
  }

  /// Whether the gateway on the current socket can redirect a running turn
  /// (`session.redirect`): Desktop contract 4 and later, and a session
  /// authority.
  bool get redirectAvailable =>
      _rpc.sessionAuthority || _currentDesktopContract >= 4;
}
