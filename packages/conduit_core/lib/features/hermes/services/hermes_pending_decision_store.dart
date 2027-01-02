import 'dart:convert';

import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/utils/sensitive_value_utils.dart';
import 'package:conduit_core/utils/unicode_prefix.dart';

import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/services/hermes_identifier.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show
        hermesCommandApprovalText,
        kMaxHermesApprovalSummaryCharacters,
        kMaxHermesDecisionCharacters;

enum HermesPendingDesktopDecisionKind {
  approval,
  clarification,
  sudo,
  secret,
  mcpSetup,
}

final class HermesPendingDesktopDecision {
  const HermesPendingDesktopDecision({
    required this.origin,
    required this.storedSessionId,
    required this.runtimeId,
    required this.requestId,
    required this.kind,
    required this.expiresAt,
    this.prompt,
    this.promptHidden = 0,
    this.mcpServer,
    this.mcpAction,
    this.choices = const <String>[],
    this.multiSelect = false,
    this.questions = const <HermesClarifyQuestion>[],
    this.profile,
    this.connectionId,
    this.approvalKind,
    this.access,
  });

  final String origin;
  final String storedSessionId;
  final String runtimeId;
  final String requestId;
  final HermesPendingDesktopDecisionKind kind;
  final DateTime expiresAt;
  final String? prompt;

  /// How many characters of an approval [prompt] leaves out.
  final int promptHidden;
  final String? mcpServer;
  final String? mcpAction;
  final List<String> choices;
  final bool multiSelect;

  /// A clarify form's questions, with the answers already locked.
  final List<HermesClarifyQuestion> questions;

  /// Profile that owns the session, when it is not the connection's own (a Bot
  /// Mode chat). Persisted because the in-memory session→profile map is empty
  /// after a restart, and answering under the wrong profile would target a
  /// same-id decision in a different profile.
  final String? profile;

  /// Saved Hermes connection that raised the decision. Null for records
  /// written before saved connections existed; those match by origin alone.
  final String? connectionId;

  /// An approval for a sandbox's folder (`access`) or site (`network`), and
  /// a folder's access (`read`, `read_write`): its card's words and answers.
  final String? approvalKind;
  final String? access;

  /// Whether this record belongs to [connectionId] (null matches any).
  bool belongsTo(String? connectionId) =>
      connectionId == null ||
      this.connectionId == null ||
      this.connectionId == connectionId;

  HermesDecisionKind? get decisionKind => switch (kind) {
    HermesPendingDesktopDecisionKind.approval => null,
    HermesPendingDesktopDecisionKind.clarification =>
      HermesDecisionKind.clarification,
    HermesPendingDesktopDecisionKind.sudo => HermesDecisionKind.sudo,
    HermesPendingDesktopDecisionKind.secret => HermesDecisionKind.secret,
    HermesPendingDesktopDecisionKind.mcpSetup => HermesDecisionKind.mcpSetup,
  };

  String get identity =>
      '${connectionId ?? ''}\u0000$origin\u0000$storedSessionId\u0000$requestId';

  String toStorage() => jsonEncode(<String, Object?>{
    'origin': origin,
    'stored_session_id': storedSessionId,
    'runtime_id': runtimeId,
    'request_id': requestId,
    'kind': kind.name,
    'expires_at': expiresAt.toUtc().toIso8601String(),
    if (prompt != null) 'prompt': prompt,
    if (kind == HermesPendingDesktopDecisionKind.approval)
      'prompt_hidden': promptHidden,
    if (mcpServer != null) 'mcp_server': mcpServer,
    if (mcpAction != null) 'mcp_action': mcpAction,
    if (choices.isNotEmpty) 'choices': choices,
    if (multiSelect) 'multi_select': true,
    if (questions.isNotEmpty)
      'questions': [for (final question in questions) question.toJson()],
    if (profile != null) 'profile': profile,
    if (connectionId != null) 'connection_id': connectionId,
    if (approvalKind != null) 'approval_kind': approvalKind,
    if (access != null) 'access': access,
  });

  static HermesPendingDesktopDecision? fromStorage(String source) {
    if (source.length > kMaxHermesPendingDecisionCharacters) return null;
    try {
      final value = jsonDecode(source);
      if (value is! Map) return null;
      final origin = value['origin'];
      final storedId = validateHermesOpaqueIdentifier(
        value['stored_session_id'],
      );
      final runtimeId = validateHermesOpaqueIdentifier(value['runtime_id']);
      final requestId = validateHermesOpaqueIdentifier(value['request_id']);
      final expiresAt = DateTime.tryParse(value['expires_at']?.toString() ?? '')
          ?.toUtc();
      HermesPendingDesktopDecisionKind? kind;
      for (final candidate in HermesPendingDesktopDecisionKind.values) {
        if (candidate.name == value['kind']) kind = candidate;
      }
      if (origin is! String ||
          origin.length > 2048 ||
          storedId == null ||
          runtimeId == null ||
          requestId == null ||
          kind == null ||
          expiresAt == null) {
        return null;
      }
      // Earlier builds saved a clarify form question by question
      // (`srq-x/q1`). Hermes answers only the whole form, which a resume
      // shows again, so such a card can no longer be answered.
      if (kind == HermesPendingDesktopDecisionKind.clarification &&
          requestId.contains('/')) {
        return null;
      }
      final isApproval = kind == HermesPendingDesktopDecisionKind.approval;
      final hidden = value['prompt_hidden'];
      final mcpServer = validateHermesBoundedString(
        value['mcp_server'],
        maxCharacters: 128,
      );
      final mcpAction = kHermesNamedMcpActions.contains(value['mcp_action'])
          ? value['mcp_action'] as String
          : null;
      final choices = _sanitizeChoices(value['choices']);
      return HermesPendingDesktopDecision(
        origin: origin,
        storedSessionId: storedId,
        runtimeId: runtimeId,
        requestId: requestId,
        kind: kind,
        expiresAt: expiresAt,
        prompt: switch (value['prompt']) {
          // Builds before `prompt_hidden` cut a command here without a word, and
          // a space at the cut went too. Hermes tells of it again, whole, once
          // the chat is open.
          final String prompt
              when isApproval &&
                  hidden == null &&
                  prompt.runes.length >= kMaxHermesDecisionCharacters - 1 &&
                  !prompt.endsWith('…') =>
            '$prompt…',
          // The bound the sanitizer keeps, in scalars of up to two UTF-16
          // units: a prompt read back is the prompt saved.
          final String prompt
              when _isWithin(
                prompt,
                isApproval
                    ? kMaxHermesApprovalSummaryCharacters
                    : kMaxHermesDecisionCharacters,
              ) =>
            prompt,
          _ => null,
        },
        promptHidden: isApproval && hidden is int && hidden > 0 ? hidden : 0,
        mcpServer: mcpServer,
        mcpAction: mcpAction,
        choices: choices,
        multiSelect: value['multi_select'] == true,
        // Sanitized again as read: a record saved by an earlier build may
        // hold an answer this one redacts.
        questions: kind == HermesPendingDesktopDecisionKind.clarification
            ? _sanitizeQuestions(
                hermesClarifyQuestions(value['questions']),
                const <String>[],
              )
            : const <HermesClarifyQuestion>[],
        // Same validation the RPC layer applies before a profile can scope a
        // request, so a tampered store cannot redirect one.
        profile: switch (validateHermesBoundedString(
          value['profile'],
          maxCharacters: 64,
        )) {
          final String name when HermesConfig.isValidDesktopProfile(name) =>
            name,
          _ => null,
        },
        connectionId: switch (value['connection_id']) {
          final String id when HermesConnectionProfile.isValidId(id) => id,
          _ => null,
        },
        approvalKind: kind == HermesPendingDesktopDecisionKind.approval
            ? switch (value['approval_kind']) {
                'access' || 'network' => value['approval_kind'] as String,
                _ => null,
              }
            : null,
        access: switch (value['access']) {
          'read' || 'read_write' when value['approval_kind'] == 'access' =>
            value['access'] as String,
          _ => null,
        },
      );
    } catch (_) {
      return null;
    }
  }
}

bool _isWithin(String text, int scalars) =>
    text.length <= 2 * scalars && text.runes.length <= scalars;

/// The longest stored record: a clarify form's questions and choices. Six
/// questions of a text, six choices and an answer, each at most 512 scalars
/// of up to two UTF-16 units, come to about 49,000 before JSON adds keys and
/// escapes. An approval's text ([kMaxHermesApprovalSummaryCharacters]) comes to
/// about 33,000, doubled at most where JSON escapes it.
const int kMaxHermesPendingDecisionCharacters = 131072;

/// Restart-safe presentation state only. Sensitive answers are deliberately
/// absent; Hermes remains authoritative for whether a request is resolved.
final class HermesPendingDecisionStore {
  HermesPendingDecisionStore._();

  static const int maxRecords = 64;
  static const Duration ttl = Duration(hours: 24);
  // Released once drained so a completed chain does not keep its creating
  // zone alive (see SecureCredentialStorage).
  static Future<void>? _writes;

  /// Saves a decision shown in a chat. Resolves to whether that changed a
  /// saved decision: a new one, or one whose content differs. A replay that
  /// only renews the expiry changes nothing.
  static Future<bool> upsert({
    required String origin,
    required String storedSessionId,
    required String runtimeId,
    required String requestId,
    required HermesPendingDesktopDecisionKind kind,
    String? prompt,
    // What a folder's or site's text, cut already, leaves out.
    int promptHidden = 0,
    String? mcpServer,
    String? mcpAction,
    Iterable<Object?> choices = const <Object?>[],
    bool multiSelect = false,
    Iterable<HermesClarifyQuestion> questions = const [],
    Iterable<String> sensitiveValues = const <String>[],
    String? profile,
    String? connectionId,
    ({String kind, String subject, String? access})? approval,
  }) => _serialize(() async {
    final stored = validateHermesOpaqueIdentifier(storedSessionId);
    final runtime = validateHermesOpaqueIdentifier(runtimeId);
    final request = validateHermesOpaqueIdentifier(
      requestId,
      sensitiveValues: sensitiveValues,
    );
    if (origin.isEmpty ||
        stored == null ||
        runtime == null ||
        request == null) {
      return false;
    }
    final records = _read();
    final identity =
        '${connectionId ?? ''}\u0000$origin\u0000$stored\u0000$request';
    // A record written before saved connections existed is this same request.
    // The connection adopts it, keeping its choices, instead of listing the
    // request twice.
    final legacyIdentity = connectionId == null
        ? null
        : '\u0000$origin\u0000$stored\u0000$request';
    HermesPendingDesktopDecision? previous;
    HermesPendingDesktopDecision? legacy;
    for (final candidate in records) {
      if (candidate.identity == identity) previous = candidate;
      if (candidate.identity == legacyIdentity) legacy = candidate;
    }
    previous ??= legacy;
    // Past a budget the text sanitizes to nothing: the earlier text, saved
    // under the secrets of its time, is not kept in its place either.
    final kept = sensitiveValuesExceedBudgets(sensitiveValues)
        ? null
        : previous;
    // Bounded again after redaction, which can lengthen a choice: what is
    // saved is what reads back, so a replay compares equal.
    final sanitizedChoices = _sanitizeChoices([
      for (final choice in _sanitizeChoices(choices))
        ?_sanitizePrompt(choice, sensitiveValues),
    ]);
    final sanitizedQuestions = kind ==
            HermesPendingDesktopDecisionKind.clarification
        ? _sanitizeQuestions(questions, sensitiveValues)
        : const <HermesClarifyQuestion>[];
    // A folder's or site's name is kept exactly (its text was made safe to
    // show already); the command's sanitizer would fold its spaces.
    final approvalText = kind != HermesPendingDesktopDecisionKind.approval
        ? null
        : approval != null
        ? _exactPrompt(prompt, promptHidden, sensitiveValues)
        : _commandPrompt(prompt, sensitiveValues);
    final record = HermesPendingDesktopDecision(
      origin: origin,
      storedSessionId: stored,
      runtimeId: runtime,
      requestId: request,
      kind: kind,
      expiresAt: DateTime.now().toUtc().add(ttl),
      // Keep a previously recorded profile when a refresh omits it, so an
      // update can never silently drop a bot chat back to the connection.
      profile: profile ?? previous?.profile,
      connectionId: connectionId,
      prompt: kind == HermesPendingDesktopDecisionKind.approval
          ? approvalText?.text
          : _sanitizePrompt(prompt, sensitiveValues),
      promptHidden: approvalText?.hidden ?? 0,
      approvalKind: kind == HermesPendingDesktopDecisionKind.approval
          ? approval?.kind
          : null,
      access: kind == HermesPendingDesktopDecisionKind.approval
          ? approval?.access
          : null,
      mcpServer: kind == HermesPendingDesktopDecisionKind.mcpSetup
          ? validateHermesBoundedString(mcpServer, maxCharacters: 128)
          : null,
      mcpAction:
          kind == HermesPendingDesktopDecisionKind.mcpSetup &&
              kHermesNamedMcpActions.contains(mcpAction)
          ? mcpAction
          : null,
      choices: sanitizedChoices.isEmpty
          ? kept?.choices ?? const <String>[]
          : sanitizedChoices,
      multiSelect:
          kind == HermesPendingDesktopDecisionKind.clarification &&
          (sanitizedChoices.isEmpty
              ? previous?.multiSelect ?? multiSelect
              : multiSelect),
      questions: sanitizedQuestions.isEmpty
          ? kept?.questions ?? const <HermesClarifyQuestion>[]
          : sanitizedQuestions,
    );
    final changed =
        previous == null ||
        previous.identity != record.identity ||
        !_sameContent(previous, record);
    records
      ..removeWhere(
        (candidate) =>
            candidate.identity == record.identity ||
            candidate.identity == legacyIdentity,
      )
      ..add(record);
    await _write(records);
    return changed;
  });

  /// Whether [a] and [b] save the same decision, whatever their expiry.
  static bool _sameContent(
    HermesPendingDesktopDecision a,
    HermesPendingDesktopDecision b,
  ) {
    // toStorage writes its keys in one order, so equal content encodes alike.
    String content(HermesPendingDesktopDecision record) => jsonEncode(
      Map<String, Object?>.from(jsonDecode(record.toStorage()) as Map)
        ..remove('expires_at'),
    );
    return content(a) == content(b);
  }


  /// Removes a saved decision; resolves to whether one was saved.
  static Future<bool> resolve({
    required String origin,
    required String runtimeId,
    required String requestId,
    String? connectionId,
  }) => _remove(
    (record) =>
        record.origin == origin &&
        record.belongsTo(connectionId) &&
        record.runtimeId == runtimeId &&
        record.requestId == requestId,
  );

  static Future<void> clearSession({
    required String origin,
    required String storedSessionId,
    String? connectionId,
  }) => _remove(
    (record) =>
        record.origin == origin &&
        record.belongsTo(connectionId) &&
        record.storedSessionId == storedSessionId,
  );

  static Future<void> clearOrigin(String origin) =>
      _remove((record) => record.origin == origin);

  /// Removes one saved connection's records, plus records written before
  /// saved connections existed for its [origin].
  static Future<void> clearConnection({
    required String connectionId,
    String? origin,
  }) => _remove(
    (record) =>
        record.connectionId == connectionId ||
        (record.connectionId == null &&
            origin != null &&
            record.origin == origin),
  );

  static Future<void> rebindSession({
    required String origin,
    required String fromStoredSessionId,
    required String toStoredSessionId,
    required String runtimeId,
    String? connectionId,
  }) => _serialize(() async {
    final records = _read();
    final rebound = <HermesPendingDesktopDecision>[];
    for (final record in records) {
      final candidate =
          record.origin == origin &&
              record.belongsTo(connectionId) &&
              record.storedSessionId == fromStoredSessionId
          ? HermesPendingDesktopDecision(
              origin: record.origin,
              storedSessionId: toStoredSessionId,
              runtimeId: runtimeId,
              requestId: record.requestId,
              kind: record.kind,
              expiresAt: record.expiresAt,
              prompt: record.prompt,
              promptHidden: record.promptHidden,
              mcpServer: record.mcpServer,
              mcpAction: record.mcpAction,
              choices: record.choices,
              multiSelect: record.multiSelect,
              questions: record.questions,
              // A rebind (compaction lineage) must not drop the owning bot
              // profile, or the rebound decision answers under the connection.
              profile: record.profile,
              connectionId: record.connectionId,
              approvalKind: record.approvalKind,
              access: record.access,
            )
          : record;
      rebound.removeWhere(
        (existing) => existing.identity == candidate.identity,
      );
      rebound.add(candidate);
    }
    await _write(rebound);
  });

  static Future<List<HermesPendingDesktopDecision>> forSession({
    required String origin,
    required String storedSessionId,
    String? connectionId,
  }) async {
    var records = const <HermesPendingDesktopDecision>[];
    await _serialize(() async {
      records = _read();
      await _write(records);
    });
    return List.unmodifiable(
      records.where(
        (record) =>
            record.origin == origin &&
            record.belongsTo(connectionId) &&
            record.storedSessionId == storedSessionId,
      ),
    );
  }

  static Future<bool> _remove(
    bool Function(HermesPendingDesktopDecision record) predicate,
  ) => _serialize(() async {
    final records = _read();
    final before = records.length;
    records.removeWhere(predicate);
    if (records.length == before) return false;
    await _write(records);
    return true;
  });

  static List<HermesPendingDesktopDecision> _read() {
    if (!PreferencesStore.isReady) return <HermesPendingDesktopDecision>[];
    final now = DateTime.now().toUtc();
    return <HermesPendingDesktopDecision>[
      for (final source
          in PreferencesStore.getStringList(
                PreferenceKeys.hermesPendingDesktopDecisions,
              ) ??
              const <String>[])
        if (HermesPendingDesktopDecision.fromStorage(source) case final record?
            when record.expiresAt.isAfter(now))
          record,
    ];
  }

  static Future<void> _write(List<HermesPendingDesktopDecision> records) {
    final bounded = records.length <= maxRecords
        ? records
        : records.sublist(records.length - maxRecords);
    return PreferencesStore.putChecked(
      PreferenceKeys.hermesPendingDesktopDecisions,
      bounded.map((record) => record.toStorage()).toList(growable: false),
    );
  }

  static Future<T> _serialize<T>(Future<T> Function() operation) {
    final result = (_writes ?? Future<void>.value()).then((_) => operation());
    late final Future<void> tail;
    tail = result.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_writes, tail)) _writes = null;
    });
    _writes = tail;
    return result;
  }
}

List<String> _sanitizeChoices(Object? value) {
  if (value is! Iterable) return const <String>[];
  final result = <String>[];
  for (final candidate in value) {
    final choice = validateHermesBoundedString(candidate, maxCharacters: 80);
    if (choice != null && choice.isNotEmpty && !result.contains(choice)) {
      result.add(choice);
      if (result.length == 8) break;
    }
  }
  return List.unmodifiable(result);
}

/// A form's questions with secrets redacted from their text and choices.
List<HermesClarifyQuestion> _sanitizeQuestions(
  Iterable<HermesClarifyQuestion> questions,
  Iterable<String> sensitiveValues,
) {
  final result = <HermesClarifyQuestion>[];
  for (final question in questions.take(kMaxHermesClarifyQuestions)) {
    final text = _sanitizePrompt(question.text, sensitiveValues);
    if (text == null) continue;
    result.add(
      HermesClarifyQuestion(
        id: question.id,
        text: text,
        choices: List.unmodifiable([
          // A restored form answers with the stored choice: one the store
          // would cut, redact or reflow is left out instead of sent altered.
          for (final choice in question.choices)
            if (_sanitizePrompt(choice, sensitiveValues) == choice) choice,
        ]),
        multiSelect: question.multiSelect,
        locked: question.locked,
        lockedAnswer: question.lockedAnswer == null
            ? null
            : _sanitizePrompt(question.lockedAnswer, sensitiveValues),
      ),
    );
  }
  return List.unmodifiable(result);
}

/// A lone surrogate is stored as a six-character escape: it becomes the
/// replacement character, so a field's budget holds in JSON too.
String _withoutLoneSurrogates(String text) => String.fromCharCodes([
  for (final rune in text.runes)
    rune >= 0xD800 && rune <= 0xDFFF ? 0xFFFD : rune,
]);

/// [text] as a saved decision keeps it: [sensitiveValues] and credentials
/// redacted from the whole of it, then bounded. Null when nothing is left.
String? hermesRedactPendingDecisionText(
  String text,
  Iterable<String> sensitiveValues,
) => _sanitizePrompt(text, sensitiveValues);

String? _sanitizePrompt(String? value, Iterable<String> sensitiveValues) {
  if (value == null || value.trim().isEmpty) return null;
  if (sensitiveValuesExceedBudgets(sensitiveValues)) return null;
  final secrets =
      sensitiveValues
          .where((secret) => secret.isNotEmpty)
          .toSet()
          .toList(growable: false)
        ..sort((a, b) => b.length.compareTo(a.length));
  var safe = redactSensitiveValuesInUnicodePrefix(
    value,
    sensitiveValues: secrets,
    maxVisibleScalars: kMaxHermesDecisionCharacters,
  );
  // A whole Authorization or Cookie value goes, scheme and all, as do quoted
  // and Bearer credentials.
  safe = redactCredentialLabels(safe)
      .replaceAllMapped(
        RegExp(r'\b(cookie)\b\s*[:=][^\r\n]*', caseSensitive: false),
        (match) => '${match.group(1)}: [REDACTED]',
      )
      .replaceAll(RegExp(r'[\u0000-\u001F\u007F-\u009F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  safe = _withoutLoneSurrogates(safe);
  // A marker can outgrow what it replaced: the field keeps its budget, so a
  // record stays within what is read back.
  final scalars = safe.runes;
  if (scalars.length > kMaxHermesDecisionCharacters) {
    safe = String.fromCharCodes(
      scalars.take(kMaxHermesDecisionCharacters),
    ).trim();
  }
  return safe.isEmpty ? null : safe;
}

/// A command approval's text as its card shows it.
HermesApprovalText? _commandPrompt(
  String? value,
  Iterable<String> sensitiveValues,
) {
  final shown = hermesCommandApprovalText(
    value,
    sensitiveValues: sensitiveValues,
  );
  return shown == null
      ? null
      : (text: _withoutLoneSurrogates(shown.text), hidden: shown.hidden);
}

/// A sandbox approval's text, as `hermesSandboxApprovalText` made it, with the
/// connection's secrets redacted and the stored bound kept; never folded.
/// [hidden] is what it left out already.
HermesApprovalText? _exactPrompt(
  String? value,
  int hidden,
  Iterable<String> sensitiveValues,
) {
  if (value == null || value.trim().isEmpty) return null;
  if (sensitiveValuesExceedBudgets(sensitiveValues)) return null;
  final secrets = sensitiveValues.where((secret) => secret.isNotEmpty);
  // The text was redacted once already: the text between its markers is
  // redacted again, never a marker itself, so saving it again changes
  // nothing. Nothing is cut here but by the marked bound below.
  final safe = [
    for (final part in value.split('[REDACTED]'))
      redactSensitiveValuesInUnicodePrefix(
        part,
        sensitiveValues: secrets,
        maxVisibleScalars: part.runes.length,
      ),
  ].join('[REDACTED]');
  // Replacement markers can outgrow what they replaced: the stored bound is
  // kept after them, as it is read back.
  final cut = hermesApprovalCut(
    _withoutLoneSurrogates(safe),
    kMaxHermesApprovalSummaryCharacters,
  );
  return (text: cut.text, hidden: hidden + cut.hidden);
}
