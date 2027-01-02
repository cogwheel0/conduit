import 'dart:async';

import 'package:conduit_core/error/api_error.dart' show ApiError;
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show modelForId;
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart'
    show AttachmentDestination, AttachmentRoute;
import 'package:conduit_core/features/chat/composer/composer_availability.dart';
import 'package:conduit_core/features/chat/composer/composer_commands.dart';
import 'package:conduit_core/features/chat/composer/composer_placeholder.dart';
import 'package:conduit_core/features/chat/composer/composer_skills.dart';
import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart'
    show accountAutoSendCounts;
import 'package:conduit_core/utils/model_display_name.dart'
    show displayNameForModel;
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart'
    show alwaysConvertImageFormats;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart'
    show ChatSendRefusal, chatSendTakesContext;
import 'package:conduit_core/features/chat/services/quick_pill_catalog.dart';
import 'package:conduit_core/features/chat/services/url_context.dart';
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart'
    show voiceCallEligibilityFor;
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_rest.dart'
    show directMcpRestsBeside;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/services/hermes_bot_chat.dart'
    show chatHermesBotPresentation;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show isNativeHermesConversation;
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show isHermesModel;
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart'
    show HermesBackendMode;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        hermesCapabilitiesProvider,
        hermesConnectionGenerationProvider,
        hermesConfigProvider,
        hermesSecretsLoadingProvider;
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart'
    show
        isTerminalAgentModel,
        isTerminalAgentModelId,
        parseTerminalAgentModelId;
import 'package:conduit_core/features/terminal/models/terminal_models.dart'
    show
        HalfReadTerminalServers,
        TerminalServerInfo,
        isSavedTerminalChatScopeId,
        terminalPageScopeId;
import 'package:conduit_core/features/terminal/providers/chat_terminals.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart'
    show
        ChatMachine,
        FolderMachine,
        chatMachineFor,
        chatTerminalPicksProvider,
        chatsHaveTheirOwnTerminalProvider,
        folderMachineFor,
        pickedTerminalServer,
        terminalAsListed,
        terminalAvailableServersProvider,
        terminalPicksProvider,
        terminalSaidBy,
        terminalServiceProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/model_controls.dart'
    show modelHasReasoningEffortControl;
import 'package:conduit_core/features/integrations/personal_connection_display.dart';
import 'package:conduit_core/features/integrations/personal_connection_settings.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show tailscaleRefusalIn;
import 'package:conduit_core/features/tools/providers/tool_sign_in_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/tools/tool_sign_in.dart'
    show ToolSignInException, ToolSignInFailure;
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/account_change_chats.dart'
    show ChatOwner;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show answeredWithWebPage;
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/tether/tether_offers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'account_scope.dart';
import 'direct_files_service.dart' show directLimitsFor;
import 'server_rules.dart';
import 'settled.dart';
import 'stored_chat.dart';

/// Implements `composer.*` (what the composer may offer) and what it draws
/// on: `mentions.search`, `skills.search`, `context.*` and `files.list`.
///
/// The rules are the core's `webSearchAvailableProvider` and
/// `imageGenerationAvailableProvider`, the same ones mobile reads. Those
/// providers are synchronous views over asynchronous sources: the backend
/// config, the account's permissions, the model list. A cold read would see
/// every source still loading, and each provider's own fallback for
/// "loading" would decide the answer. So the sources are awaited first.
final class ComposerService {
  ComposerService(
    this._container, {
    Future<Conversation> Function(String chatId)? readChat,
    Future<String> Function(String chatId)? modelNow,
    void Function(String chatId)? terminalKnown,
  }) : _readChat = readChat,
       _modelNow = modelNow,
       _terminalKnown = terminalKnown;

  final ProviderContainer _container;

  /// Called once the terminals are here that the options of a chat couldn't wait for:
  /// they said that it has none. Once for all who asked, and by the chat: told without
  /// one, windows on two chats of a slow server would have each other ask for ever.
  final void Function(String chatId)? _terminalKnown;

  /// The chat a send in it reads (`TurnsService.readChat`): an open
  /// temporary or native Hermes chat included. The core's stored chat when
  /// no host gives one.
  final Future<Conversation> Function(String chatId)? _readChat;

  /// The id of the model that a turn in a saved chat runs with when it names none
  /// (`ModelsService.modelFor`); throws where such a turn is refused.
  final Future<String> Function(String chatId)? _modelNow;

  static ToolSummary _toolSummary(Tool tool) => ToolSummary(
    id: tool.id,
    name: tool.name,
    description: tool.description,
    device: isTetherToolId(tool.id),
    needsSignIn: tool.needsSignIn,
    signedIn: tool.signedIn,
  );

  /// `composer.beginToolSignIn`.
  Future<ToolSignInStarted> beginToolSignIn(ToolSignInStart request) =>
      _toolSignIn((signIns) async {
        final started = await signIns.begin(request.toolId);
        return ToolSignInStarted(
          attemptId: started.attempt,
          approvalUrl: started.signInUrl.toString(),
          callbackPrefix: started.callback,
        );
      });

  /// `composer.completeToolSignIn`.
  Future<ToolSummary> completeToolSignIn(WebSignInCallback callback) =>
      _toolSignIn(
        (signIns) async =>
            _toolSummary(await signIns.complete(callback.callbackUrl)),
      );

  /// `composer.cancelToolSignIn`.
  CancelledResult cancelToolSignIn(ToolSignInCancel request) => CancelledResult(
    cancelled: _container
        .read(toolSignInProvider.notifier)
        .cancel(request.attemptId),
  );

  /// `composer.signOutTool`.
  Future<OkResult> signOutTool(ToolSignInStart request) =>
      _toolSignIn((signIns) async {
        await signIns.signOut(request.toolId);
        return const OkResult(ok: true);
      });

  Future<T> _toolSignIn<T>(Future<T> Function(ToolSignIns signIns) run) async {
    try {
      return await run(_container.read(toolSignInProvider.notifier));
    } on ToolSignInException catch (error) {
      throw RpcError(
        code: error.failure == ToolSignInFailure.superseded
            ? ConduitErrorCodes.sessionExpired
            : ConduitErrorCodes.signInFailed,
        args: <String, String>{'reason': error.failure.name},
      );
    } on Exception catch (error) {
      // An ApiError is the tools', read to see how it went.
      if (error is! DioException && error is! ApiError) rethrow;
      // Tailscale's own refusal is said as any refused call's is.
      if (tailscaleRefusalIn(error) != null) rethrow;
      final status = switch (error) {
        // A proxy's own page is no word on the account's session.
        DioException(:final response?)
            when answeredWithWebPage(response.headers) =>
          null,
        DioException(:final response) => response?.statusCode,
        ApiError(:final statusCode) => statusCode,
        _ => null,
      };
      throw RpcError(
        code: status == 401
            ? ConduitErrorCodes.sessionExpired
            : ConduitErrorCodes.connectionFailed,
      );
    }
  }

  /// Bound to the account it was asked under ([AccountScope]): the tools,
  /// personal tool servers and models are that account's, or refused.
  Future<ComposerOptions> options([
    ComposerOptionsQuery query = const ComposerOptionsQuery(),
  ]) async {
    final account = AccountScope.capture(_container);
    await Future.wait<Object?>(<Future<Object?>>[
      _settle(backendConfigProvider.future),
      _settle(userPermissionsProvider.future),
      _settle(modelsProvider.future),
    ]);

    List<ToolSummary> tools;
    var all = const <Tool>[];
    try {
      all = await readSettled(_container, toolsListProvider.future);
      tools = <ToolSummary>[for (final tool in all) _toolSummary(tool)];
    } on Object catch (error) {
      // A server with no tools, or none this account may use, should
      // leave the picker empty rather than break the composer.
      DebugLogger.error('tools-failed', scope: 'daemon/composer', error: error);
      tools = const <ToolSummary>[];
    }

    // The account's personal tool servers, as the phone's tool list offers
    // them: each enabled one, chosen by its `direct_server:` id. A turn that
    // chooses one sends it to Open WebUI, which asks this session to run its
    // calls (core's `execute:tool` handler).
    tools = <ToolSummary>[...tools, ...await _personalToolServers(account)];

    // Listed without connecting to them: opening every server to count
    // its tools would make the composer wait on the slowest one.
    var mcpTools = const <ToolSummary>[];
    try {
      final servers = await readSettled(
        _container,
        directMcpServersProvider.future,
      );
      mcpTools = <ToolSummary>[
        for (final server in servers)
          if (server.enabled)
            ToolSummary(
              id: '$kDirectMcpToolIdPrefix${server.id}',
              name: server.name,
              description: Uri.tryParse(server.endpoint)?.host,
            ),
      ];
    } on Object catch (error) {
      DebugLogger.error('mcp-failed', scope: 'daemon/composer', error: error);
    }

    // The chat is read for the account that asked, or not at all.
    final chatId = query.chatId;
    if (chatId != null) account.require('the chat is read');
    final chatRead = chatId == null ? null : await _conversation(chatId);
    final conversation = chatRead?.chat;
    final model = await _modelIn(query, conversation);
    final read = _container.read;
    final kinds = model == null
        ? composerAttachmentKindsBeforeModel(read, conversation)
        : composerAttachmentKinds(read, model);
    // A Hermes chat's files go to its gateway (`/hermes-files`), never
    // through the uploads to Open WebUI: offered only where the gateway
    // takes them. The phone reads a Hermes chat's files on the device.
    final hermes = model != null && isHermesModel(model);
    // The gateway the answer below is read from: one switched to meanwhile
    // has said nothing yet.
    final gateway = hermes ? _hermesConnection() : null;
    final asked = await _hermesGatewayTakesFiles(wait: hermes);
    bool gatewayMoved() => hermes && _hermesConnection() != gateway;
    final openWebUi = composerSkillsAvailable(read, model);
    final directModel = model != null && hasReservedDirectIdentity(model);
    // A window that shows no model is answered for the app's selection, which
    // a call without a model starts with.
    final answersFor = model ?? _container.read(selectedModelProvider);
    final webSearch = webSearchAvailableFor(read, answersFor);
    final imageGeneration = imageGenerationAvailableFor(read, answersFor);
    // Quick pills are an Open WebUI composer's, as on mobile: chosen in
    // Settings › Chats, drawn when this model can turn them on.
    final quickPills = openWebUi && !directModel
        ? composerQuickPills(
            _container.read(appSettingsProvider).quickPills,
            webSearchAvailable: webSearch,
            imageGenerationAvailable: imageGeneration,
            tools: all,
            filters: model?.filters ?? const [],
          )
        : const <QuickPillCandidate>[];
    final voiceCall = await _voiceCallAdmitted(answersFor);
    // As the send takes it: a Direct model on this computer, a LibreChat or a
    // Hermes one would refuse it.
    final takesContext =
        _container.read(apiServiceProvider) != null &&
        (model == null ||
            chatSendTakesContext(
              chatSendRouteFactsFor(
                _container,
                chat: conversation,
                model: model,
              ),
            ));
    // A chat a coding agent answers takes only new messages at its end.
    final agentChat = conversationUsesTerminalAgent(model, conversation);
    final held = await _chatMachine(
      model,
      chatId == null ? query.folderId : conversation?.folderId,
      account,
      chatId: chatId,
    );
    final chatTerminal = held == null && chatId != null
        ? await _terminalOfChat(chatId, conversation)
        : null;
    final ticked =
        chatTerminal?.id ??
        (chatTerminal != null && _saidBy(conversation) == null
            ? await _switchedOn()
            : null);
    // The interpreter as the + menu offers it with nothing chosen yet; why it
    // would not run, for a choice the window holds.
    final block = codeInterpreterBlockFor(
      read,
      answersFor,
      folderTerminal: held == null ? null : (id: held.selectionId),
      chatTerminal: chatTerminal,
    );
    // Where this message's files go is the core's to say; the composer draws
    // it and holds no rule of its own. Not known -- the chat named but not
    // read, the model asked for not found (the options then show another's),
    // or the rule not read -- the composer keeps a file and sends it nowhere.
    final hermesFiles = gatewayMoved() ? null : asked;
    final unknown =
        chatRead?.unread == true ||
        (query.modelId != null && model?.id != query.modelId) ||
        gatewayMoved();
    AttachmentRoute? route;
    if (!unknown && model == null) {
      // No model in the one read: the route never reads a newer selection,
      // which the limits below would not be read for.
      route = const AttachmentRoute(
        AttachmentDestination.pending,
        sendRefusal: ChatSendRefusal.noModel,
      );
    } else if (!unknown) {
      try {
        route = attachmentRouteForChat(
          _container,
          chat: conversation,
          model: model,
          temporary: query.temporary,
          hermesTakesFiles: hermesFiles,
        );
      } on Object catch (error) {
        DebugLogger.error(
          'route-failed',
          scope: 'daemon/composer',
          error: error,
        );
      }
    }
    final directLimits =
        route?.destination == AttachmentDestination.device && model != null
        ? directLimitsFor(_container, model)
        : null;
    account.require('the composer options are answered');
    return ComposerOptions(
      placeholderName:
          unknown || model == null || (chatId != null && conversation == null)
          ? null
          : composerPlaceholderName(
              chatHermesBotPresentation(conversation)?.title ??
                  hermesNameElsewhere(read, conversation, model) ??
                  displayNameForModel(model),
            ),
      folderTerminal: held == null
          ? null
          : FolderTerminal(
              id: held.selectionId,
              name: held.name,
              ofAgent: held.ofAgent,
            ),
      chatTerminal: chatTerminal == null
          ? null
          : ChatTerminal(id: ticked),
      agentChat: agentChat,
      ownEffortControl:
          isTerminalAgentModel(model) || modelHasReasoningEffortControl(model),
      chatInFolder:
          chatId == null &&
          newChatOwner(_container, answersFor, temporary: query.temporary) ==
              ChatOwner.openWebUi,
      voiceCall: voiceCall,
      voiceCallAllowed: voiceCallAllowedFor(read, answersFor),
      dictation: dictationAllowedFor(read, answersFor),
      accountAutoSend: unknown
          ? null
          : accountAutoSendCounts(read, chat: conversation, model: model),
      webSearch: webSearch,
      imageGeneration: imageGeneration,
      tools: tools,
      mcpTools: mcpTools,
      mcpRestsBeside: [
        for (final it in directMcpRestsBeside(read, answersFor)) it.name,
      ],
      filters: <ToolSummary>[
        for (final filter in model?.filters ?? const [])
          ToolSummary(
            id: filter.id,
            name: filter.name,
            description: filter.description,
          ),
      ],
      filterDefaults: defaultFilterIdsForModel(model),
      codeInterpreter: offersCodeInterpreter(block),
      codeInterpreterBlock:
          block == null || block == CodeInterpreterBlock.notOpenWebUi
          ? null
          : block.name,
      attachments: AttachmentAvailability(
        files: hermes ? hermesFiles != false : kinds.file,
        serverFiles: kinds.serverFile,
        images: hermes ? hermesFiles != false : kinds.image,
        webPage: kinds.web && webPagesAllowedFor(read, answersFor),
        mcpContent: kinds.mcpContent,
        notesAndKnowledge:
            takesContext && attachingAllowedFor(read, answersFor),
      ),
      skills: openWebUi,
      context: takesContext,
      notes: _container.read(notesFeatureEnabledProvider),
      // Users and channels are Open WebUI's, and a turn that never reaches
      // the server would carry their tokens as plain text.
      mentions: openWebUi && !directModel,
      steer: hermesTakesBusyMessages(read, model, conversation),
      redirect: composerRedirectAvailable(read, model, conversation),
      hermesPaths: isHermesDesktopComposer(read, model),
      hermesFiles: hermesFiles,
      attachmentRoute: route == null
          ? null
          : AttachmentRouteDto(
              destination: route.destination.name,
              refusal: route.refusal?.name,
              sendRefusal: route.sendRefusal?.name,
            ),
      directLimits: directLimits == null
          ? null
          : DirectAttachmentLimitsDto(
              images: directLimits.images,
              pdf: directLimits.pdf,
              maxImages: directLimits.maxImages,
              maxDocuments: directLimits.maxDocuments,
              maxDocumentBytes: directLimits.maxDocumentBytes,
              maxPdfBytesTotal: directLimits.maxPdfBytesTotal,
              maxImageBytesTotal: directLimits.maxImageBytesTotal,
              documentExtensions: directLimits.documentExtensions,
            ),
      imageConversions: alwaysConvertImageFormats.toList()..sort(),
      compareModels: comparisonCommandAvailableFor(
        read,
        model: answersFor,
        chat: conversation,
        temporary: query.temporary,
      ),
      comparedAnswer: comparisonAnswersFor(
        read,
        model: answersFor,
        chat: conversation,
        temporary: query.temporary,
      ),
      quickPills: <QuickPillOption>[
        for (final pill in quickPills)
          QuickPillOption(
            id: pill.id,
            kind: pill.kind.name,
            name: pill.name,
            targetId: pill.targetId,
          ),
      ],
    );
  }

  /// `composer.comparison`. A model or a chat that isn't found has nothing
  /// said of it: the send refuses it with its reason.
  Future<ComparisonFeaturesDto> comparison(ComparisonQuery query) async {
    final account = AccountScope.capture(_container);
    await Future.wait<Object?>(<Future<Object?>>[
      _settle(backendConfigProvider.future),
      _settle(userPermissionsProvider.future),
      _settle(modelsProvider.future),
    ]);
    account.require('the chat is read');
    final chatId = query.chatId;
    final read = chatId == null ? null : await _conversation(chatId);
    final models = <Model?>[
      for (final id in query.models) await _shownModel(id),
    ];
    account.require('the comparison is answered');
    if (read?.unread == true ||
        models.indexed.any((entry) => entry.$2?.id != query.models[entry.$1])) {
      return const ComparisonFeaturesDto();
    }
    // In the app's new chat the send puts the settings it carries, if any,
    // over the ones kept there.
    final own = query.chatParams ?? const <String, dynamic>{};
    final (:webSearch, :images) = await comparisonFeaturesFor(
      _container,
      models.nonNulls.toList(),
      chat: read?.chat,
      newChatParams: query.openChat && own.isEmpty ? null : own,
    );
    account.require('the comparison is answered');
    bool shows(ProviderListenable<bool> on) =>
        !query.openChat || _container.read(on);
    return ComparisonFeaturesDto(
      webSearch: shows(webSearchEnabledProvider) ? webSearch : const [],
      images: shows(imageGenerationEnabledProvider) ? images : const [],
    );
  }

  /// The model [query]'s composer shows, for its [chat].
  ///
  /// A window that names no model shows none, in a new chat too: its message
  /// would be refused, and the account's selection may be of another service.
  /// The app's open chat uses the selection, and a Hermes session's chat is
  /// always its gateway's.
  Future<Model?> _modelIn(ComposerOptionsQuery query, Conversation? chat) {
    final open = _container.read(activeConversationProvider);
    final showsNone =
        query.modelId == null && (open == null || query.chatId != open.id);
    return showsNone && !isNativeHermesConversation(chat)
        ? Future.value()
        : _shownModel(query.modelId);
  }

  /// The model the composer shows ([id], which the next turn goes to), so
  /// the options are that model's: the account's selection when [id] is
  /// null or names it, else the listed model of that id, else the model of
  /// that id by the core's one rule ([modelForId]), a hidden model a chat
  /// was saved with included. A coding agent that is not selected is known
  /// by its id alone. The selection when no model has that id.
  Future<Model?> _shownModel(String? id) async {
    final account = AccountScope.capture(_container);
    final selected = _container.read(selectedModelProvider);
    if (id == null || selected?.id == id) return selected;
    final listed = _container
        .read(modelsProvider)
        .value
        ?.where((candidate) => candidate.id == id)
        .firstOrNull;
    if (listed != null) return listed;
    if (isTerminalAgentModelId(id)) return Model(id: id, name: id);
    try {
      return await modelForId(
            _container.read,
            id,
            isCurrent: () => account.isCurrent,
          ) ??
          selected;
    } on Object {
      return selected;
    }
  }

  /// The chat [chatId] names; [unread] when it could not be read.
  Future<({Conversation? chat, bool unread})> _conversation(
    String chatId,
  ) async {
    try {
      final reader = _readChat;
      final chat = reader != null
          ? await reader(chatId)
          : await readStoredChat(_container, chatId);
      return (chat: chat, unread: false);
    } on Object {
      return (chat: null, unread: true);
    }
  }

  /// The machine a chat on [model] is held to ([chatMachineFor]), in the folder
  /// [folderId]: the saved chat [chatId], or a new one.
  Future<ChatMachine?> _chatMachine(
    Model? model,
    String? folderId,
    AccountScope account, {
    String? chatId,
  }) async {
    final saved = chatId != null && isSavedTerminalChatScopeId(chatId);
    final folder = await _folderMachine(folderId, account, chatId: chatId);
    // A new chat's agent alone holds it to nothing, whatever there is.
    final asks = isTerminalAgentModel(model) && saved;
    final servers = folder.servers ?? (asks ? await _serversIn(chatId) : null);
    return chatMachineFor(
      model: model,
      saved: saved,
      folder: folder.machine,
      servers: servers,
    );
  }

  /// The machine [folderId]'s folder holds its chats to (Open WebUI 0.13.5),
  /// as the chat's turns use it ([chatFolderMachineProvider]). The server's
  /// folder list carries no folder settings, so the folder is read again
  /// first; its cached settings stand when that fails or is slow. It is one of
  /// [servers], those the chat may use, where the caller has them. Else they are
  /// read: for the saved chat [chatId] its own, as it may use some that a new one
  /// may not.
  ///
  /// With [settles] a folder whose settings nobody could read, now or before, is
  /// `unread`: it may hold its chats to a machine. One that is gone holds them to
  /// none.
  Future<
    ({FolderMachine? machine, List<TerminalServerInfo>? servers, bool unread})
  >
  _folderMachine(
    String? folderId,
    AccountScope account, {
    String? chatId,
    List<TerminalServerInfo>? servers,
    bool settles = false,
  }) async {
    if (folderId == null || folderId.isEmpty || !account.isCurrent) {
      return (machine: null, servers: servers, unread: false);
    }
    // The asking account's client and credentials, for its own server only.
    final api = _container.read(apiServiceProvider);
    final auth = api?.captureAuthSnapshot();
    final folders = _container.read(foldersProvider.notifier);
    final owner = folders.captureProjectOwner();
    Folder? folder;
    if (owner != null) {
      try {
        folder = await folders
            .refreshProjectData(owner, folderId)
            .timeout(_folderReadWait);
      } on Object catch (error) {
        DebugLogger.log(
          'folder-read-failed',
          scope: 'daemon/composer',
          data: {'error': error.runtimeType.toString()},
        );
      }
    }
    // Whether anybody said what it is set to.
    var said = folder?.data != null;
    if ((folder == null || settles && !said) &&
        api != null &&
        account.isCurrent) {
      // Not stored here yet (the folder list still syncing), or without what it
      // is set to: the server's.
      try {
        final raw = await api
            .getFolderById(folderId, authSnapshot: auth)
            .timeout(_folderReadWait);
        if (raw != null) {
          folder = Folder.fromJson(raw);
          said = true;
        }
      } on DioException catch (error) {
        said = error.response?.statusCode == 404;
      } on Object {
        // Offline, or too slow: the cached settings below, if any.
      }
    }
    if (folder == null) {
      try {
        folder = (await readSettled(
          _container,
          foldersProvider.future,
        )).where((f) => f.id == folderId).firstOrNull;
        said = said || folder?.data != null;
      } on Object {
        // Nobody said.
      }
    }
    if (folderMachineFor(folder, null) == null) {
      return (machine: null, servers: servers, unread: settles && !said);
    }
    servers ??= await _serversIn(chatId);
    final machine = folderMachineFor(folder, servers);
    return (
      machine: machine != null && machine.fixed ? machine : null,
      servers: servers,
      unread: false,
    );
  }

  /// The account's terminals, as the saved chat [chatId] may use them or a new one;
  /// null while they can't be read. [late] gets them where they come after all.
  Future<List<TerminalServerInfo>?> _serversIn(
    String? chatId, {
    void Function(List<TerminalServerInfo> servers)? late,
  }) async {
    try {
      if (chatId != null && isSavedTerminalChatScopeId(chatId)) {
        final service = _container.read(terminalServiceProvider);
        List<TerminalServerInfo> forChat(List<TerminalServerInfo> servers) => [
          for (final server in servers)
            if (server.isAvailableForChatScope(chatId)) server,
        ];
        final reading = service?.getAvailableServers();
        final listed = await reading?.timeout(
          _folderReadWait,
          onTimeout: () {
            reading.then((servers) {
              if (servers is! HalfReadTerminalServers) {
                late?.call(forChat(servers));
              }
            }).ignore();
            throw TimeoutException('the terminals are late');
          },
        );
        // Half a list doesn't say that a machine is gone.
        return listed == null || listed is HalfReadTerminalServers
            ? null
            : forChat(listed);
      }
      // A list that failed is tried again meanwhile: nothing to wait for.
      if (_container.read(terminalAvailableServersProvider).retrying) {
        return null;
      }
      return await readFirstAnswer(
        _container,
        terminalAvailableServersProvider,
      ).timeout(_folderReadWait);
    } on Object {
      return null;
    }
  }

  static const _folderReadWait = Duration(seconds: 3);

  /// The terminals that came too late for the options of a chat, for the question that
  /// [_terminalKnown] makes the windows ask: a server that is slow every time would be
  /// late for that one, too, and the windows told again, without an end.
  final _lateServers =
      <
        String,
        ({
          AccountScope account,
          List<TerminalServerInfo> servers,
          bool taken,
          Timer ends,
        })
      >{};

  /// The questions answered without a chat's terminals, in order, and by chat the last
  /// one before the windows were told: all of them ask again then, so a list that comes
  /// for an earlier one is no news.
  int _gaveUp = 0;
  final _lateTold = <String, int>{};

  void _keepLate(
    String chatId,
    AccountScope account,
    List<TerminalServerInfo> servers, {
    bool taken = false,
  }) {
    _lateServers[chatId]?.ends.cancel();
    _lateServers[chatId] = (
      account: account,
      servers: servers,
      taken: taken,
      ends: Timer(
        taken ? _folderReadWait : const Duration(minutes: 1),
        () => _lateServers.remove(chatId),
      ),
    );
  }

  /// Those kept for [chatId], once; but every window that shows it asks then, so the
  /// others have a moment to.
  List<TerminalServerInfo>? _takeLate(String chatId) {
    final kept = _lateServers[chatId];
    if (kept == null || !kept.account.isCurrent) return null;
    if (!kept.taken) _keepLate(chatId, kept.account, kept.servers, taken: true);
    return kept.servers;
  }

  /// The machine that the saved chat [chatId] is held to: a coding agent's own,
  /// wherever the chat is, as its turns run there ([terminalIdForModelRequest]), or
  /// else its folder's. Null where neither is, and where the account can't use the
  /// folder's: the terminal chosen for chats counts then. A chat that can't be read
  /// is `unread`, and so is one whose folder can't be: it may be held to a machine,
  /// so no other may be taken for it.
  ///
  /// `own` where the chat itself says which it is on ([terminalSaidBy]), with no `id`
  /// for none.
  Future<({String? id, bool unread, bool own})> fixedMachineOf(
    String chatId,
  ) async {
    if (!isSavedTerminalChatScopeId(chatId)) {
      return (id: null, unread: false, own: false);
    }
    final account = AccountScope.capture(_container);
    final read = await _conversation(chatId);
    if (read.unread) return (id: null, unread: true, own: false);
    final folder = await _folderMachine(
      read.chat?.folderId,
      account,
      chatId: chatId,
      settles: true,
    );
    // An agent has its conversation to itself: no other chat can be one's.
    final saved = read.chat?.model;
    final agents =
        folder.machine != null ||
            folder.unread ||
            isTerminalAgentModelId(saved)
        ? await _agentTerminalIn(chatId, saved: saved)
        : null;
    final held = agents ?? folder.machine?.selectionId;
    final own = held == null && folder.machine == null && !folder.unread
        ? _saidBy(read.chat)
        : null;
    return (
      id: account.isCurrent ? held ?? own?.id : null,
      unread: agents == null && folder.unread,
      own: account.isCurrent && own != null,
    );
  }

  ({String? id})? _saidBy(Conversation? chat) =>
      terminalSaidBy(_container.read(chatTerminalPicksProvider), chat);

  /// The terminal the saved [chat] is on where each has its own: what it says itself,
  /// if it may use that, else the one chosen for chats. Null where that is everyone's.
  Future<({String? id})?> _terminalOfChat(
    String chatId,
    Conversation? chat,
  ) async {
    if (chat == null ||
        !isSavedTerminalChatScopeId(chatId) ||
        !_container.read(chatsHaveTheirOwnTerminalProvider)) {
      return null;
    }
    final own = _saidBy(chat);
    if (own == null) return (id: selectedTerminalIdForChat(_container.read));
    if (own.id == null) return own;
    final account = AccountScope.capture(_container);
    // Its window hears no news before it is answered: it has to have what came for
    // another question meanwhile.
    List<TerminalServerInfo>? servers;
    int? gaveUp;
    servers =
        _takeLate(chatId) ??
        await _serversIn(
          chatId,
          late: (listed) {
            final told = _lateTold[chatId] ?? 0;
            if (!account.isCurrent ||
                servers != null ||
                gaveUp != null && gaveUp <= told) {
              return;
            }
            _lateTold[chatId] = _gaveUp;
            _keepLate(chatId, account, listed);
            _terminalKnown?.call(chatId);
          },
        ) ??
        _takeLate(chatId);
    if (servers == null) gaveUp = ++_gaveUp;
    return terminalAsListed(
      own.id!,
      servers,
      picked: _container.read(chatTerminalPicksProvider).containsKey(chat.id),
    );
  }

  /// The one of their own that the account's settings switch on, for a saved chat
  /// with none chosen: it goes with every message ([pickedTerminalServer]).
  Future<String?> _switchedOn() async => pickedTerminalServer(
    [...terminalsForChat(_container.read, await _serversIn(null) ?? const [])],
    null,
    letGo: _container.read(terminalPicksProvider),
  )?.selectionId;

  /// The terminal of the coding agent that a turn in [chatId] runs with, if any:
  /// while that can't be said, of the one the chat was [saved] with.
  Future<String?> _agentTerminalIn(String chatId, {String? saved}) async {
    String? model;
    try {
      model = await _modelNow?.call(chatId);
    } on Object {
      model = saved;
    }
    return parseTerminalAgentModelId(model)?.terminalId;
  }

  /// Whether a voice call may start with [model]: the core's admission, as
  /// the phone's launcher reads it. Hermes' secrets load at start; a Hermes
  /// model waits for them (as the launcher does) rather than reading
  /// "still loading" as "no".
  /// The enabled personal tool servers of the signed-in account, when it
  /// may use them; none while its list cannot be read.
  ///
  /// Access is read as Personal Connections reads it
  /// ([readPersonalConnectionsAccess]), refreshing a config cached before
  /// sign-in once; [account] is required after that wait.
  Future<List<ToolSummary>> _personalToolServers(AccountScope account) async {
    final access = await readPersonalConnectionsAccess(_container);
    account.require('the personal tool servers are offered');
    if (!access.available) return const <ToolSummary>[];
    try {
      final snapshot = await readSettled(
        _container,
        personalConnectionsProvider.future,
      );
      if (snapshot == null) return const <ToolSummary>[];
      return <ToolSummary>[
        for (final entry in snapshot.toolServers)
          if (entry.enabled)
            ToolSummary(
              id: personalToolServerSelectionId(entry.list, entry.index),
              name: entry.displayName,
              description: personalToolServerSubtitle(entry.raw, entry.url),
            ),
      ];
    } on Object catch (error) {
      DebugLogger.error(
        'personal-tools-failed',
        scope: 'daemon/composer',
        error: error,
      );
      return const <ToolSummary>[];
    }
  }

  /// Whether the Hermes connection in use takes files, once a Desktop
  /// Gateway has said so. Only a Hermes model's options [wait] for it: any
  /// other chat answers with what the gateway said so far and asks it
  /// meanwhile, for the next answer (an `@` Hermes agent asks again).
  /// The Hermes connection in use, as its client is built from: another
  /// generation or another saved connection is another gateway.
  Object? _hermesConnection() {
    try {
      final config = _container.read(hermesConfigProvider);
      return (
        _container.read(hermesConnectionGenerationProvider),
        config.connectionId,
        config.baseUrl,
        config.mode,
      );
    } on Object {
      return null;
    }
  }

  Future<bool?> _hermesGatewayTakesFiles({required bool wait}) async {
    if (_container.read(hermesConfigProvider).mode !=
        HermesBackendMode.desktopGateway) {
      return false;
    }
    if (!wait) {
      unawaited(_settle(hermesCapabilitiesProvider.future));
      return hermesGatewayTakesFiles(_container.read);
    }
    // The answer awaited, not the provider's state after it: a session
    // reporting the contract asks the gateway again meanwhile.
    final capabilities = await _settle(hermesCapabilitiesProvider.future);
    final takes = hermesConnectionTakesFiles(
      _container.read(hermesConfigProvider),
      capabilities is HermesCapabilities ? capabilities : null,
    );
    // The gateway could not say: its discovery runs again when it is next
    // asked, rather than the fallback it gave being kept.
    if (takes == null) _container.invalidate(hermesCapabilitiesProvider);
    return takes;
  }

  Future<bool> _voiceCallAdmitted(Model? model) async {
    if (model != null && isHermesModel(model)) {
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (_container.read(hermesSecretsLoadingProvider) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
    try {
      return voiceCallEligibilityFor(_container.read, model).canStart;
    } on Object catch (error) {
      DebugLogger.error(
        'voice-call-admission-failed',
        scope: 'daemon/composer',
        error: error,
      );
      return false;
    }
  }

  /// The server's users and channels matching [query], for `@`.
  Future<MentionList> mentions(String query) async {
    final account = AccountScope.capture(_container);
    final api = _container.read(apiServiceProvider);
    if (api == null) return const MentionList();
    final q = query.trim().toLowerCase();
    var users = const <MentionTarget>[];
    var channels = const <MentionTarget>[];
    final failures = ComposerSearchFailures(api);
    await Future.wait<void>(<Future<void>>[
      () async {
        try {
          final page = await api.searchWorkspaceUsers(q);
          users = <MentionTarget>[
            for (final user in page.items.take(_mentionsPerKind))
              MentionTarget(id: user.id, name: user.name, detail: user.email),
          ];
        } on Object catch (error, stack) {
          await failures.add(error, stack);
          DebugLogger.error(
            'users-failed',
            scope: 'daemon/composer',
            error: error,
          );
        }
      }(),
      () async {
        try {
          final (rows, _) = await api.getChannels();
          channels = <MentionTarget>[
            for (final row in rows)
              if ('${row['id'] ?? ''}'.isNotEmpty &&
                  '${row['name'] ?? ''}'.toLowerCase().contains(q))
                MentionTarget(
                  id: '${row['id']}',
                  name: '${row['name']}',
                  detail: _text(row['description']),
                ),
          ].take(_mentionsPerKind).toList();
        } on Object catch (error, stack) {
          await failures.add(error, stack);
          DebugLogger.error(
            'channels-failed',
            scope: 'daemon/composer',
            error: error,
          );
        }
      }(),
    ]);
    account.require('the mentions are answered');
    failures.throwUnless(found: users.isNotEmpty || channels.isNotEmpty);
    return MentionList(users: users, channels: channels);
  }

  static const int _mentionsPerKind = 4;

  /// Open WebUI skills matching [query], for `$`: the server's, or with
  /// [onTerminalOf] those on that chat's terminal.
  Future<SkillList> skills(
    String query, {
    ComposerOptionsQuery? onTerminalOf,
  }) async {
    final account = AccountScope.capture(_container);
    final api = _container.read(apiServiceProvider);
    if (api == null) return const SkillList();
    final skills = onTerminalOf == null
        ? await searchComposerSkills(api, query: query.trim())
        : await searchTerminalSkills(
            _container.read,
            query: query,
            machine: () => _terminalOf(onTerminalOf, account),
          );
    account.require('the skills are answered');
    return SkillList(
      items: <SkillSummary>[
        for (final skill in skills)
          SkillSummary(
            id: skill.id,
            name: skill.name,
            description: _text(skill.description),
            onTerminal: isTerminalSkill(skill),
          ),
      ],
    );
  }

  /// The machine the next turn of [chat] runs on, by the turns' own rule
  /// ([terminalIdForModelRequest]), with the one that the chat's folder fixes in
  /// place of the account's selection. Null for none, for one the chat can't
  /// use, and where the chat or its model isn't known.
  Future<SkillsMachine?> _terminalOf(
    ComposerOptionsQuery chat,
    AccountScope account,
  ) async {
    final service = _container.read(terminalServiceProvider);
    if (service == null) return null;
    final chatId = chat.chatId;
    final scope = chatId ?? terminalPageScopeId;
    final saved = chatId == null ? null : await _conversation(chatId);
    if (saved?.unread ?? false) return null;
    var model = await _modelIn(chat, saved?.chat);
    var named = chat.modelId;
    if (model == null && named == null && chatId != null) {
      // The chat shows none, but a turn in it still runs.
      named = await _modelNow?.call(chatId);
      if (named != null) model = await _shownModel(named);
    }
    // Not found, [_shownModel] answers with another.
    if (named != null && model?.id != named) return null;
    // Sent as plain text, the skill would do nothing.
    if (!mentionsGoAsMarkup(model)) return null;
    final servers = [
      for (final server in await service.getAvailableServers())
        if (server.isAvailableForChatScope(scope)) server.forModel(model?.id),
    ];
    final folder = isTerminalAgentModel(model)
        ? null
        : await _folderMachine(
            saved == null ? chat.folderId : saved.chat?.folderId,
            account,
            servers: servers,
            settles: true,
          );
    if (folder?.unread ?? false) return null;
    final fixed = folder?.machine;
    final own = fixed == null ? _saidBy(saved?.chat) : null;
    final id = terminalIdForModelRequest(
      model,
      selectedTerminalId: fixed != null
          ? fixed.selectionId
          : own != null
          ? own.id
          : selectedTerminalIdForChat(_container.read),
    );
    if (id == null || !account.isCurrent) return null;
    final server = servers.where((server) => server.isNamed(id)).firstOrNull;
    if (server == null || server.needsModel) return null;
    return (server: server, scope: scope);
  }

  /// Notes, knowledge bases and knowledge files matching [query], for `#`:
  /// the core's searches and its four of each. A row with no name of its
  /// own comes with an empty one, which the window names in its language.
  Future<ContextSuggestions> context(String query) async {
    final scope = AccountScope.capture(_container);
    final api = _container.read(apiServiceProvider);
    if (api == null) return const ContextSuggestions();
    final notes = _container.read(notesFeatureEnabledProvider);
    final account = _container.read(openWebUiAuthSessionEpochProvider);
    final rows = await searchComposerContext(
      api,
      query: query.trim(),
      includeNotes: notes,
      // As mobile: a server that refuses notes stops being asked for them,
      // the account that asked only.
      onNotesForbidden: () {
        if (!identical(
          account,
          _container.read(openWebUiAuthSessionEpochProvider),
        )) {
          return;
        }
        _container.read(notesFeatureEnabledProvider.notifier).setEnabled(false);
      },
    );
    scope.require('the context suggestions are answered');
    final suggestions = buildComposerContextSuggestions(
      notes: rows.notes,
      bases: rows.bases,
      files: rows.files,
      untitledLabel: '',
      knowledgeBaseLabel: '',
      fileLabel: '',
    );
    return ContextSuggestions(
      items: <ContextSuggestion>[
        for (final s in suggestions)
          ContextSuggestion(
            kind: switch (s.type) {
              ComposerContextSuggestionType.note => ContextSuggestionKind.note,
              ComposerContextSuggestionType.knowledgeBase =>
                ContextSuggestionKind.knowledgeBase,
              ComposerContextSuggestionType.knowledgeFile =>
                ContextSuggestionKind.knowledgeFile,
            },
            id: s.id,
            name: s.displayName,
            subtitle: s.subtitle,
            collectionName: s.collectionName,
          ),
      ],
    );
  }

  /// A web page's readable text or a YouTube video's transcript, read by the
  /// server, as mobile's Web Page dialog attaches it.
  Future<FetchedUrl> fetchUrl(String url) async {
    final account = AccountScope.capture(_container);
    final api = _container.read(apiServiceProvider);
    final trimmed = url.trim();
    if (!isFetchableUrl(trimmed)) return const FetchedUrl(error: 'invalidUrl');
    if (api == null) return const FetchedUrl(error: 'failed');
    try {
      final page = await readUrlContext(api, trimmed);
      account.require('the web page is answered');
      if (page.content.isEmpty) return const FetchedUrl(error: 'noContent');
      return FetchedUrl(
        attachment: ContextAttachmentDto(
          id: const Uuid().v4(),
          kind: page.youtube
              ? ContextAttachmentKind.youtube
              : ContextAttachmentKind.web,
          name: page.displayName,
          url: page.url,
          content: page.content,
          collectionName: page.collectionName,
        ),
      );
    } on RpcError {
      rethrow;
    } on Object catch (error) {
      DebugLogger.error(
        'fetch-url-failed',
        scope: 'daemon/composer',
        error: error,
      );
      return const FetchedUrl(error: 'failed');
    }
  }

  /// Shortcuts' Send Link to Conduit (`intents.sendLink`): what the server
  /// reads from [url], as [fetchUrl] reads it for Web Page, and whether it
  /// is a YouTube video, so the app words the new chat's message as the
  /// phone does ("this video" or "this page").
  ///
  /// Read for the account in charge when it was asked: never handed back
  /// once another one took charge meanwhile (the app would open it in that
  /// account's new chat).
  Future<IntentLinkResult> sendLink(String url) async {
    final scope = AccountScope.capture(_container);
    final trimmed = url.trim();
    final fetched = await fetchUrl(trimmed);
    scope.require('intents.sendLink answered');
    return IntentLinkResult(
      url: trimmed,
      youtube: isYoutubeUrl(trimmed),
      attachment: fetched.attachment,
      error: fetched.error,
    );
  }

  /// The account's files on the server, newest first, matching [query]:
  /// what mobile's server-file picker lists.
  Future<ServerFileList> serverFiles(String query) async {
    final account = AccountScope.capture(_container);
    if (_container.read(apiServiceProvider) == null) {
      return const ServerFileList();
    }
    final q = query.trim();
    final List<FileInfo> files;
    if (q.isEmpty) {
      _container.invalidate(userFilesProvider);
      files = await readFirstAnswer(_container, userFilesProvider);
    } else {
      files = await readFirstAnswer(_container, searchUserFilesProvider(q));
    }
    account.require('the server files are answered');
    final sorted = List<FileInfo>.of(files)
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return ServerFileList(
      items: <ServerFile>[
        for (final file in sorted)
          ServerFile(
            id: file.id,
            name: file.displayName,
            size: file.size,
            contentType: file.mimeType.isEmpty ? null : file.mimeType,
            updatedAtMs: file.updatedAt.millisecondsSinceEpoch,
          ),
      ],
    );
  }

  static String? _text(Object? value) {
    final text = value?.toString().trim();
    return text == null || text.isEmpty ? null : text;
  }

  /// A picker pages independently of Workspace's current view and filters.
  /// The `#` menu keeps its unpaged search.
  Future<KnowledgeList> knowledge(String query, {int? page}) async {
    final api = _container.read(apiServiceProvider);
    if (page != null && page < 1) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'knowledge pages start at one',
      );
    }
    if (api == null) return const KnowledgeList();
    final account = AccountScope.capture(_container);
    if (page != null) {
      final result = await api.getWorkspaceKnowledge(
        query: query.trim(),
        page: page,
      );
      account.require('the knowledge page is answered');
      return KnowledgeList(
        total: result.total,
        items: [
          for (final item in result.items)
            KnowledgeSummary(
              id: item.id,
              name: item.name,
              description: item.description.trim().isEmpty
                  ? null
                  : item.description,
            ),
        ],
      );
    }
    final rows = await api.searchKnowledgeBases(query: query.trim());
    account.require('the knowledge bases are answered');
    return KnowledgeList(
      items: <KnowledgeSummary>[
        for (final row in rows)
          if (row['id'] != null)
            KnowledgeSummary(
              id: '${row['id']}',
              name: '${row['name'] ?? row['id']}',
              description:
                  (row['description'] as String?)?.trim().isEmpty ?? true
                  ? null
                  : row['description'] as String,
            ),
      ],
    );
  }

  /// Waits for a source, and lets it fail. The availability rules have
  /// their own answer for a source that errored, and that answer is the
  /// one to use.
  Future<Object?> _settle<T>(ProviderListenable<Future<T>> provider) =>
      readSettled<T>(
        _container,
        provider,
      ).then<Object?>((value) => value, onError: (Object _) => null);
}
