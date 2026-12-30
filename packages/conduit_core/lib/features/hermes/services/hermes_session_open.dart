/// What opening a Hermes session reads, whichever app opens it: the phone's
/// session list (`openHermesSession`) and the desktop daemon's
/// `local:hermes_<session>` chats.
///
/// A session's transcript is Hermes's own, with two things this device
/// adds: the earlier messages of a REST copy of another app's chat, which
/// Hermes' API server never stores (kept in [HermesCopiedHistoryStore]),
/// and whether Hermes refuses this app's turns in it (a session another
/// Hermes app owns, opened read-only).
library;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/composer_drafts_dao.dart';
import 'package:conduit_core/database/daos/sent_words.dart'
    show HermesQuestion;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show hermesChatDrafts;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show kHermesDefaultModelId;
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        HermesConfigController,
        HermesConnectionSave,
        hermesActiveSessionProvider,
        hermesApiServiceProvider,
        hermesCapabilitiesProvider,
        hermesConfigProvider,
        hermesCopiedHistoryStoreProvider,
        hermesSessionNavigationEpochProvider,
        hermesSessionsProvider;
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show pushBackendFactoryProvider;
import 'package:conduit_core/features/push/services/push_backend_factory.dart'
    show PushBackendFactory;
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_copied_history_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopHttpException;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show isHermesDesktopSessionNotFound;
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show hermesStoredPromptWithoutReferences, hermesTranscriptRowId;
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart'
    show hermesMessagesToChatMessages;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart';

/// The connection [service] talks to, as the device's stores key it: its
/// endpoint, and that endpoint with [principalId] (null without an
/// endpoint).
({String? endpointIdentity, String? connectionIdentity})
hermesSessionConnectionIdentity(
  HermesBackendService service,
  String principalId,
) {
  final endpointIdentity = HermesConfigController.connectionEndpoint(
    service.config.baseUrl,
  );
  return (
    endpointIdentity: endpointIdentity,
    connectionIdentity: endpointIdentity == null
        ? null
        : HermesLocalDocumentTrustStore.connectionIdentity(
            endpointIdentity: endpointIdentity,
            principalId: principalId,
          ),
  );
}

/// Deletes Hermes session [sessionId] and leaves its chat where it is the
/// open one, through [ref] (anything that reads providers), for every list
/// that offers Delete: the phone's, its native drawer's and the desktop's.
/// Says whether Hermes deleted it.
///
/// Leaving the chat keeps the next send from going on in a session that no
/// longer exists. Unrelated chats are left as they are.
Future<bool> deleteHermesSessionLeavingIt(dynamic ref, String sessionId) async {
  // Supersede an older in-flight open immediately. A newer open is allowed to
  // finish, but a successful delete below still tears down the same remote
  // session when the endpoint/principal have not changed.
  ref.read(hermesSessionNavigationEpochProvider.notifier).bump();
  final configController =
      ref.read(hermesConfigProvider.notifier) as HermesConfigController;
  final admission = configController.captureSessionActionAdmission();
  if (admission == null) {
    throw StateError('Hermes connection is changing. Try again.');
  }
  final service = ref.read(hermesApiServiceProvider) as HermesBackendService?;
  if (service == null) return false;
  final principalId = configController.documentTrustPrincipalId();
  final connection = hermesSessionConnectionIdentity(service, principalId);
  final endpointIdentity = connection.endpointIdentity;
  final connectionIdentity = connection.connectionIdentity;
  final draftOwner = connectionIdentity == null
      ? null
      : configController.draftOwnerOf(connectionIdentity);
  void leave() {
    if (ref.read(hermesActiveSessionProvider) == sessionId) {
      ref.read(hermesActiveSessionProvider.notifier).set(null);
    }
    final activeConversation = ref.read(activeConversationProvider);
    final activeConnectionIdentity =
        activeConversation?.metadata[kHermesConnectionIdentityMetadataKey];
    final belongsToDeletedSession =
        isNativeHermesConversation(activeConversation) &&
        (activeConversation!.id == 'local:hermes_$sessionId' ||
            activeConversation.metadata['hermesSessionId'] == sessionId) &&
        (activeConnectionIdentity == connectionIdentity ||
            activeConnectionIdentity == null);
    if (belongsToDeletedSession) {
      ref.read(activeConversationProvider.notifier).clear();
    }
  }

  final deleteCommitted =
      // Before Hermes has answered. Refused, only the row comes back.
      await ref
              .read(hermesSessionsProvider.notifier)
              .delete(sessionId, onAsked: leave)
          as bool;
  if (!deleteCommitted) return false;

  // An endpoint/principal replacement supersedes this completion. Transient
  // service recreation does not: disabling and re-enabling the same connection
  // while local trust cleanup settles must still tear down the remotely deleted
  // session. Likewise, a same-identity open may have won its GET immediately
  // before this DELETE committed and cannot preserve the now-stale binding.
  final configuredEndpointIdentity = HermesConfigController.connectionEndpoint(
    (ref.read(hermesConfigProvider) as HermesConfig).baseUrl,
  );
  // Narrow tests may inject a service without also seeding persisted config.
  // Production config remains authoritative whenever it contains an endpoint.
  final currentEndpointIdentity =
      configuredEndpointIdentity ??
      HermesConfigController.connectionEndpoint(
        (ref.read(hermesApiServiceProvider) as HermesBackendService?)
                ?.config
                .baseUrl ??
            '',
      );
  if (currentEndpointIdentity != endpointIdentity ||
      configController.documentTrustPrincipalId() != principalId) {
    return true;
  }

  leave();
  (ref.read(draftBoxesProvider) as DraftBoxes).forget(
    '$kHermesSessionConversationIdPrefix$sessionId',
    owner: draftOwner,
  );
  return true;
}

/// How often session [sessionId] of [connectionIdentity] was deleted here, asked
/// before it is read from the server ([hermesSessionOpened]).
int hermesSessionDeletes(
  dynamic ref,
  String? connectionIdentity,
  String sessionId,
) => connectionIdentity == null
    ? 0
    : _draftsOf(ref).hermesDeletes(
        _draftOwnerOf(ref, connectionIdentity),
        '$kHermesSessionConversationIdPrefix$sessionId',
      );

/// Session [sessionId] of [connectionIdentity] was read from the server and
/// opens: what is written in it is kept, also if it was deleted here before.
/// False when it was deleted since that read began, at [deletes]
/// ([hermesSessionDeletes]): what was read is gone.
bool hermesSessionOpened(
  dynamic ref,
  String? connectionIdentity,
  String sessionId, {
  required int deletes,
}) =>
    connectionIdentity == null ||
    _draftsOf(ref).hermesChatIsBack(
      _draftOwnerOf(ref, connectionIdentity),
      '$kHermesSessionConversationIdPrefix$sessionId',
      deletes: deletes,
    );

/// Session [sessionId] of [connectionIdentity] is opened from [service]: asks which
/// edits, sent there before the app ended, Hermes has. Called before the chat's draft
/// is read: those it doesn't have are in there then. The whole session is read for
/// it, and only where there is such an edit: a page of it proves nothing.
Future<void> settleHermesEdits(
  dynamic ref,
  HermesBackendService service,
  String? connectionIdentity,
  String sessionId,
) async {
  if (connectionIdentity == null) return;
  try {
    final owner = _draftOwnerOf(ref, connectionIdentity);
    final (:scope, :store) = hermesChatDrafts(ref.read, owner);
    final chatId = '$kHermesSessionConversationIdPrefix$sessionId';
    if (!await store.hasUnsettledEdits(scope, chatId)) return;
    await store.settleEdits(
      scope,
      chatId,
      questionsAt: (edit) => edit.on == null || edit.on == owner
          ? _hermesQuestions(service, edit.session ?? sessionId)
          : _hermesQuestionsElsewhere(ref, edit.on!, edit.session!),
    );
  } catch (error) {
    // They stay where they are, and are looked at when the chat is next read.
    DebugLogger.warning(
      'edits-not-settled',
      scope: 'hermes/sessions',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}

/// [_hermesQuestions] of a session on the connection that [owner]'s drafts are of,
/// which is not the one in use: none where that isn't saved any more.
Future<List<HermesQuestion>?> _hermesQuestionsElsewhere(
  dynamic ref,
  String owner,
  String sessionId,
) async {
  final saved = (ref.read(hermesConfigProvider.notifier) as HermesConfigController)
      .connections
      .where((profile) => HermesConnectionStore.draftOwner(profile) == owner)
      .firstOrNull;
  if (saved == null) return const [];
  final HermesBackendService service;
  try {
    service = await (ref.read(pushBackendFactoryProvider) as PushBackendFactory)
        .openHermesService(saved.id);
  } catch (_) {
    return null;
  }
  try {
    return await _hermesQuestions(service, sessionId);
  } finally {
    service.close();
  }
}

/// All that was asked in session [sessionId], in the words that were typed: none
/// where it is gone, and null where it can't be read now. A document that went along
/// is behind them. The chat shows it as one only once Hermes has confirmed the
/// message, which is just what nobody heard here.
Future<List<HermesQuestion>?> _hermesQuestions(
  HermesBackendService service,
  String sessionId,
) async {
  final List<Map<String, dynamic>> rows;
  try {
    rows = service is HermesDesktopTurnService
        ? await service.getCurrentSessionMessages(sessionId)
        : await service.getSessionMessages(sessionId);
  } catch (error) {
    final gone =
        isHermesDesktopSessionNotFound(error) ||
        error is HermesDesktopHttpException && error.status == 404 ||
        error is DioException && error.response?.statusCode == 404;
    return gone ? const [] : null;
  }
  return [
    for (final row in rows)
      for (final message in hermesMessagesToChatMessages([
        row,
      ], modelId: kHermesDefaultModelId))
        if (message.role == 'user' && message.serverWritten == null)
          (
            row: hermesTranscriptRowId(row),
            text: hermesStoredPromptWithoutReferences(message.content),
          ),
  ];
}

String _draftOwnerOf(dynamic ref, String connectionIdentity) =>
    (ref.read(hermesConfigProvider.notifier) as HermesConfigController)
        .draftOwnerOf(connectionIdentity);

ComposerDraftsDao _draftsOf(dynamic ref) =>
    (ref.read(directLocalDatabaseProvider) as AppDatabase).composerDraftsDao;

/// The store a REST copy's earlier messages are kept in, for [service]:
/// none on a Desktop Gateway (its session keeps the whole transcript) or
/// without a [connectionIdentity].
HermesCopiedHistoryStore? hermesCopiedHistoryFor(
  dynamic ref,
  HermesBackendService service,
  String? connectionIdentity,
) => service is HermesApiService && connectionIdentity != null
    ? ref.read(hermesCopiedHistoryStoreProvider) as HermesCopiedHistoryStore
    : null;

/// [server] after the earlier messages saved for copy [sessionId], if any.
/// A failed read keeps the server's messages: only the copy's earlier
/// context is missing.
Future<List<Map<String, dynamic>>> withHermesCopiedHistory(
  HermesCopiedHistoryStore? store,
  String? connectionIdentity,
  String sessionId,
  List<Map<String, dynamic>> server,
) async {
  if (store == null || connectionIdentity == null) return server;
  try {
    final saved = await store.load(
      connectionIdentity: connectionIdentity,
      sessionId: sessionId,
    );
    return saved == null ? server : mergeHermesCopiedHistory(saved, server);
  } catch (error) {
    DebugLogger.warning(
      'copied-history-load-failed',
      scope: 'hermes/sessions',
      data: {'errorType': error.runtimeType.toString()},
    );
    return server;
  }
}

/// The earlier messages of copy [sessionId] could not be kept: the copy was
/// removed (as far as Hermes let it be), and nothing opens.
final class HermesCopyHistoryException implements Exception {
  const HermesCopyHistoryException(this.cause);

  final Object cause;

  @override
  String toString() => 'HermesCopyHistoryException($cause)';
}

/// Saves [transcript] as new session [sessionId]'s earlier messages and
/// answers with what was kept (the newest that fit). Unsaved, they would
/// vanish from the copy on its next open and from what its turns replay,
/// so on failure -- nothing fits either -- the copy is deleted from
/// [service] (best effort) and [HermesCopyHistoryException] is thrown.
Future<List<Map<String, dynamic>>> saveHermesCopyHistory({
  required HermesCopiedHistoryStore store,
  required String connectionIdentity,
  required HermesBackendService service,
  required String sessionId,
  required List<Map<String, dynamic>> transcript,
}) async {
  try {
    final kept = await store.save(
      connectionIdentity: connectionIdentity,
      sessionId: sessionId,
      messages: transcript,
    );
    // Nothing fit (the newest message alone is over the limit): the copy
    // would open blank and replay nothing, so it is a failed save too.
    if (kept.isEmpty && transcript.isNotEmpty) {
      throw StateError('No earlier message fits in the copy.');
    }
    return kept;
  } catch (error) {
    DebugLogger.warning(
      'copied-history-save-failed',
      scope: 'hermes/sessions',
      data: {'errorType': error.runtimeType.toString()},
    );
    try {
      await service.deleteSession(sessionId);
    } catch (_) {
      // Best effort: the copy stays as an empty session.
    }
    throw HermesCopyHistoryException(error);
  }
}

/// Whether [session] opens read-only on [service]: Hermes v0.22.1+ refuses
/// REST turns into a session another Hermes surface owns, so such a chat
/// offers a copy instead of failing. Unknown capabilities open it as usual
/// (a refused send still marks it).
Future<bool> hermesSessionOpensReadOnly(
  dynamic ref,
  HermesBackendService service,
  HermesSessionSummary session,
) async {
  if (service is! HermesApiService ||
      !isForeignHermesSessionSource(session.source)) {
    return false;
  }
  try {
    final capabilities = await ref.read(hermesCapabilitiesProvider.future);
    return capabilities.apiOwnsSessions == true;
  } catch (_) {
    return false;
  }
}

/// The product name of the Hermes app a session [source] names ("cli" →
/// "Hermes CLI", "telegram" → "Telegram"), or [source] as Hermes sent it.
String hermesSessionSourceName(String source) =>
    _hermesSessionSourceNames[source.trim().toLowerCase()] ?? source.trim();

const Map<String, String> _hermesSessionSourceNames = {
  'cli': 'Hermes CLI',
  'tui': 'Hermes TUI',
  'gui': 'Hermes Desktop',
  'desktop': 'Hermes Desktop',
  'webapp': 'Hermes Webapp',
  'acp': 'ACP',
  'cron': 'Hermes cron',
  'telegram': 'Telegram',
  'discord': 'Discord',
  'slack': 'Slack',
  'whatsapp': 'WhatsApp',
  'whatsapp_cloud': 'WhatsApp',
  'signal': 'Signal',
  'matrix': 'Matrix',
  'mattermost': 'Mattermost',
  'email': 'Email',
  'sms': 'SMS',
  'teams': 'Microsoft Teams',
  'msteams': 'Microsoft Teams',
  'google_chat': 'Google Chat',
  'homeassistant': 'Home Assistant',
  'bluebubbles': 'iMessage',
  'imessage': 'iMessage',
  'feishu': 'Feishu',
  'dingtalk': 'DingTalk',
  'wecom': 'WeCom',
  'weixin': 'WeChat',
  'qqbot': 'QQ',
  'webhook': 'Webhook',
};
