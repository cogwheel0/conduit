import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:conduit_core/conduit_core.dart';
import 'package:meta/meta.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';
import 'package:conduit_core/auth/oidc/oidc_pkce.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/network/external_link.dart';
import 'package:conduit_core/network/upload_timeout.dart';

import 'package:conduit_core/features/hermes/models/hermes_project.dart';
import 'package:conduit_core/features/hermes/models/hermes_background_work.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_context_usage.dart';
import 'package:conduit_core/features/hermes/models/hermes_error_surface.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_fallbacks.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_settings.dart';
import 'package:conduit_core/features/hermes/models/hermes_gateway_tasks.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/models/hermes_job_delivery.dart';
import 'package:conduit_core/features/hermes/models/hermes_mcp.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_queued_turn.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/models/hermes_session_tools.dart';
import 'package:conduit_core/features/hermes/models/hermes_side_task.dart';
import 'package:conduit_core/features/hermes/models/hermes_slash_command.dart';
import 'package:conduit_core/features/hermes/models/hermes_todo.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_segments.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/features/hermes/services/hermes_http_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_access.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_identifier.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_stream_parser.dart';
import 'package:conduit_core/models/answer_failure.dart';
import 'package:conduit_core/features/hermes/services/hermes_json_guard.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_queued_answer.dart'
    show hermesRowsEndInAnswer;
import 'package:conduit_core/features/hermes/services/hermes_reach_wait.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show hermesSandboxApprovalSummary;
import 'package:conduit_core/features/hermes/services/hermes_tool_failure.dart';
import 'package:conduit_core/features/hermes/services/hermes_turn_usage.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart'
    show kHermesScheduledSessionSource, kMaxHermesSessionTitleCharacters;
import 'package:conduit_core/utils/sensitive_value_utils.dart';

part 'hermes_desktop_administration.dart';
part 'hermes_desktop_audio.dart';
part 'hermes_desktop_auth_rest.dart';
part 'hermes_desktop_bots.dart';
part 'hermes_desktop_chat_commands.dart';
part 'hermes_desktop_background_work.dart';
part 'hermes_desktop_canonical.dart';
part 'hermes_desktop_context.dart';
part 'hermes_desktop_event_projection.dart';
part 'hermes_desktop_gateway_fallbacks.dart';
part 'hermes_desktop_gateway_model.dart';
part 'hermes_desktop_gateway_settings.dart';
part 'hermes_desktop_gateway_tasks.dart';
part 'hermes_desktop_live_runtime.dart';
part 'hermes_desktop_live_words.dart';
part 'hermes_desktop_projects.dart';
part 'hermes_desktop_queue.dart';
part 'hermes_desktop_raw_rest.dart';
part 'hermes_desktop_rooms.dart';
part 'hermes_desktop_session_runs.dart';
part 'hermes_desktop_session_titles.dart';
part 'hermes_desktop_session_tools.dart';
part 'hermes_desktop_todos.dart';
part 'hermes_desktop_turn_runtime.dart';
part 'hermes_desktop_unheard_ends.dart';
part 'hermes_desktop_working_directories.dart';

typedef HermesDesktopCredentialsWriter = Future<void> Function(
  HermesDesktopCredentials credentials,
);

/// The gateway tokens stored for a client's connection, read as it is about
/// to renew. Another client may have rotated them since it read its own.
typedef HermesDesktopTokensReader = Future<HermesDesktopTokenSet?> Function();

/// Runs [action] while no other client of the same gateway connection runs
/// one: a renewal reads the stored tokens, spends their refresh token and
/// saves the new ones, and a sign-in reads and replaces them, each as one
/// step.
typedef HermesDesktopTokenGuard =
    Future<T> Function<T>(Future<T> Function() action);

/// A [HermesDesktopCredentialsWriter] refused a token rotation because
/// another client of the same gateway tokens stored its own first. The
/// stored tokens are the newer ones; nobody signed out.
final class HermesTokenRotationSuperseded extends StateError {
  HermesTokenRotationSuperseded()
    : super('Another client stored a newer Hermes token rotation.');
}

({String? model, String? provider}) hermesDesktopSessionModelSelection(
  String? model,
  String? provider,
) {
  final rawModel = model?.trim();
  final rawProvider = provider?.trim();
  final safeModel = validateHermesOpaqueIdentifier(rawModel);
  final safeProvider = validateHermesOpaqueIdentifier(rawProvider);
  if (safeModel == null ||
      (rawProvider?.isNotEmpty == true && safeProvider == null)) {
    return (model: null, provider: null);
  }
  // The synthetic fallback means "use Hermes' configured default"; sending
  // the literal model name "default" creates the wrong per-session override.
  if (safeModel == 'default' && safeProvider == null) {
    return (model: null, provider: null);
  }
  return (model: safeModel, provider: safeProvider);
}

/// Returns models discovered from explicitly configured providers in a
/// `model.options` response.
List<Map<String, dynamic>> parseHermesDesktopConfiguredModels(
  Map<String, dynamic> result,
) {
  final models = <Map<String, dynamic>>[];
  final seen = <String>{};

  void addModel(Object? rawModel, String provider, Object? capabilities) {
    if (models.length >= 1000 || provider.isEmpty) return;
    final model = rawModel is Map
        ? (rawModel['id'] ?? rawModel['name'])?.toString().trim()
        : rawModel?.toString().trim();
    if (model == null || model.isEmpty || !seen.add('$provider\u0000$model')) {
      return;
    }
    models.add({
      'id': model,
      'name': rawModel is Map ? (rawModel['name'] ?? model).toString() : model,
      'provider': provider,
      if (capabilities is Map)
        'capabilities': Map<String, dynamic>.from(capabilities),
    });
  }

  final providers = result['providers'];
  if (providers is List) {
    for (final raw in providers.take(1000)) {
      if (raw is! Map) continue;
      final row = Map<String, dynamic>.from(raw);
      if (row['authenticated'] == false) continue;
      final provider = (row['slug'] ?? row['id'] ?? row['name'])
          ?.toString()
          .trim();
      if (provider == null || provider.isEmpty) continue;
      final providerModels = row['models'];
      if (providerModels is! List) continue;
      final capabilities = row['capabilities'];
      for (final model in providerModels) {
        final modelId = model is Map
            ? (model['id'] ?? model['name'])?.toString()
            : model?.toString();
        addModel(
          model,
          provider,
          capabilities is Map ? capabilities[modelId] : null,
        );
        if (models.length >= 1000) break;
      }
    }
  }

  return models;
}

/// Default and smallest page sizes for `GET /api/sessions/{id}/messages`.
///
/// A single 500-message page of a long tool-heavy conversation can exceed the
/// REST transport's character cap, so the pager starts smaller and shrinks
/// further whenever a page is rejected as too large.
const int kHermesDesktopTranscriptPageSize = 200;
const int kHermesDesktopTranscriptTailPageSize = 50;
const int kHermesDesktopTranscriptMinimumPageSize = 25;

/// How many rows a page with no question reads back first, looking for the
/// question of the turn it opens partway into.
const int kHermesDesktopTranscriptLookBackSlice = 10;

/// One page of a Hermes session's stored transcript, in chronological order.
final class HermesTranscriptPage {
  const HermesTranscriptPage({
    required this.messages,
    required this.hasOlder,
    this.nextOffset,
    this.nextCursor,
    this.honoredLatest = false,
    this.reset = false,
    this.byCursor = false,
    this.leading = const [],
  });

  final List<Map<String, dynamic>> messages;
  final bool hasOlder;
  final int? nextOffset;
  final String? nextCursor;
  final bool honoredLatest;
  final bool reset;

  /// Whether older pages are asked for by [nextCursor] (a Bot Chat), which
  /// ignores an offset, even once no cursor is left.
  final bool byCursor;

  /// The rows the read returned before [messages]' first question: the end
  /// of an earlier turn, which [messages] leaves to the older page. Merged
  /// onto rows already loaded, the page takes them back, so they still
  /// meet the loaded window.
  final List<Map<String, dynamic>> leading;
}

/// True only when a Desktop Gateway REST transcript response proves the
/// server honored `order=latest` by echoing `pagination.order == 'latest'`.
/// Older Hermes gateways silently ignore `order` and page from the oldest
/// row while omitting that echo.
@visibleForTesting
bool hermesDesktopPageHonorsLatestOrder(Map<String, dynamic> response) {
  final pagination = response['pagination'];
  return pagination is Map && pagination['order'] == 'latest';
}

/// Fetches a single transcript page, shrinking the requested limit for this
/// page alone when a dense page exceeds the transport frame cap.
@visibleForTesting
Future<({Map<String, dynamic> response, int usedLimit})>
loadHermesDesktopSingleTranscriptPage(
  Future<Map<String, dynamic>> Function(int limit) loadPage, {
  int pageSize = kHermesDesktopTranscriptTailPageSize,
  int minimumPageSize = kHermesDesktopTranscriptMinimumPageSize,
}) async {
  assert(pageSize > 0 && minimumPageSize > 0);
  var currentLimit = pageSize;
  while (true) {
    try {
      final response = await loadPage(currentLimit);
      return (response: response, usedLimit: currentLimit);
    } on HermesResponseTooLargeException {
      if (currentLimit <= minimumPageSize) rethrow;
      currentLimit = max(minimumPageSize, currentLimit ~/ 2);
      DebugLogger.warning(
        'transcript-page-too-large',
        scope: 'hermes/desktop',
        data: {'retryLimit': currentLimit},
      );
    }
  }
}

/// The smallest row id among [rows]: the oldest row a window holds, which an
/// older page must meet. Null when no row knows its id.
int? hermesOldestRowId(Iterable<Map<String, dynamic>> rows) {
  int? oldest;
  for (final row in rows) {
    final rowId = hermesTranscriptRowId(row);
    if (rowId != null && (oldest == null || rowId < oldest)) oldest = rowId;
  }
  return oldest;
}

/// The rows of a session just older than row [anchor] (the oldest row a
/// window holds), read newest first by offset, and where [anchor] now sits.
///
/// Every read of older rows by offset goes through here, so that no row is
/// joined to a window without proof that it meets it. The read is asked at
/// [guess], the newest-first index last known for [anchor], so that [anchor]
/// is the newest row it returns while nothing moved: it overlaps what the
/// window holds by that one row, and costs no extra request. Rows added or
/// taken off since (here or by another client) move [anchor]; it is then
/// looked for by row id, which only grows along a session, a few reads at
/// most. Null when it cannot be found: the caller keeps what it holds and
/// its position, and says the read failed.
///
/// [read] reads [limit] rows newest first from an offset, chronologically
/// ordered, with the limit the server applied; null when the server did not
/// read newest first.
Future<({List<Map<String, dynamic>> older, int anchorIndex, bool more})?>
readHermesRowsBefore({
  required int anchor,
  required int guess,
  required int limit,
  required Future<({List<Map<String, dynamic>> rows, int limit})?> Function(
    int offset,
    int limit,
  )
  read,
  int maxReads = 4,
}) async {
  var at = max(0, guess);
  for (var reads = 0; reads < maxReads; reads++) {
    final page = await read(at, limit);
    if (page == null) return null;
    final rows = page.rows;
    final full = rows.length >= page.limit;
    final meet = rows.lastIndexWhere(
      (row) => hermesTranscriptRowId(row) == anchor,
    );
    if (meet >= 0) {
      final anchorIndex = at + rows.length - 1 - meet;
      final older = rows.sublist(0, meet);
      // The anchor closes the read and older rows are past it: read again
      // with the anchor as the newest row.
      if (older.isEmpty && full) {
        if (anchorIndex == at) return null;
        at = anchorIndex;
        continue;
      }
      return (older: older, anchorIndex: anchorIndex, more: full);
    }
    if (rows.isEmpty) {
      if (at == 0) return null;
      at = max(0, at - (limit - 1));
      continue;
    }
    final newest = hermesTranscriptRowId(rows.last);
    final oldest = hermesTranscriptRowId(rows.first);
    if (newest == null || oldest == null) return null;
    if (newest < anchor) {
      // Rows were taken off after the anchor: it sits nearer the newest.
      if (at == 0) return null;
      at = max(0, at - (limit - 1));
    } else if (oldest > anchor && full) {
      // Rows were added after the anchor: it sits further back.
      at = at + rows.length - 1;
    } else {
      // The anchor would be in this read and is not: it was taken off.
      return null;
    }
  }
  return null;
}

/// Prepends an older page onto [existingRaw], deduplicating by durable
/// `row_id` when new turns shifted an offset-paged window.
({
  List<Map<String, dynamic>> raw,
  List<Map<String, dynamic>> keptOlder,
  bool hasOlder,
  int? nextOffset,
  String? nextCursor,
  bool reset,
})
prependHermesOlderTranscriptPage(
  List<Map<String, dynamic>> existingRaw,
  HermesTranscriptPage olderPage,
) {
  if (olderPage.reset) {
    final replaced = List<Map<String, dynamic>>.of(olderPage.messages);
    return (
      raw: replaced,
      keptOlder: replaced,
      hasOlder: olderPage.hasOlder,
      nextOffset: olderPage.nextOffset,
      nextCursor: olderPage.nextCursor,
      reset: true,
    );
  }
  final existingRowIds = <int>{};
  int? minExistingRowId;
  for (final row in existingRaw) {
    final rowId = hermesTranscriptRowId(row);
    if (rowId != null) {
      existingRowIds.add(rowId);
      if (minExistingRowId == null || rowId < minExistingRowId) {
        minExistingRowId = rowId;
      }
    }
  }
  final keptOlder = <Map<String, dynamic>>[
    for (final row in olderPage.messages)
      if (hermesTranscriptRowId(row) case final rowId?)
        if (!existingRowIds.contains(rowId) &&
            (minExistingRowId == null || rowId < minExistingRowId))
          row
        else
          ...const <Map<String, dynamic>>[]
      else
        row,
  ];
  final combined = <Map<String, dynamic>>[...keptOlder, ...existingRaw];
  return (
    raw: combined,
    keptOlder: keptOlder,
    hasOlder: olderPage.hasOlder,
    nextOffset: olderPage.nextOffset,
    nextCursor: olderPage.nextCursor,
    reset: false,
  );
}

/// Whether [page] is the page just asked for again: the gateway answered
/// with the cursor it was given and no row this window did not already hold.
/// Asking again would ask the same question forever.
bool hermesOlderPageStalled(
  HermesTranscriptPage page, {
  required String? askedCursor,
  required bool addedRows,
}) =>
    askedCursor != null &&
    !page.reset &&
    !addedRows &&
    page.nextCursor == askedCursor;

/// Reconciles a fresh tail page from a live refresh against [existingRaw]
/// (which may include already-loaded earlier pages), preserving earlier pages
/// and adjusting offset/cursor bookkeeping without wiping history.
({
  List<Map<String, dynamic>> raw,
  bool hasOlder,
  int? nextOffset,
  String? nextCursor,
  /// Whether the read starts past what [existingRaw] held: more rows arrived
  /// than a page holds while the chat was elsewhere, so the newest page and
  /// the loaded one touch no more, and the gap between them is a fresh read's
  /// to fill.
  bool gap,
})
mergeHermesTranscriptTailPage({
  required List<Map<String, dynamic>> existingRaw,
  required HermesTranscriptPage freshPage,
  required bool existingHasOlder,
  required int? existingNextOffset,
  required String? existingNextCursor,
  bool shortened = false,
}) {
  if (!freshPage.honoredLatest ||
      shortened ||
      freshPage.reset ||
      existingRaw.isEmpty) {
    return (
      raw: List<Map<String, dynamic>>.of(freshPage.messages),
      hasOlder: freshPage.hasOlder,
      nextOffset: freshPage.nextOffset,
      nextCursor: freshPage.nextCursor,
      gap: false,
    );
  }
  if (freshPage.messages.isEmpty) {
    return (
      raw: List<Map<String, dynamic>>.of(existingRaw),
      hasOlder: existingHasOlder,
      nextOffset: existingNextOffset,
      nextCursor: existingNextCursor,
      gap: false,
    );
  }
  // The whole read, the rows a page shown alone leaves out included: they
  // are what may meet the loaded window.
  final freshRows = [...freshPage.leading, ...freshPage.messages];
  int? tailMinRowId;
  for (final row in freshRows) {
    final rowId = hermesTranscriptRowId(row);
    if (rowId != null && (tailMinRowId == null || rowId < tailMinRowId)) {
      tailMinRowId = rowId;
    }
  }
  if (tailMinRowId == null) {
    return (
      raw: List<Map<String, dynamic>>.of(freshPage.messages),
      hasOlder: freshPage.hasOlder,
      nextOffset: freshPage.nextOffset,
      nextCursor: freshPage.nextCursor,
      gap: false,
    );
  }
  final hasOverlap = existingRaw.any((row) {
    final rowId = hermesTranscriptRowId(row);
    return rowId != null && rowId >= tailMinRowId!;
  });
  if (!hasOverlap) {
    return (
      raw: List<Map<String, dynamic>>.of(freshPage.messages),
      hasOlder: freshPage.hasOlder,
      nextOffset: freshPage.nextOffset,
      nextCursor: freshPage.nextCursor,
      gap: true,
    );
  }
  final keptEarlier = <Map<String, dynamic>>[
    for (final row in existingRaw)
      if ((hermesTranscriptRowId(row) ?? tailMinRowId) < tailMinRowId) row,
  ];
  var keptFresh = freshRows;
  if (keptEarlier.isEmpty) {
    // The window starts inside the read. Where that is among the rows the
    // page leaves out, they stay from there on.
    final heldFrom = hermesOldestRowId(existingRaw);
    final from = heldFrom == null
        ? -1
        : freshPage.leading.indexWhere(
            (row) => (hermesTranscriptRowId(row) ?? -1) >= heldFrom,
          );
    if (from < 0) {
      return (
        raw: List<Map<String, dynamic>>.of(freshPage.messages),
        hasOlder: freshPage.hasOlder,
        nextOffset: freshPage.nextOffset,
        nextCursor: freshPage.nextCursor,
        gap: false,
      );
    }
    keptFresh = freshRows.sublist(from);
  }
  final combined = <Map<String, dynamic>>[...keptEarlier, ...keptFresh];
  final isCursorPaged =
      freshPage.nextCursor != null || existingNextCursor != null;
  return (
    raw: combined,
    hasOlder: existingHasOlder,
    nextOffset: isCursorPaged || !existingHasOlder ? null : combined.length,
    nextCursor: isCursorPaged ? existingNextCursor : null,
    gap: false,
  );
}

@visibleForTesting
Future<List<Map<String, dynamic>>> loadHermesDesktopTranscriptPages(
  Future<List<Map<String, dynamic>>> Function(int offset, int limit) loadPage, {
  int maximum = 10000,
  int pageSize = kHermesDesktopTranscriptPageSize,
  int minimumPageSize = kHermesDesktopTranscriptMinimumPageSize,
  bool complete = false,
  List<Map<String, dynamic>> initialMessages = const [],
}) async {
  assert(pageSize > 0 && minimumPageSize > 0);
  final messages = <Map<String, dynamic>>[...initialMessages];
  var currentPageSize = pageSize;
  while (messages.length < maximum) {
    final limit = min(currentPageSize, maximum - messages.length);
    final List<Map<String, dynamic>> page;
    try {
      page = await loadPage(messages.length, limit);
    } on HermesResponseTooLargeException {
      if (limit <= minimumPageSize) rethrow;
      currentPageSize = max(minimumPageSize, limit ~/ 2);
      DebugLogger.warning(
        'transcript-page-too-large',
        scope: 'hermes/desktop',
        data: {
          'offset': messages.length,
          'limit': limit,
          'retryLimit': currentPageSize,
        },
      );
      continue;
    }
    messages.addAll(page.take(limit));
    if (page.length < limit) return messages;
  }
  // A [complete] read is for changing the history (an edit's cut, an undo,
  // a branch): a row past the bound could be the very turn it targets.
  if (complete && (await loadPage(messages.length, 1)).isNotEmpty) {
    throw StateError(
      'This Hermes chat is too long to change from here: it has more than '
      '$maximum messages.',
    );
  }
  return messages;
}

/// Each session's last usable transcript. Forgetting one ([remove],
/// [clear]) also fences the reads already out: what one that began before
/// read may hold turns since taken off, so it is never kept, nor preferred
/// to a later read ([markOf]).
final class _LastTranscripts
    extends MapBase<String, List<Map<String, dynamic>>> {
  final Map<String, List<Map<String, dynamic>>> _rows = {};
  final Map<String, int> _forgotten = {};
  var _cleared = 0;

  /// Unchanged for as long as nothing forgets [id]'s transcript.
  (int, int) markOf(String id) => (_cleared, _forgotten[id] ?? 0);

  @override
  List<Map<String, dynamic>>? operator [](Object? key) => _rows[key];

  @override
  void operator []=(String key, List<Map<String, dynamic>> value) =>
      _rows[key] = value;

  @override
  Iterable<String> get keys => _rows.keys;

  @override
  List<Map<String, dynamic>>? remove(Object? key) {
    if (key is String) _forgotten[key] = (_forgotten[key] ?? 0) + 1;
    return _rows.remove(key);
  }

  @override
  void clear() {
    _cleared++;
    _rows.clear();
  }
}

@visibleForTesting
List<Map<String, dynamic>> preferLastUsableHermesTranscript(
  List<Map<String, dynamic>> previous,
  List<Map<String, dynamic>> candidate,
) => candidate.length < previous.length ? previous : candidate;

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

@visibleForTesting
bool hermesTranscriptHasNewPrompt(Set<String> baseline, Set<String> current) =>
    current.difference(baseline).isNotEmpty;

/// Hermes Dashboard REST + Desktop Gateway implementation.
final class HermesDesktopApiService
    implements HermesSessionHistoryService, HermesSessionPrompts {
  HermesDesktopApiService({
    required this.config,
    Dio? dio,
    HermesDesktopRpcClient? rpc,
    OpenExternalUrlPort? openExternalUrl,
    BrowserAuthPort? browserAuth,
    HermesDashboardBridgeFactory? dashboardBridgeFactory,
    this.onCredentialsChanged,
    HermesDesktopTokensReader? readStoredTokens,
    HermesDesktopTokenGuard? guardTokens,
    HermesModelSwitchPrompt? confirmModelSwitch,
    @visibleForTesting
    this.gatewayStartRetryDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
    ],
    @visibleForTesting
    this.receiptRetryDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 3),
    ],
    @visibleForTesting
    this.pendingCompactionDeadline = const Duration(minutes: 15),
    @visibleForTesting
    this.nativeSignInTimeout = const Duration(minutes: 5),
    @visibleForTesting
    Future<HttpServer> Function()? bindLoopbackServer,
  }) : _openExternalUrl = openExternalUrl ?? const NullOpenExternalUrlPort(),
       _browserAuth = browserAuth ?? const NullBrowserAuthPort(),
       _bindLoopbackServer = bindLoopbackServer,
       _readStoredTokens = readStoredTokens,
       _guardTokens = guardTokens,
       _dashboardBridgeFactory = dashboardBridgeFactory,
       _confirmModelSwitch = confirmModelSwitch,
       _nativeTokens = config.desktopCredentials?.nativeTokens,
       _origin =
           HermesConfig.connectionOrigin(config.baseUrl) ??
           (throw const FormatException('Invalid Hermes Desktop URL.')),
       _root = _normalizeDesktopRoot(config.baseUrl),
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 20),
               receiveTimeout: const Duration(seconds: 60),
               followRedirects: false,
               receiveDataWhenStatusError: false,
             ),
           ),
       _rpc = rpc ?? HermesDesktopRpcClient() {
    configureHermesTransport(_dio, config);
    _administration = _HermesDesktopAdministration(this);
    _rpc.setDefaultParams({'profile': config.desktopProfile});
  }

  /// Opens OAuth sign-in pages.
  ///
  /// Hermes sign-in hands the user to their browser and waits for a loopback
  /// callback. Which is a host capability, so it arrives as a port: the
  /// sidecar has no browser and refuses, and the flow reports that it could
  /// not start rather than waiting for a callback nothing will send.
  final OpenExternalUrlPort _openExternalUrl;

  /// Runs native sign-in in the system browser's sheet, which returns to
  /// the app by itself; without one, [_openExternalUrl] opens the page.
  final BrowserAuthPort _browserAuth;

  /// Read before a renewal: other clients of the same gateway tokens (push,
  /// a settings probe) rotate them too, and a refresh token one of them
  /// spent ends the whole session at a provider that detects its reuse.
  final HermesDesktopTokensReader? _readStoredTokens;

  /// Shared by the clients of the same gateway connection: without it, two
  /// renewing at once (the live client and push, as the app resumes) would
  /// both send the refresh token storage holds.
  final HermesDesktopTokenGuard? _guardTokens;

  /// How long to wait before each new attempt to reach a gateway that said
  /// it is not ready (starting, restarting or draining).
  final List<Duration> gatewayStartRetryDelays;

  /// How long to wait before asking again for the receipt of a turn's own
  /// prompt, after a reconnect, when Hermes could not give it.
  final List<Duration> receiptRetryDelays;

  /// How long a compaction Hermes finishes in the background is waited for:
  /// past Hermes' own wait (about ten minutes) its end may never be seen (a
  /// socket down at the time, a runtime id that changed).
  final Duration pendingCompactionDeadline;

  /// How long native PKCE sign-in waits for the browser sheet or loopback
  /// callback before cancelling the flow instead of hanging indefinitely.
  final Duration nativeSignInTimeout;

  final Future<HttpServer> Function()? _bindLoopbackServer;

  /// Supplies the WebView-backed dashboard bridge, when the host has one.
  final HermesDashboardBridgeFactory? _dashboardBridgeFactory;

  final String _origin;
  final Uri _root;
  @override
  final HermesConfig config;
  final Dio _dio;
  final HermesDesktopRpcClient _rpc;
  late final _HermesDesktopAdministration _administration;
  HermesDashboardBridge? _dashboardBridge;

  /// Run now triggers not yet answered, by job: on a dashboard sign-in they
  /// can still wait in the request queue, where a Stop withdraws them. A
  /// job has several when Run now was chosen again, as from another card.
  final Map<String, Set<_QueuedJobTrigger>> _jobTriggers = {};
  final HermesDesktopCredentialsWriter? onCredentialsChanged;

  /// Asks the user about a model switch Hermes holds for confirmation;
  /// without one, a held switch is refused as before.
  final HermesModelSwitchPrompt? _confirmModelSwitch;
  HermesDesktopTokenSet? _nativeTokens;
  final SentValues _sentTokens = SentValues();
  bool _closed = false;
  final Map<String, HermesSessionBinding> _bindings = {};
  final Map<String, int> _bindingSocketGenerations = {};
  final Set<String> _freshSessionIds = {};
  final _LastTranscripts _lastTranscripts = _LastTranscripts();

  /// Chats whose next transcript may be shorter than the one shown.
  final Set<String> _shortenedTranscripts = {};
  final Map<String, String> _appliedSessionOptions = {};
  final _thinking = _HermesThinkingRequests();

  /// The model selection last applied to each session (stored id), which a
  /// chat returns to when the user keeps it over a held switch.
  final Map<String, ({String model, String? provider})> _appliedSessionModels =
      {};

  /// The `usage` of each session's last finished turn, by stored id.
  final Map<String, Map<String, dynamic>> _lastTurnUsage = {};
  final HermesTurnUsageMeter _turnUsage = HermesTurnUsageMeter();

  /// Stored ids an explicit compaction rewrote since their chat last read
  /// them: that read may hold fewer messages (a Bot Chat's history leaves
  /// compacted rows out) and still replaces what the chat shows.
  final Set<String> _compactedTranscripts = {};

  /// Compactions still running on the server, by stored session id (a
  /// reconnect can change the runtime id), until the session reports in or
  /// [pendingCompactionDeadline] passes.
  final Map<String, _PendingCompaction> _pendingCompactions = {};

  /// Connection targets (operation/target card ids) the user approved on
  /// this device, whose authorization link this device then opens.
  final Set<String> _approvedConnectionTargets = {};

  /// Sessions owned by another profile (Bot Mode chats), keyed by stored id.
  /// Absent means the connection's configured profile owns the session.
  final Map<String, String> _sessionProfiles = {};

  /// What a session authority fences each session's edits and controls
  /// with (canonical wire only), by session id.
  final Map<String, _HermesCanonicalSession> _canonicalSessions = {};

  /// Canonical `session.create` request ids whose answer was lost, by the
  /// create's parameters: a retry of the same create names the same id, so
  /// Hermes answers it with the session the first attempt made.
  final Map<String, String> _canonicalCreateIds = {};

  /// Canonical `session.mutate` requests whose answer was lost, by session,
  /// operation and payload: a retry of the same edit is sent as it was.
  final Map<String, Map<String, Object?>> _canonicalMutations = {};
  final HermesDesktopEventBuffer _eventBuffer = HermesDesktopEventBuffer();
  final _turnStates = StreamController<HermesDesktopTurnState>.broadcast();
  final _sessionTurnStateChanges = StreamController<String>.broadcast();
  final Map<String, HermesDesktopTurnState> _sessionTurnStates = {};
  final _runs = _SessionRuns();
  final _transcriptChanges = StreamController<String>.broadcast();
  final _unheardEnds = <String>{};

  /// The agent's task list per chat (stored id), and which chat's changed.
  final Map<String, HermesTodoState> _todoStates = {};
  final _todoChanges = StreamController<String>.broadcast();

  /// The working directory each chat (stored id) runs its tools in, and
  /// which chat's changed.
  final Map<String, String> _workingDirectories = {};
  final _workingDirectoryChanges = StreamController<String>.broadcast();

  /// The title Hermes last gave each session (stored id), and which
  /// session's changed.
  final LinkedHashMap<String, String> _sessionTitles = LinkedHashMap();
  final _sessionTitleChanges =
      StreamController<({String sessionId, String title})>.broadcast();

  /// Chats whose subagents or background processes may have changed.
  final _backgroundWorkHints = StreamController<String>.broadcast();

  /// Side questions and background runs asked from each chat, by stored id
  /// (`hermes_desktop_chat_commands.dart`).
  final _sideTasks = <String, List<HermesSideTask>>{};

  /// Side task answers that came before their task's id, by task id.
  final _earlySideAnswers = <String, String>{};

  /// Side tasks asked of each chat and not yet answered with an id, by
  /// stored id: each holds a place among the chat's running ones.
  final _sideTasksAsked = <String, int>{};
  final _sideTaskChanges = StreamController<String>.broadcast();

  /// Each session's queue as its gateway last listed it, by runtime id
  /// (`hermes_desktop_queue.dart`), and which chats' changed.
  final _queues = _HermesQueueListings();

  /// Chats whose queue was asked for, newest last: told to read it again
  /// when a socket comes or goes.
  final LinkedHashSet<String> _queueReads = LinkedHashSet<String>();

  /// The socket that opened last, until it goes.
  int? _queueReadySocket;
  final _queueChanges = StreamController<String>.broadcast();
  StreamSubscription<void>? _queueDisconnects;
  final _desktopContractChanges = StreamController<int>.broadcast();

  Map<String, dynamic>? _status;
  Future<void>? _connecting;
  Future<HermesDesktopTokenSet?>? _refreshing;

  /// Refresh tokens this client sent in a renewal Hermes answered, since
  /// storage last moved on. They are spent: storage still holds one when
  /// saving the rotation that replaced it failed, and sending it again would
  /// end the session.
  final Set<String> _spentRefreshTokens = {};
  Future<void>? _foregroundReconciliation;

  /// The token renewal the last return to the foreground started.
  @visibleForTesting
  Future<void>? resumeRenewal;
  StreamSubscription<HermesDesktopEvent>? _stateSubscription;
  bool _authoritativeRunning = true;
  bool _supportsMcpRpcLifecycle = true;
  bool _reconciliationStale = false;
  AppLifecyclePort? _lifecycle;
  StreamSubscription<AppLifecyclePhase>? _lifecycleSubscription;
  int _desktopContract = 0;

  /// The socket whose gateway [_desktopContract] describes.
  int? _desktopContractSocket;

  /// The socket on which [_learnDesktopUploadContract] got its answer.
  int? _uploadContractProbedSocket;

  /// The `file.attach` question still waiting for its answer, and the
  /// socket it was asked on.
  ({int socket, Future<void> answer})? _uploadContractQuestion;

  /// Whether anything has asked if the gateway takes uploads; from then on
  /// each new socket's gateway is asked too.
  bool _uploadContractAsked = false;

  /// The contract [desktopContracts] last gave its listeners.
  int _publishedDesktopContract = 0;

  /// Starts reconciling the desktop transport across foreground changes.
  ///
  /// Takes the lifecycle from the host rather than `WidgetsBinding`: this
  /// runtime is meant to run in the sidecar too, where there is no widget
  /// tree to observe. A host with no lifecycle notion never emits, and the
  /// reconciliation simply never becomes necessary.
  void startLifecycleObservation(AppLifecyclePort lifecycle) {
    if (_closed || _lifecycleSubscription != null) return;
    _lifecycle = lifecycle;
    _lifecycleSubscription = lifecycle.changes.listen(
      _runtimeDidChangeAppLifecycleState,
    );
  }

  Stream<HermesDesktopTurnState> get turnStates => _turnStates.stream;
  Stream<HermesDesktopTurnState> turnStatesFor(String storedId) =>
      Stream<HermesDesktopTurnState>.multi((controller) {
        final subscription = _sessionTurnStateChanges.stream.listen(
          (changedId) {
            final binding = _bindings[storedId];
            if (changedId == storedId ||
                changedId == binding?.storedId ||
                changedId == binding?.runtimeId) {
              controller.add(turnStateFor(storedId));
            }
          },
          onError: controller.addError,
          onDone: controller.close,
        );
        controller
          ..add(turnStateFor(storedId))
          ..onCancel = subscription.cancel;
      });

  @override
  HermesDesktopTurnState turnStateFor(String storedId) {
    if (!_authoritativeRunning) {
      return HermesDesktopTurnState.unsupportedGateway;
    }
    final binding = _bindings[storedId];
    return _sessionTurnStates[storedId] ??
        _sessionTurnStates[binding?.storedId] ??
        _sessionTurnStates[binding?.runtimeId] ??
        HermesDesktopTurnState.idle;
  }

  @override
  Stream<String> get transcriptChanges => _transcriptChanges.stream;

  /// Asks the open chat of [storedId] to read its transcript again.
  void refreshTranscript(String storedId) => _emitTranscriptChange(storedId);

  /// [refreshTranscript] after a change that shortened it (an undo the chat did
  /// not see): the read is taken as it is, not refused as an incomplete one.
  void refreshShortenedTranscript(String storedId) {
    _lastTranscripts.remove(storedId);
    _shortenedTranscripts.add(storedId);
    _emitTranscriptChange(storedId);
  }

  /// Whether [storedId]'s next transcript may be shorter than the one shown
  /// ([refreshShortenedTranscript]); asking consumes it.
  bool takeShortenedTranscript(String storedId) =>
      _shortenedTranscripts.remove(storedId);

  /// The agent's task list for the chat [storedId], then every change to it
  /// (`todo.updated`, the todo tool's results, a resume's `todo_state`).
  Stream<HermesTodoState?> todoStatesFor(String storedId) =>
      _todoStatesFor(storedId);

  /// The agent's task list for the chat [storedId], when one was reported.
  HermesTodoState? todoStateFor(String storedId) => _todoStateFor(storedId);

  /// The working directory the chat [storedId] runs its tools in, then
  /// every change to it. Null until Hermes has reported one: a session's
  /// info gives it when the chat is opened or created.
  Stream<String?> workingDirectoriesFor(String storedId) =>
      _workingDirectoriesFor(storedId);

  /// Each new title Hermes gives a session (by stored id): its own title
  /// as it names the chat (Hermes titles a chat from its first prompt, then
  /// better), and a rename.
  Stream<({String sessionId, String title})> get sessionTitleChanges =>
      _sessionTitleChanges.stream;
  Stream<int> get desktopContractChanges => _desktopContractChanges.stream;
  Stream<int> desktopContracts() => Stream<int>.multi((controller) {
    final subscription = _desktopContractChanges.stream.listen(
      controller.add,
      onError: controller.addError,
      onDone: controller.close,
    );
    controller
      ..add(_publishedDesktopContract)
      ..onCancel = subscription.cancel;
  });

  /// The contract of the gateway on the current socket; 0 until it is known.
  int get desktopContract => _currentDesktopContract;
  bool get supportsAuthoritativeRunning => _authoritativeRunning;
  bool get supportsMcpCredentialUpdate => _supportsMcpRpcLifecycle;
  HermesDesktopRpcClient get rpc => _rpc;
  static Uri _normalizeDesktopRoot(String value) {
    final endpoint = HermesConfig.connectionEndpoint(value);
    if (endpoint == null) {
      throw const FormatException('Invalid Hermes Desktop URL.');
    }
    return Uri.parse(endpoint);
  }

  Uri _uri(String path, [Map<String, dynamic>? query]) {
    final prefix = _root.path == '/' ? '' : _root.path;
    return _root.replace(
      path: '$prefix$path'.replaceAll(RegExp(r'//+'), '/'),
      queryParameters: query?.map(
        (key, value) => MapEntry(key, value.toString()),
      ),
    );
  }

  bool _isProfileScopedRestPath(String path) =>
      path.startsWith('/api/sessions') ||
      path.startsWith('/api/config') ||
      path.startsWith('/api/model/') ||
      path.startsWith('/api/cron') ||
      path.startsWith('/api/mcp') ||
      path.startsWith('/api/audio');

  @override
  Future<bool> health() => _authHealth();
  Future<Map<String, dynamic>> statusProbe({bool refresh = false}) =>
      _authStatusProbe(refresh: refresh);
  Future<List<String>> listProfiles() => _authListProfiles();

  /// Signs in to the gateway in the browser and saves the tokens. Null when
  /// the user closed the browser.
  Future<HermesDesktopTokenSet?> signInNative({String? provider}) =>
      _authSignInNative(provider: provider);

  @override
  Future<String> createSession({String? title, CancelToken? cancelToken}) =>
      _runtimeCreateSession(title: title, cancelToken: cancelToken);
  @override
  Future<String> createDesktopSession({
    String? title,
    HermesDesktopSessionOptions options = const HermesDesktopSessionOptions(),
    CancelToken? cancelToken,
    List<Map<String, String>> history = const [],
  }) async => _runtimeCreateDesktopSession(
    title: title,
    options: options,
    cancelToken: cancelToken,
    history: await _sendableHistory(history),
  );
  @override
  Future<bool> takesSessionHistory() => _askTakesHistory();
  @override
  Future<List<Map<String, dynamic>>> listSessions({
    bool excludeScheduledRuns = false,
  }) => _runtimeListSessions(excludeScheduledRuns: excludeScheduledRuns);
  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) => _runtimeGetSessionMessages(id, cancelToken: cancelToken);
  /// A page of session [id]'s transcript, newest first from [offset] or
  /// [cursor]. [before] is the row id of the oldest row the caller holds,
  /// which an older page read by [offset] must meet
  /// ([readHermesRowsBefore]); the read fails rather than return a page it
  /// cannot join.
  Future<HermesTranscriptPage> getSessionMessagesPage(
    String id, {
    int offset = 0,
    String? cursor,
    int? before,
    int limit = kHermesDesktopTranscriptTailPageSize,
    CancelToken? cancelToken,
  }) => _runtimeGetSessionMessagesPage(
    id,
    offset: offset,
    cursor: cursor,
    before: before,
    limit: limit,
    cancelToken: cancelToken,
  );
  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(String id) =>
      _runtimeGetSessionMessages(id, current: true);
  @override
  Future<List<HermesPendingDesktopDecision>> pendingDecisionsForSession(
    String storedId,
  ) => _runtimePendingDecisionsForSession(storedId);
  @override
  Future<void> renameSession(String id, String title) =>
      _runtimeRenameSession(id, title);
  @override
  Future<void> setSessionFlags(
    String id, {
    bool? pinned,
    bool? archived,
    bool? hidden,
    bool? unread,
  }) => _runtimeSetSessionFlags(
    id,
    pinned: pinned,
    archived: archived,
    hidden: hidden,
    unread: unread,
  );
  @override
  Future<List<Map<String, dynamic>>?> listArchivedSessions() =>
      _runtimeListArchivedSessions();
  @override
  Future<Map<String, dynamic>?> getSession(String id) => _runtimeGetSession(id);
  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) =>
      _runtimeDeleteSession(id, cancelToken: cancelToken);
  bool sessionIdsReferToSameBinding(String left, String right) =>
      _runtimeSessionIdsReferToSameBinding(left, right);
  @override
  Future<String> forkSession(String id) => _runtimeForkSession(id);

  /// Branches session [id] from a message: the legacy wire keeps its first
  /// [count] user and assistant rows with text, a session authority the
  /// rows through [throughRowId]. Returns the branch's stored id.
  Future<String> branchSession(String id, {int? count, int? throughRowId}) =>
      _runtimeForkSession(id, count: count, throughRowId: throughRowId);

  /// Drops session [id]'s last user turn and everything after it, on the
  /// server. False when there was no turn to drop.
  ///
  /// [rowId] is that turn's row as the caller read it: a session authority
  /// rewinds to exactly that row. The legacy wire drops whatever turn is
  /// last, and refuses while a turn runs.
  Future<bool> undoLastTurn(String id, {int? rowId}) =>
      _runtimeUndoLastTurn(id, rowId: rowId);

  /// Session [id]'s context window, token totals and plan allowances.
  Future<HermesContextReport> contextReport(String id) => _contextReport(id);

  /// Summarizes session [id]'s older messages on the server, optionally
  /// keeping [focus] in view.
  Future<HermesCompactResult> compactSession(String id, {String? focus}) =>
      _compactSession(id, focus: focus);

  /// Whether a compaction of [storedId] is still running on the server.
  bool compactionPending(String storedId) => _pendingCompactions.containsKey(
    _bindings[storedId]?.storedId ?? storedId,
  );

  /// Whether a compaction rewrote session [id]'s transcript since the chat
  /// last took it; true once, so that read may replace a longer one.
  bool takeCompactedTranscript(String id) => _compactedTranscripts.remove(id);

  /// Lets a window plan keep going on credits past its limit. False when
  /// Hermes could not turn it on.
  Future<bool> keepGoingOnCredits() => _keepGoingOnCredits();

  /// The text the gateway's speech-to-text heard in [audio]; empty when it
  /// heard none.
  Future<String> transcribeAudio(Uint8List audio, {required String mimeType}) =>
      _audioTranscribe(audio, mimeType: mimeType);

  /// [text] spoken by the gateway's text-to-speech.
  Future<({Uint8List bytes, String mimeType})> speak(String text) =>
      _audioSpeak(text);

  /// Whether this profile's voice calls run through GPT-Live.
  Future<HermesVoiceLiveStatus> voiceLiveStatus() => _voiceLiveStatus();

  /// Opens a GPT-Live call for the WebRTC offer [sdp], sent as it is.
  Future<HermesVoiceLiveSession> createVoiceLiveSession({
    required String sdp,
    List<Map<String, Object?>> history = const [],
  }) => _createVoiceLiveSession(sdp: sdp, history: history);

  /// Bot Mode roster; empty when the gateway does not support Bot Mode.
  Future<List<HermesBot>> listBots() => _listBots();

  /// A bot's avatar as a data URL, or null when it has none.
  Future<String?> botAvatar(String profile) => _botAvatar(profile);

  /// A name for this connection suggested by the gateway: the selected
  /// profile's Bot Mode title, or the profile name.
  Future<String?> suggestedDisplayName() => _suggestedDisplayName();

  /// Opens (creating when needed) a bot's canonical chat and returns its
  /// stored session id. Later calls for that session stay scoped to the bot.
  Future<String> openBotChat(HermesBot bot) => _openBotChat(bot);

  Future<List<HermesDesktopModelOption>> configuredModels() =>
      _administration.configuredModels();

  @override
  Future<List<Map<String, dynamic>>> listSkills() =>
      _administration.listSkills();
  Future<List<Map<String, dynamic>>> listCommands() =>
      _administration.listCommands();

  Future<Map<String, dynamic>> reloadSkills() => _administration.reloadSkills();

  @override
  Future<List<Map<String, dynamic>>> listToolsets() =>
      _administration.listToolsets();

  Future<void> configureTools(List<String> names, {required bool enabled}) =>
      _administration.configureTools(names, enabled: enabled);

  Future<List<HermesMcpServer>> mcpServers() => _administration.mcpServers();

  Future<List<HermesMcpCatalogEntry>?> mcpCatalog() =>
      _administration.mcpCatalog();

  Future<void> addMcpServer({
    required String name,
    String? url,
    String? command,
    List<String> arguments = const [],
    String? bearerToken,
    HermesMcpToolFilter? toolFilter,
  }) => _administration.addMcpServer(
    name: name,
    url: url,
    command: command,
    arguments: arguments,
    bearerToken: bearerToken,
    toolFilter: toolFilter,
  );

  Future<bool> addMcpCatalogEntry(
    HermesMcpCatalogEntry entry, {
    Map<String, String> credentials = const {},
  }) => _administration.addMcpCatalogEntry(entry, credentials: credentials);

  Future<HermesMcpTestResult> testMcpServer(String name) =>
      _administration.testMcpServer(name);

  Future<void> setMcpApiKey(String name, String value) =>
      _administration.setMcpApiKey(name, value);

  Future<void> removeMcpServer(String name) =>
      _administration.removeMcpServer(name);

  Future<bool> authenticateMcpServer(String name) =>
      _administration.authenticateMcpServer(name);

  Future<void> setMcpServerEnabled(String name, bool enabled) =>
      _administration.setMcpServerEnabled(name, enabled);

  Future<void> reloadMcp({String? runtimeId}) =>
      _administration.reloadMcp(runtimeId: runtimeId);

  @override
  Future<Map<String, dynamic>> getCapabilities() =>
      _administration.capabilities();

  @override
  Future<Map<String, dynamic>> healthDetailed() => _authDetailedStatus();

  @override
  Future<List<Map<String, dynamic>>> listJobs({bool live = false}) =>
      _administration.listJobs(live: live);

  @override
  Future<Map<String, dynamic>> createJob({
    required String name,
    required String prompt,
    required String schedule,
    String deliver = kHermesLocalDeliveryTarget,
    HermesJobCatchUp catchUp = HermesJobCatchUp.hermesDefault,
  }) => _administration.createJob(
    name: name,
    prompt: prompt,
    schedule: schedule,
    deliver: deliver,
    catchUp: catchUp,
  );

  @override
  Future<void> updateJob(
    String id, {
    String? name,
    String? prompt,
    String? schedule,
    bool? enabled,
    String? deliver,
    HermesJobCatchUp? catchUp,
  }) => _administration.updateJob(
    id,
    name: name,
    prompt: prompt,
    schedule: schedule,
    enabled: enabled,
    deliver: deliver,
    catchUp: catchUp,
  );

  /// [method] [path] against the dashboard with its authentication, answering
  /// any status rather than throwing on one ([_rawRequest]).
  Future<HermesDashboardResponse> dashboardRequest(
    String method,
    String path, {
    Object? body,
    Map<String, dynamic>? query,
    bool Function()? beforeSend,
  }) => _rawRequest(
    method,
    path,
    body: body,
    query: query,
    beforeSend: beforeSend,
  );

  /// Stops the job's running run (`POST /api/cron/jobs/{id}/cancel`).
  /// Throws [HermesJobStopUnsupportedException] on Hermes before 0.22.6.
  Future<HermesJobStopResult> stopJobRun(String id) =>
      _administration.cancelJobRun(id);

  /// Where a job can deliver (`GET /api/cron/delivery-targets`).
  Future<List<Map<String, dynamic>>> listJobDeliveryTargets() =>
      _administration.listJobDeliveryTargets();

  /// Group Chats hosted by this gateway (`groups.list`); empty without rooms.
  Future<List<HermesRoom>> listRooms({bool includeDisbanded = false}) =>
      _administration.listRooms(includeDisbanded: includeDisbanded);

  /// What this gateway can do with Group Chats (`groups.capabilities`).
  Future<HermesRoomCapabilities> roomCapabilities() => _roomCapabilities();

  /// A room's roster, settings and live work (`groups.state`).
  Future<HermesRoomState> roomState(String roomId) => _roomState(roomId);

  /// A room's log after [sinceSeq] (0: its newest events), every page.
  Future<List<HermesRoomEvent>> roomEventsSince(
    String roomId, {
    required int sinceSeq,
    int? latestSeq,
  }) => _roomEventsSince(roomId, sinceSeq: sinceSeq, latestSeq: latestSeq);

  /// Seats [members] in a new room named [name].
  Future<HermesRoom> createRoom({
    required String name,
    required List<HermesRoomMember> members,
  }) => _createRoom(name: name, members: members);

  /// Posts [send] to the room; sending the same [HermesRoomSend] again
  /// never posts it twice.
  Future<void> sendRoomMessage(String roomId, HermesRoomSend send) =>
      _sendRoomMessage(roomId, send);

  Future<void> renameRoom(String roomId, String name) =>
      _renameRoom(roomId, name);

  /// Saves the room's purpose, notes and who answers.
  Future<HermesRoomContext?> setRoomContext(
    String roomId,
    HermesRoomContext context,
  ) => _setRoomContext(roomId, context);

  /// Stops the room's work and ends it for good.
  Future<void> disbandRoom(String roomId) => _disbandRoom(roomId);

  /// Stops the room's queued and running work; how many tasks it stopped.
  /// Repeating [cancelId] repeats the same stop.
  Future<int> stopRoom(String roomId, {required String cancelId}) =>
      _stopRoom(roomId, cancelId);

  /// Gives a discussion paused at its limit one more round.
  Future<void> continueRoomDiscussion(
    String roomId,
    String discussionEventId,
  ) => _continueRoomDiscussion(roomId, discussionEventId);

  /// Answers [action]: an approval with [choice] (`once` or `deny`), or
  /// a retry.
  Future<void> answerRoomAction(
    String roomId,
    HermesRoomPendingAction action, {
    String? choice,
  }) => _answerRoomAction(roomId, action, choice: choice);

  @override
  Future<void> deleteJob(String id) =>
      _administration.mutateJob(id, "DELETE", "");
  @override
  Future<void> pauseJob(String id) =>
      _administration.mutateJob(id, "POST", "/pause");
  @override
  Future<void> resumeJob(String id) =>
      _administration.mutateJob(id, "POST", "/resume");
  /// Throws [HermesDashboardRequestWithdrawn] when a Stop withdrew it
  /// before it reached Hermes: the job did not run.
  @override
  Future<void> runJob(String id) => _administration.runJob(id);

  Future<List<Map<String, dynamic>>> listJobRuns(String id) =>
      _administration.listJobRuns(id);

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) => _runtimeStreamDesktopResponse(
    input,
    sessionId: sessionId,
    options: options,
    cancelToken: cancelToken,
    voiceContext: voiceContext,
    truncateBeforeRowId: truncateBeforeRowId,
    truncateSeenThroughRowId: truncateSeenThroughRowId,
  );
  @override
  Future<void> interrupt(String storedId) => _runtimeInterrupt(storedId);
  Future<bool> steer(String storedId, String text) =>
      _runtimeSteer(storedId, text);

  /// Redirects [storedId]'s running turn to [text], keeping the work done
  /// so far. False when no turn took it: it was sent as the next message.
  /// Throws [HermesSteerUncertain] as [steer] does.
  Future<bool> redirect(String storedId, String text) =>
      _runtimeSteer(storedId, text, redirect: true);
  Future<void> queue(String storedId, String text) =>
      _runtimeQueue(storedId, text);
  @override
  Future<void> resolveApproval(
    String runId, {
    required String approvalId,
    required bool approved,
  }) => _runtimeResolveApproval(
    runId,
    approvalId: approvalId,
    approved: approved,
  );
  Future<void> resolveApprovalChoice(
    String runtimeId, {
    String? storedSessionId,
    required String approvalId,
    required String choice,
    bool Function()? stillValid,
  }) => _answerSentLast(_runtimeResolveApprovalChoice(
    runtimeId,
    storedSessionId: storedSessionId,
    approvalId: approvalId,
    choice: choice,
    stillValid: stillValid,
  ));
  Future<void> respondToDecision({
    required String runtimeId,
    String? storedSessionId,
    required String requestId,
    required HermesDecisionKind kind,
    required String value,
    String? mcpServer,
    String? mcpAction,
    bool Function()? stillValid,
  }) => _answerSentLast(_runtimeRespondToDecision(
    runtimeId: runtimeId,
    storedSessionId: storedSessionId,
    requestId: requestId,
    kind: kind,
    value: value,
    mcpServer: mcpServer,
    mcpAction: mcpAction,
    stillValid: stillValid,
  ));

  /// Answers a whole clarify form [requestId] at once: [answers] holds the
  /// questions still open, by id, with null for a skipped one.
  Future<void> respondToClarifyForm({
    required String runtimeId,
    String? storedSessionId,
    required String requestId,
    required Map<String, String?> answers,
    bool Function()? stillValid,
  }) => _answerSentLast(_runtimeRespondToClarifyForm(
    runtimeId: runtimeId,
    storedSessionId: storedSessionId,
    requestId: requestId,
    answers: answers,
    stillValid: stillValid,
  ));
  @override
  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_lifecycleSubscription?.cancel());
    _dio.close(force: true);
    unawaited(_dashboardBridge?.close());
    unawaited(_stateSubscription?.cancel());
    unawaited(_rpc.close());
    unawaited(_turnStates.close());
    unawaited(_sessionTurnStateChanges.close());
    unawaited(_transcriptChanges.close());
    unawaited(_todoChanges.close());
    unawaited(_thinking.changes.close());
    unawaited(_workingDirectoryChanges.close());
    unawaited(_sessionTitleChanges.close());
    unawaited(_backgroundWorkHints.close());
    unawaited(_sideTaskChanges.close());
    unawaited(_queueDisconnects?.cancel());
    _queues.close(_queueChanges);
    unawaited(_desktopContractChanges.close());
    _eventBuffer.clear();
    _bindings.clear();
    _bindingSocketGenerations.clear();
    _freshSessionIds.clear();
    _lastTranscripts.clear();
    _appliedSessionOptions.clear();
    _appliedSessionModels.clear();
    _lastTurnUsage.clear();
    _turnUsage.clear();
    _compactedTranscripts.clear();
    for (final watch in _pendingCompactions.values) {
      unawaited(watch.cancel());
    }
    _pendingCompactions.clear();
    _sessionTurnStates.clear();
    _canonicalSessions.clear();
    _canonicalCreateIds.clear();
    _canonicalMutations.clear();
  }

  void _emitTurnState(HermesDesktopTurnState state) {
    if (!_closed) _turnStates.add(state);
  }

  void _emitSessionTurnState(String id) {
    if (!_closed) _sessionTurnStateChanges.add(id);
  }

  void _emitTranscriptChange(String id) {
    if (!_closed) _transcriptChanges.add(id);
  }

  void _emitDesktopContract(int value) {
    if (!_closed) _desktopContractChanges.add(value);
  }
}
