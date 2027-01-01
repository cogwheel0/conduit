import 'package:conduit_core/network/network_address.dart';
import 'package:meta/meta.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:http_parser/http_parser.dart';
import 'package:uuid/uuid.dart';
import 'package:collection/collection.dart' show DeepCollectionEquality;

import 'package:conduit_core/admin/openwebui_admin_groups.dart';
import 'package:conduit_core/admin/openwebui_admin_users.dart';
import 'package:conduit_core/features/integrations/personal_connection_edits.dart';
import 'package:conduit_core/features/integrations/personal_connection_settings.dart';

import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show AnswerErrorCode, AnswerFailure, answerServerWords;
import 'package:conduit_core/services/openwebui_answer_error.dart';
import 'package:conduit_core/utils/sensitive_value_utils.dart';
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/features/tether/tether_relay_failure.dart'
    show tetherRelayFailureOf;
import 'package:conduit_core/services/moa_completion.dart';
import 'package:conduit_core/services/openwebui_stream_parser.dart';

import 'package:conduit_core/network/io/public_health_probe.dart';
import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart'
    show browserSignInProviderPattern;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/folder_overview.dart';
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/models/knowledge_base.dart';
import 'package:conduit_core/models/knowledge_base_file.dart';
import 'package:conduit_core/models/answer_unreadable.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/model_controls.dart';
import 'package:conduit_core/database/mappers/device_text.dart'
    show withoutDeviceOwn;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show tailscaleRefusalIn;
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart'
    show TailscaleRouter;
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';
import 'package:conduit_core/models/oauth_login_probe.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_compaction.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/prompt.dart';
import 'package:conduit_core/models/server_about_info.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_memory.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/user.dart';

import 'package:conduit_core/features/artifacts/artifact_page.dart'
    show kArtifactPageMaxLength;
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifact.dart';
import 'package:conduit_core/features/automations/models/automation.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/notifications/models/notification_target.dart';
import 'package:conduit_core/features/mcp_apps/openwebui_mcp_app.dart';

import 'package:conduit_core/network/conduit_user_agent.dart';
import 'package:conduit_core/network/password_before_https.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';
import 'package:conduit_core/network/unanswered.dart';
import 'package:conduit_core/network/upload_timeout.dart';
export 'package:conduit_core/network/password_before_https.dart'
    show PasswordNeedsHttps, PasswordNotSent;
export 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show isCredentialSafeRedirectTarget, nextSameOriginRedirectRequest;

import 'package:conduit_core/features/tools/tool_sign_in.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/features/workspace/models/workspace_knowledge.dart';
import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit_core/features/push/services/openwebui_push_backend.dart'
    show kConduitPushFunctionId;
import 'package:conduit_core/features/workspace/services/workspace_model_avatar_source.dart';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/openwebui_session_check.dart';
import 'package:conduit_core/auth/openwebui_account_security.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/auth/openwebui_user_variables.dart';

import 'package:conduit_core/error/api_error_interceptor.dart';

import 'package:conduit_core/sync/sync_api_client.dart'
    show
        ChatFolderGoneException,
        SyncRejectedException,
        SyncTerminalException,
        saysChatIsGone;
// Tool-call details are parsed in the UI layer to render collapsible blocks
import 'package:conduit_core/services/connectivity_service.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_markdown/conduit_markdown.dart';

import 'package:conduit_core/utils/openwebui_message_payload.dart';
import 'package:conduit_core/utils/json_normalization.dart';
import 'package:conduit_core/utils/noted_body.dart';
import 'package:conduit_core/utils/server_version_compat.dart';

import 'package:conduit_core/utils/message_tree_utils.dart' as message_tree;
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/sync/sends_ahead.dart' show SendsAhead;

import 'package:conduit_core/services/server_said.dart';
import 'package:conduit_core/services/settings_service.dart';

import 'package:conduit_core/services/worker_manager.dart';

import 'package:conduit_core/services/server_tls_http_client_factory.dart';
import 'package:conduit_core/auth/sign_in_failure.dart' show isOpenWebUiError;
import 'package:conduit_core/services/direct_replay_output.dart'
    show savedOnDirectConnection;
import 'package:conduit_core/utils/steady_stopwatch.dart';

/// Re-exported so the health prober's move into `conduit_core` is invisible
/// to callers: these six names were public here before the extraction.
export 'package:conduit_core/network/io/public_health_probe.dart'
    show
        PublicHealthAddressResolver,
        PublicHealthSocketConnector,
        PublicHealthSocketUpgrader,
        isPublicHealthRedirectAddress,
        isPublicHealthRedirectAddressWithNat64DiscoveryForTest,
        requestUsesServerConnectivityOrigin;
part 'api_service_admin_users.dart';
part 'api_service_admin_groups.dart';
part 'api_service_admin_settings.dart';
part 'api_service_artifacts.dart';
part 'api_service_auth.dart';
part 'api_service_automations.dart';
part 'api_service_base.dart';
part 'api_service_proxy_answers.dart';
part 'api_service_calendar.dart';
part 'api_service_channels.dart';
part 'api_service_chat_completions.dart';
part 'api_service_chat_data_controls.dart';
part 'api_service_chat_lists.dart';
part 'api_service_chats.dart';
part 'api_service_chats_raw.dart';
part 'api_service_code_execution.dart';
part 'api_service_evaluations.dart';
part 'api_service_files.dart';
part 'api_service_folders_tags.dart';
part 'api_service_gone.dart';
part 'api_service_health.dart';
part 'api_service_json.dart';
part 'api_service_knowledge_bases.dart';
part 'api_service_media_retrieval.dart';
part 'api_service_models.dart';
part 'api_service_notes.dart';
part 'api_service_notification_targets.dart';
part 'api_service_prompts_skills.dart';
part 'api_service_refusals.dart';
part 'api_service_resource_grants.dart';
part 'api_service_tools_functions.dart';
part 'api_service_user_settings.dart';
part 'api_service_workspace_knowledge.dart';

const bool _traceApiLogs = false;
const int _conversationWorkerByteThreshold = 50 * 1024;
const int _conversationSummaryWorkerItemThreshold = 24;

CancelToken _linkedPublicHealthCancelToken(CancelToken parent) {
  final child = CancelToken();
  if (parent.isCancelled) {
    child.cancel(parent.cancelError);
    return child;
  }
  unawaited(
    parent.whenCancel.then<void>((_) {
      if (!child.isCancelled) child.cancel(parent.cancelError);
    }),
  );
  return child;
}

final class FileContentTooLargeException implements Exception {
  const FileContentTooLargeException();

  @override
  String toString() => 'File content exceeds the configured byte limit.';
}

/// Forwards caller cancellation without giving request-local guards ownership
/// of a token that may be shared with other file lookups.
final class _FileContentCancellationLink {
  _FileContentCancellationLink(CancelToken? caller) {
    if (caller == null) return;
    final cancellation = caller.cancelError;
    if (cancellation != null) {
      requestToken.cancel(cancellation.error);
      return;
    }

    // CancelToken exposes a Future rather than a removable listener. Keep only
    // a weak link in that future so a completed request and its transport are
    // collectible even when a long-lived shared caller token is never cancelled.
    final weakLink = WeakReference<_FileContentCancellationLink>(this);
    unawaited(
      caller.whenCancel.then<void>(
        (error) => weakLink.target?._forward(error),
        onError: (Object _, StackTrace _) {},
      ),
    );
  }

  final CancelToken requestToken = CancelToken();
  bool _attached = true;

  void _forward(DioException error) {
    if (_attached && !requestToken.isCancelled) {
      requestToken.cancel(error.error);
    }
  }

  void detach() => _attached = false;
}

Future<bool> _moveFileContentStreamOrCancel(
  StreamIterator<List<int>> iterator,
  CancelToken? cancelToken,
) {
  final cancellation = cancelToken?.cancelError;
  if (cancellation != null) return Future<bool>.error(cancellation);
  final move = iterator.moveNext();
  if (cancelToken == null) return move;
  // Future.any observes the losing stream move as well as the cancellation
  // branch, so a source that reports a late error after cancellation cannot
  // escape through the zone.
  return Future.any<bool>(<Future<bool>>[
    move,
    cancelToken.whenCancel.then<bool>((error) => throw error),
  ]);
}

void _cancelFileContentStreamIterator(StreamIterator<List<int>> iterator) {
  try {
    unawaited(
      iterator.cancel().then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {},
      ),
    );
  } catch (_) {
    // The request token already revoked transport ownership. Source teardown
    // is best effort and must not delay Stop or replace the primary error.
  }
}

void _traceApi(String message) {
  if (!_traceApiLogs) {
    return;
  }
  DebugLogger.log(message, scope: 'api/trace');
}

@visibleForTesting
bool isTlsHandshakeFailureForTest(DioException error) {
  final rawError = error.error;
  if (rawError is HandshakeException || rawError is TlsException) {
    return true;
  }

  final message = (rawError?.toString() ?? error.message ?? '').toLowerCase();
  return message.contains('mtls certificate setup failed') ||
      message.contains('handshakeexception') ||
      message.contains('tlsexception') ||
      message.contains('certificate_verify_failed') ||
      message.contains('alert bad certificate');
}

/// Get MIME type from file extension.
String? _getMimeType(String fileName) {
  final ext = fileName.toLowerCase().split('.').last;
  return switch (ext) {
    'm4a' => 'audio/mp4',
    'mp3' => 'audio/mpeg',
    'wav' => 'audio/wav',
    'aac' => 'audio/aac',
    'ogg' => 'audio/ogg',
    'webm' => 'audio/webm',
    'mp4' => 'video/mp4',
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'pdf' => 'application/pdf',
    'txt' => 'text/plain',
    'json' => 'application/json',
    _ => null,
  };
}

/// Result of body-sniffing during chat completion response classification.
sealed class _SniffResult {}

/// The body looks like SSE data (starts with `data:`).
final class _SniffSse extends _SniffResult {
  _SniffSse({required this.buffered, this.rest});

  /// Chunks already consumed during sniffing.
  final List<List<int>> buffered;

  /// The paused subscription for the remaining stream, if any.
  final StreamSubscription<List<int>>? rest;
}

/// The body is valid JSON.
final class _SniffJson extends _SniffResult {
  _SniffJson({required this.json});

  /// The parsed JSON map, or `null` for a literal JSON null body.
  final Map<String, dynamic>? json;
}

enum _ChatRequestMetadataFormat { modernV09, legacyPreV09 }

/// Result of a health check with proxy detection.
///
/// This enum distinguishes between different failure modes:
/// - [healthy]: Server is reachable and responding normally
/// - [unhealthy]: Server responded but not with expected status
/// - [proxyAuthRequired]: Server is behind an auth proxy (oauth2-proxy, etc.)
/// - [unreachable]: Server could not be reached at all
/// - [notOpenWebUI]: Server answered, but has no Open WebUI health route
enum HealthCheckResult {
  /// Server is healthy and responding normally
  healthy,

  /// Server responded but not with expected status
  unhealthy,

  /// Server appears to be behind an authentication proxy
  /// (detected via redirect or HTML login page response)
  proxyAuthRequired,

  /// Server could not be reached
  unreachable,

  /// Server answered 404 for `/health`, which every Open WebUI serves, so the
  /// address does not point at an Open WebUI server
  notOpenWebUI,
}

/// The Open WebUI HTTP client.
///
/// The class itself is only an assembly point: the transport -- the Dio
/// instance, the auth interceptor, and the private helpers that every
/// endpoint shares -- lives in [_ApiServiceBase], and each API family lives
/// in a mixin beside it. Mixin members are ordinary virtual members, so a
/// test double can still subclass this and override any endpoint.
class ApiService extends _ApiServiceBase
    with
        _AuthApi,
        _HealthApi,
        _ChatsApi,
        _ChatsRawApi,
        _ChatListsApi,
        _ChatCompletionsApi,
        _FoldersTagsApi,
        _FilesApi,
        _KnowledgeBasesApi,
        _WorkspaceKnowledgeApi,
        _ModelsApi,
        _PromptsSkillsApi,
        _ToolsFunctionsApi,
        _ChannelsApi,
        _NotesApi,
        _NotificationTargetsApi,
        _ArtifactsApi,
        _AutomationsApi,
        _CalendarApi,
        _ChatDataControlsApi,
        _ResourceGrantsApi,
        _UserSettingsApi,
        _MediaRetrievalApi,
        _EvaluationsApi,
        _CodeExecutionApi,
        _AdminUsersApi,
        _AdminGroupsApi,
        _AdminSettingsApi {
  ApiService({
    required super.serverConfig,
    required super.workerManager,
    super.authToken,
    super.suppressCookieCustomHeader,
    super.shouldSuppressCookieCustomHeader,
    super.publicHealthAddressResolver,
    super.publicHealthSocketConnector,
    super.publicHealthSocketUpgrader,
    super.publicHealthPinnedConnectTimeout,
    super.publicHealthRequestTimeout,
    super.reportsRouteRefusals,
    super.routerFor,
  });

  /// How long a chat completion request that is answered only once its reply
  /// has finished may wait for that answer. Open WebUI 0.9+ answers so for a
  /// saved chat sent without a socket session.
  static const Duration heldCompletionReceiveTimeout = Duration(minutes: 10);

  /// How long the server may refuse such a request before its message counts as
  /// taken ([onAnswersHeld]). A refusal after that ends the answer as failed.
  @visibleForTesting
  static Duration heldRefusalWindow = const Duration(seconds: 3);

  /// How long, after such a request ran out of time, the saved reply is
  /// waited for before the turn ends with what the server has saved so far.
  static const Duration heldReplyWaitLimit = Duration(minutes: 20);

  /// Clients a rebuild retired ([dispose]) that something may still hold: a
  /// sync keeps the client it was built with, and its request runs on.
  static final Set<WeakReference<ApiService>> _retiredClients =
      <WeakReference<ApiService>>{};

  /// Closes now ([closeNow]) each client a rebuild retired, so a request still
  /// out on one fails at once: for a host shutting down, which must not wait
  /// on the server.
  static void closeRetiredNow() {
    for (final client in List.of(_retiredClients)) {
      client.target?.closeNow();
    }
    _retiredClients.clear();
  }
}

List<Map<String, dynamic>> _normalizeMapListWorker(
  Map<String, dynamic> payload,
) {
  final raw = payload['list'];
  if (raw is! List) {
    return const <Map<String, dynamic>>[];
  }
  final normalized = <Map<String, dynamic>>[];
  for (final entry in raw) {
    if (entry is Map) {
      normalized.add(Map<String, dynamic>.from(entry));
    }
  }
  return normalized;
}

/// Top-level worker entrypoint (CDT-RFC-001 Phase 1): decodes a raw
/// `ChatResponse` byte payload into its JSON map form WITHOUT any
/// `Conversation` parsing, so the sync engine keeps the blob and the
/// epoch-second ints intact. Returns null when the body is JSON `null`
/// (the route's `response_model` allows `None`).
Map<String, dynamic>? decodeChatResponseEnvelopeWorker(Uint8List bytes) {
  // A server's answer: a reason it claims to have is not this device's.
  final decoded = withoutAnswerFailures(jsonDecode(utf8.decode(bytes)));
  if (decoded is Map<String, dynamic>) return decoded;
  if (decoded is Map) return Map<String, dynamic>.from(decoded);
  return null;
}

/// Top-level worker entrypoint: decodes a JSON array of raw `ChatResponse`
/// maps (the import route's answer), each as [decodeChatResponseEnvelopeWorker]
/// gives it. Null when the body is not an array of objects.
List<Map<String, dynamic>>? decodeChatResponseListWorker(Uint8List bytes) {
  final decoded = withoutAnswerFailures(jsonDecode(utf8.decode(bytes)));
  if (decoded is! List) return null;
  final rows = <Map<String, dynamic>>[];
  for (final entry in decoded) {
    if (entry is Map<String, dynamic>) {
      rows.add(entry);
    } else if (entry is Map) {
      rows.add(Map<String, dynamic>.from(entry));
    } else {
      return null;
    }
  }
  return rows;
}
