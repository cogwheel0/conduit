import 'dart:async';

import 'package:collection/collection.dart' show ListEquality;
import 'package:conduit_core/features/chat/models/model_selector_layout.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show chatPickerModels, modelForId;
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart'
    show chatConnectionNotesProvider;

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        FindingModel,
        NoModel,
        OpenWebUiChatSettingsException,
        UsesModel,
        agentTerminalGone,
        captureOpenWebUiReasoningPickTargetFor,
        chatModelOf,
        chatOwnsSelection,
        comparisonOffers,
        maxModelQuestions,
        modelControlChoicesProvider,
        modelControlStates,
        chatPicksElsewhereProvider,
        hermesNameElsewhere,
        noteModelPicked,
        persistOpenWebUiReasoningPick,
        reasoningEffortSentTo,
        resolveTerminalAgentModel,
        terminalAgentModelsIn,
        terminalAgentScopeFor,
        terminalAgentSelectionGuardProvider;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show
        ChatBackendNotReady,
        chatBackendNotReady,
        openWebUiSignedIn,
        whyModelIsGone;
import 'package:conduit_core/features/chat/services/chat_model_service.dart'
    show ModelService;
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart'
    show DirectConnectionProfile, kOllamaAdapterKey;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directConnectionProfilesProvider, directModelRegistryProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show
        DirectModelSource,
        directBindingOf,
        isAppleFoundationModel,
        isLocallyMintedDirectModel;
import 'package:conduit_core/features/direct_connections/services/model_logo_catalog.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        HermesConfigController,
        hermesConfigProvider,
        hermesConnectionsProvider,
        hermesFastTierSelectionProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatSessionHandleProvider;
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show isLibreChatModel, libreChatModelSection;
import 'package:conduit_core/features/settings_pages/chats_settings_pages.dart'
    show showImageGenerationModel;
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart'
    show HalfReadTerminalServers, TerminalServerInfo;
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart'
    show
        terminalAvailableServersProvider,
        terminalServiceProvider,
        terminalSessionScopeIdProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedTerminalIdProvider;
import 'package:conduit_core/models/model_controls.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart'
    show currentPreferenceAccountId;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show primaryAccountKindProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/tether/tether_devices.dart';
import 'package:conduit_core/features/tether/tether_offers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'answer_names.dart';
import 'chat_settings_service.dart'
    show TemporaryChatAccess, chatSettingsAccess, chatSettingsFailure;
import 'event_bus.dart';
import 'hermes_service.dart' show hermesSessionOf;
import 'model_refusals.dart';
import 'settled.dart';
import 'stored_chat.dart';
import 'tool_sign_in_watch.dart';

part 'models_service_current.dart';
part 'models_service_effort.dart';
part 'models_service_summary.dart';
part 'models_service_unread.dart';

/// How long [currentModel] waits for the account's default to resolve.
///
/// Resolving reads the user's settings from the server. A server out of
/// reach is retried for much longer than a window should wait for its model
/// list, so past this the answer is "nothing chosen yet".
const _defaultModelWait = Duration(seconds: 5);

/// How long `models.list` waits for the account's pins to load.
const _listSettingsWait = Duration(milliseconds: 1500);

/// The section the picker's layout files coding agents under; the window
/// draws them from [ModelList.agents] under its own heading.
const _agentsSection = (label: '\u0000agents', order: 1 << 20);

/// What [ModelsService._resolve] decides a chat's model from, read with no
/// wait between: the chat's pick record, the account's selection, the
/// model list, the stored chat (the model it was saved with), the
/// account's default model, and the selected terminal and the terminal
/// list New Chat's coding agent was checked against.
typedef _ModelInputs = ({
  _Pick? pick,
  core.Model? selected,
  List<core.Model>? listed,
  Conversation? chat,
  String? defaultId,
  String? terminal,
  Object? terminals,
});

/// [ModelsService._resolve]'s answer: the model the chat shows, the model
/// id an unnamed turn runs on, and what it was decided with.
typedef _Resolved = ({
  core.Model? shown,
  String? runs,

  /// Why a turn has none to run on, where that is known.
  RpcError? refusal,
  _Pick? record,
  List<core.Model> listed,
  Conversation? conversation,
});

/// Implements `models.*` over the core's model providers.
final class ModelsService {
  ModelsService(
    this._container, {
    EventBus? events,
    this._temporary,
    this._scopeOf,
    this._hermesElsewhere,
    this._windowsPickModels = false,
    this._timer = Timer.new,
  }) : _events = events {
    _container.read(chatPicksElsewhereProvider).now = _picksNow;
    if (events != null) {
      _announceChanges(events);
      _followRemaps(events);
    }
  }

  final Timer Function(Duration, void Function()) _timer;

  /// The chats being read again ([_tellOnceRead]).
  final _unread = <String, ({AccountScope account, Timer timer})>{};
  final TemporaryChatAccess? _temporary;
  final ProviderContainer? Function(String chatId)? _scopeOf;

  /// The connection a Hermes session is on, where that isn't the one in use.
  final String? Function(String sessionId)? _hermesElsewhere;

  /// Per account ([AccountScope.chooser]: the server and user, the
  /// LibreChat account, whichever backend is in charge; or a demo), per chat (null:
  /// the New Chat slot), the model picked there: the one record of each
  /// chat's selection. A chat with no pick of its own has the account's
  /// default (never an agent picked for another chat); another account
  /// never sees it.
  final Map<Object, Map<String?, _Pick>> _picks =
      <Object, Map<String?, _Pick>>{};

  /// The revision of the newest change to any pick, for the whole process:
  /// every change (a pick made, New Chat's taken by a send, a pick moved
  /// with its chat) takes the next one, and it never goes back, so no
  /// answer for a chat or New Chat ever reports an older revision than one
  /// it reported before.
  int _revision = 0;

  /// The picks of [account].
  Map<String?, _Pick> _picksOf(AccountScope account) =>
      _picks.putIfAbsent(account.chooser, () => <String?, _Pick>{});

  /// The model picked by hand in the chat [chatId], if one is.
  core.Model? pickedIn(String chatId) =>
      _picksOf(AccountScope.capture(_container))[_now(chatId)]?.model;

  /// The slot of a temporary new chat's pick: its own, never New Chat's
  /// (both have no chat yet). No chat id is ever this.
  static const _temporaryNewChat = '\u0000temporary';

  /// Where [chatId]'s pick is kept: the chat's own slot, else New Chat's
  /// (null), else -- a [temporary] new chat -- the temporary one's.
  String? _slotOf(String? chatId, {bool temporary = false}) =>
      chatId == null && temporary ? _temporaryNewChat : _now(chatId);

  /// Chat ids that moved (`route.remap`), old to new.
  final Map<String, String> _moved = <String, String>{};

  /// [chatId] as it is now, after every move: a pick asked under a chat's
  /// old id lands on its new one.
  String? _now(String? chatId) {
    var id = chatId;
    for (var hops = 0; id != null && hops < 8; hops++) {
      final next = _moved[id];
      if (next == null) break;
      id = next;
    }
    return id;
  }

  /// New Chat's coding agent for [account], checked as it is read against
  /// the terminals now, by the rule the account's own selection follows
  /// (the core's [agentTerminalGone]): a new chat runs on the terminal
  /// selected, so the agent goes once another terminal or none is selected,
  /// or once the server confirms its terminal is gone. Its slot is cleared
  /// then, at the next revision, and every window showing New Chat lists it
  /// again. A chat's own agent stays: it runs on its own terminal.
  ///
  /// Every reader of New Chat's pick checks through this, and it refuses
  /// ([AccountScope.require]) once another account is in charge, before the
  /// check and after its wait: the pick is [account]'s, and the request
  /// would otherwise answer the next account with it.
  ///
  /// A [temporary] new chat's pick, in its own slot ([_slotOf]), is checked
  /// the same way.
  Future<void> _checkNewChat(
    AccountScope account, {
    bool temporary = false,
  }) async {
    account.require("New Chat's coding agent is checked");
    final slot = _slotOf(null, temporary: temporary);
    final pick = _picksOf(account)[slot];
    final agent = pick?.model;
    if (pick == null || terminalAgentTerminalId(agent) == null) return;
    final gone = await _agentGone(agent);
    account.require("New Chat's coding agent is checked");
    if (!gone) return;
    // Gone for every send that took this pick, though a newer one may have
    // taken its place in the slot meanwhile.
    pick.gone = true;
    final picks = _picksOf(account);
    if (!identical(picks[slot], pick)) return;
    picks[slot] = _Pick(null, ++_revision);
    _announce();
  }

  /// Whether a new chat can't run on [agent] now ([agentTerminalGone]).
  Future<bool> _agentGone(core.Model? agent) async =>
      await agentTerminalGone(
        agent,
        selected: (id: _container.read(selectedTerminalIdProvider)),
        listed: _container.read(terminalAvailableServersProvider),
        service: _container.read(terminalServiceProvider),
        scope: _container.read(terminalSessionScopeIdProvider),
      ) ||
      // Another terminal, or none, chosen while the server was read.
      await agentTerminalGone(
        agent,
        selected: (id: _container.read(selectedTerminalIdProvider)),
      );

  /// A chat's id moved (`route.remap`): its pick moves with it, unless a
  /// newer one was already made under the new id.
  void _followRemaps(EventBus events) {
    _untap = events.tap((event, _, payload) {
      if (event != ConduitEvents.routeRemap) return;
      final remap = RouteRemap.fromJson(payload);
      _moved[remap.fromId] = remap.toId;
      for (final picks in _picks.values) {
        final pick = picks.remove(remap.fromId);
        if (pick != null) _land(picks, remap.toId, pick);
      }
    });
  }

  /// [pick]'s model as [chatId]'s in [picks], at the next revision, unless
  /// a pick made after [pick] is there.
  void _land(Map<String?, _Pick> picks, String chatId, _Pick pick) {
    final there = picks[_now(chatId)];
    if (there != null && there.revision > pick.revision) return;
    picks[_now(chatId)] = _Pick(pick.model, ++_revision, idOnly: pick.idOnly);
  }

  /// A turn is about to be sent from [fromChat] (null: from New Chat, or
  /// from a [temporary] new chat, whose pick is its own): what its landing
  /// may move, captured before any wait (a pick made while the turn waits
  /// is not its), then, from a new chat, that pick checked against the
  /// terminals ([_checkNewChat]) whether or not the turn names a model: an
  /// agent whose terminal went is not carried to the chat it makes. [picked] is
  /// what the turn says of its box ([SendTurn.picked]).
  Future<ModelSend> sending(
    String? fromChat, {
    bool temporary = false,
    String? picked,
  }) async {
    final account = AccountScope.capture(_container);
    final slot = _slotOf(fromChat, temporary: temporary);
    final send = ModelSend._(
      account,
      fromChat,
      slot,
      fromChat == null ? _picksOf(account)[slot] : null,
      _revision,
    );
    if (fromChat != null) return send;
    send._saidPicked = picked;
    await _checkNewChat(account, temporary: temporary);
    if (send._slot case _Pick(gone: true, :final model?)) send._gone = model.id;
    if (picked == null || send._slot?.model?.id == picked) return send;
    // What waits in the slot is another box's, and stays there.
    send._slot = null;
    if (picked.isEmpty) return send;
    // Another box's pick took the place of this one's.
    if (!isTerminalAgentModelId(picked)) {
      send._picked = await _model(picked);
    } else if (await _agentGone(_agentById(picked))) {
      send._gone = picked;
    } else {
      send._picked = _agentById(picked);
    }
    account.require("the box's pick is read");
    return send;
  }

  /// A coding agent known by its id alone.
  static core.Model _agentById(String id) =>
      core.Model(id: id, name: terminalAgentDisplayName(id) ?? id);
  static core.Model? _named(String? id) => id == null ? null : _agentById(id);

  /// [send] was admitted and went to [toChat], with [model].
  ///
  /// A turn in a chat that exists changes no pick: a pick is made by
  /// `models.select` alone, and a send that lands after a later one would
  /// otherwise take it back. A turn from New Chat makes the chat: New
  /// Chat's pick, of any kind, as it was when the turn was sent, is that
  /// chat's now (whatever model the first message went to for itself
  /// alone, with `@`), and leaves New Chat unless New Chat was picked again
  /// meanwhile. A coding agent the turn named with none picked is the
  /// chat's too, known by its id alone. A coding agent found gone since
  /// ([_checkNewChat]) is not: the turn ran without it. Either lands only
  /// where no newer pick was made, and only
  /// while the account the turn was sent under is still the one in charge,
  /// with nothing changed in between: otherwise nothing is written.
  void sent(ModelSend send, {required String toChat, String? model}) {
    if (send._fromChat != null || !send._account.isCurrent) return;
    final picks = _picksOf(send._account);
    final slot = send._slot;
    // New Chat's pick (a temporary new chat's, from its own slot), taken: a
    // record with no model, at the next revision, and every window showing
    // New Chat (Quick Ask too) lists it again.
    if (slot != null && picks[send._slotKey]?.revision == slot.revision) {
      picks[send._slotKey] = _Pick(null, ++_revision);
      _announce();
    }
    final taken = slot == null || slot.gone ? send._picked : slot.model;
    if (send._isTemporary && isTerminalAgentModel(taken ?? _named(model))) {
      return;
    }
    final made = taken != null
        // A coding agent New Chat picked, as New Chat's terminal offered it:
        // the chat knows it by its id alone, its controls asked of its own.
        ? _Pick(
            taken,
            slot?.revision ?? send._revision,
            idOnly: isTerminalAgentModelId(taken.id),
          )
        : model != send._gone && isTerminalAgentModel(_named(model))
        ? _Pick(_named(model)!, send._revision, idOnly: true)
        : null;
    if (made == null) return;
    _land(picks, toChat, made);
    if (!send._isTemporary) _notePick(send._account, toChat, made.model!);
  }

  final ProviderContainer _container;

  /// Whether New Chat's own pick is kept here. Over an app's container it is the
  /// account's selection, which the app keeps to its order itself.
  final bool _windowsPickModels;

  /// Where `models.changed` goes (none in some tests).
  final EventBus? _events;

  /// Whether a pick is being made ([_picked]): it announces itself once,
  /// so the listeners its changes fire stay quiet.
  bool _picking = false;

  /// What [_announceChanges] holds, and the remap tap.
  final List<ProviderSubscription<Object?>> _watches =
      <ProviderSubscription<Object?>>[];
  void Function()? _untap;
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    _stopReadingAgain();
    for (final watch in _watches) {
      watch.close();
    }
    _watches.clear();
    _untap?.call();
    _untap = null;
  }

  void _announce() {
    if (_picking || _disposed) return;
    _events?.emit(ConduitEventSpecs.modelsChanged, null);
  }

  /// Publishes `models.changed` for catalog, image setting and selection changes.
  ///
  /// A direct connection's models are discovered after it is saved, over
  /// the network, so the list a window fetched straight after saving did
  /// not have them yet -- and nothing told it to look again. A new Default
  /// Model in Settings changes the selection a moment after it is saved
  /// (the core's `defaultModelSettingSelectionProvider`, kept alive here as
  /// mobile keeps it), and the composers show it.
  void _announceChanges(EventBus events) {
    _watches.addAll(<ProviderSubscription<Object?>>[
      _container.listen<void>(defaultModelSettingSelectionProvider, (_, _) {}),
      // As mobile keeps it, so that it is worked out anew with each list: a
      // model that stood in goes once the server has some.
      _container.listen<AsyncValue<core.Model?>>(
        defaultModelProvider,
        (_, _) {},
        onError: (_, _) {},
      ),
      // As mobile keeps them: a coding agent goes when its terminal is
      // turned off, and a control's pick the model no longer offers is
      // cleared.
      _container.listen<void>(terminalAgentSelectionGuardProvider, (_, _) {}),
      _container.listen<AsyncValue<ModelControlChoices>>(
        modelControlChoicesProvider,
        (_, _) {},
      ),
      _container.listen<core.Model?>(selectedModelProvider, (previous, next) {
        if (previous?.id == next?.id) return;
        _announce();
      }),
      // New Chat starts on it, whatever is selected.
      _container.listen(
        appSettingsProvider.select((settings) => settings.defaultModel),
        (_, _) => _announce(),
      ),
      // The coding agents on offer are the selected terminal's: another
      // terminal changes the list even when the model stays.
      _container.listen<String?>(selectedTerminalIdProvider, (previous, next) {
        if (previous == next) return;
        _announce();
      }),
      // A folder's machine goes by its id until the terminals are read.
      _container.listen<AsyncValue<List<TerminalServerInfo>>>(
        terminalAvailableServersProvider,
        (previous, next) {
          bool unread(AsyncValue<List<TerminalServerInfo>>? servers) =>
              servers != null &&
              (servers.hasError || servers.value is HalfReadTerminalServers);
          if (unread(previous) && next.hasValue && !unread(next)) _announce();
        },
      ),
      watchLibreChatRead(_container, _announce),
      // Which Hermes connection a chat is on.
      _container.listen(chatConnectionNotesProvider, (_, _) => _announce()),
      // What that one is called, and which is in use.
      _container.listen(
        hermesConnectionsProvider.select(
          (all) => [
            for (final it in all)
              (it.id, it.name, HermesConfigController.connectionIdentityFor(it)),
          ].join(),
        ),
        (_, _) => _announce(),
      ),
      _container.listen(
        hermesConfigProvider.select((it) => (it.enabled, it.connectionId)),
        (_, _) => _announce(),
      ),
      // A Tether device changed what it offers, its models read again.
      _container.listen<int>(tetherDevicesProvider, (_, _) => _announce()),
      watchToolSignIns(_container, _announce),
      // What the composers offer beside the model: the server's answers may
      // come after a window has asked for its options.
      for (final switchedOn in [
        openWebUiImageGenerationSwitchedOnProvider,
        openWebUiWebSearchSwitchedOnProvider,
        openWebUiCallsSwitchedOnProvider,
        openWebUiDictationSwitchedOnProvider,
        openWebUiAttachingSwitchedOnProvider,
        openWebUiWebPagesSwitchedOnProvider,
        openWebUiComparisonSwitchedOnProvider,
      ])
        _container.listen<bool>(switchedOn, (_, _) => _announce()),
    ]);
    _watches.addAll(
      watchAnswerNames(_container, () {
        if (!_disposed) events.emit(ConduitEventSpecs.modelsRenamed, null);
      }),
    );
    List<core.Model>? last;
    var none = false;
    _watches.add(
      _container.listen<AsyncValue<List<core.Model>>>(modelsProvider, (
        _,
        next,
      ) {
        final models = next.value;
        if (models == null) return;
        final previous = last;
        last = models;
        // Whether the server has none decides the default where the list of
        // the other models stays the same.
        final hasNone = _container
            .read(modelsProvider.notifier)
            .openWebUiHasNone;
        final changed = none != hasNone;
        none = hasNone;
        // What a model can do counts too: the windows' menus offer it.
        if (previous != null &&
            (changed ||
                !const ListEquality<core.Model>().equals(previous, models))) {
          _announce();
        }
      }, fireImmediately: true),
    );
  }

  /// The models on offer.
  ///
  /// When the server cannot be reached, the refresh behind the cached list
  /// fails, and the core keeps that list beside the error, as mobile shows
  /// it. The composer offers that list too, instead of no models at all.
  /// The failure is the answer only when there is no list.
  Future<List<core.Model>> _models() async {
    try {
      return await readSettled(_container, modelsProvider.future);
    } on Object catch (error) {
      final last = _container.read(modelsProvider).value;
      if (last == null) rethrow;
      DebugLogger.warning(
        'models-stale',
        scope: 'daemon/models',
        data: <String, Object?>{'count': last.length, 'error': '$error'},
      );
      return last;
    }
  }

  /// `models.refresh`: read behind the list shown, and [_announce] tells what
  /// changed. The answer waits only where [RefreshModels.wait] says so.
  Future<void> refresh(RefreshModels request) async =>
      request.wait ? _readForNewChat() : unawaited(_readListAgain(request.asked));

  /// Numbers each model pick: a pick writes only while it is the newest.
  int _pickTickets = 0;

  /// How long Switch waits for the agent's own terminal to answer.
  static const Duration _agentLookupWait = Duration(seconds: 3);

  /// One account's list: started again once if the account (or its
  /// signed-in user) changes while it is put together, and refused if it
  /// changes again, so no list mixes one account's models with the next's
  /// selection and pins.
  Future<ModelList> list([
    ModelListQuery query = const ModelListQuery(),
  ]) async {
    for (var attempt = 0; ; attempt++) {
      final session = _container.read(openWebUiAuthSessionEpochProvider);
      final accountId = currentPreferenceAccountId();
      final ModelList list;
      try {
        list = await _list(query);
      } on RpcError catch (error) {
        // A list that names no chat is put together again for the next
        // account, once; a chat's own list is refused (below).
        if (error.code == ConduitErrorCodes.sessionExpired &&
            attempt == 0 &&
            query.chatId == null) {
          continue;
        }
        rethrow;
      }
      if (identical(
            session,
            _container.read(openWebUiAuthSessionEpochProvider),
          ) &&
          accountId == currentPreferenceAccountId()) {
        return list;
      }
      // A chat is the account's that asked: never listed again, nor looked
      // up, for the next account.
      if (attempt > 0 || query.chatId != null) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the account changed while its models were listed',
        );
      }
    }
  }

  Future<ModelList> _list(ModelListQuery query) async {
    final account = AccountScope.capture(_container);
    final chatId = query.chatId;
    await _accountSettings(wait: _listSettingsWait);
    final conversation = chatId == null
        ? null
        : await _conversation(chatId, account);
    // A named chat that could not be read is not a new chat: its agents are
    // unknown, so none is offered (an unread chat is never taken for none).
    final terminal = _container.read(selectedTerminalIdProvider);
    final found = chatId != null && conversation == null
        ? (agents: const <core.Model>[], asked: false)
        : await _agents(conversation, account, temporary: query.temporary);
    // List what is usable now. Only a send waits for LibreChat's catalog.
    final resolved = await _resolve(
      chatId,
      account,
      temporary: query.temporary,
      waitForLibreChat: false,
    );
    final profiles = await _directProfiles(_container);
    // Checked right before the answer is put together, after its last
    // wait: the account it was asked for, and the terminal its agents came
    // from, are still the ones in charge.
    account.require('the models are answered');
    // The answer's revision is the pick's it was decided from: the window
    // orders this answer against its others for the chat by it.
    // A saved chat goes on only with its own service's: as the phone's picker.
    // A Hermes session's is known by its id, and never read here.
    final models = chatId != null && hermesSessionOf(_now(chatId)!) != null
        ? resolved.listed.where((model) => !isLibreChatModel(model)).toList()
        : chatPickerModels(
            resolved.conversation ?? conversation,
            resolved.listed,
          );
    final record = resolved.record;
    final pick = record?.model;
    final selected = resolved.shown;
    final selectedId = selected?.id;
    final found2 = _container.read(selectedTerminalIdProvider) == terminal
        ? found.agents
        : const <core.Model>[];
    // The chat's agent stays on offer beside what its terminal lists now.
    final agents = [
      ...found2,
      if (selected != null &&
          isTerminalAgentModel(selected) &&
          !found2.any((agent) => agent.id == selected.id))
        selected,
    ];
    // A model the server hides from the picker but still offers (the chat's
    // saved model, or a pick or selection on one hidden since) is listed
    // for it, so the window can show and send it; the picker's layout
    // (below) leaves it out, as mobile's picker does. One it no longer
    // offers at all was never selected above.
    final hidden =
        selected != null &&
            !isTerminalAgentModel(selected) &&
            !models.any((m) => m.id == selected.id)
        ? selected
        : null;
    final summarize = _summarizer(_container, profiles: profiles);
    final plain = ModelList(
      showImageGenerationModel: showImageGenerationModel(models),
      models: [...models, ?hidden].map(summarize).toList(growable: false),
      selectedId: selectedId,
      selectedName: hermesNameElsewhere(
        _container.read,
        resolved.conversation ?? conversation ?? _hermesChatElsewhere(chatId),
        selected,
      ),
      accountUnread: accountModelsUnreadAndNoneOffered(_container.read),
      agents: agents.map(summarize).toList(growable: false),
      agentNames: _agentNames(resolved.conversation ?? conversation),
      chatAgent: _chatAgent(resolved.conversation ?? conversation, pick),
      revision: record?.revision ?? 0,
    );
    try {
      return _arranged([...models, ...agents], plain);
    } on Object catch (error) {
      // The pins and the default come from the account's settings; a list
      // without them still lets the user pick. All that may be picked is
      // named: an empty layout says that there is nothing.
      DebugLogger.warning(
        'models-unarranged',
        scope: 'daemon/models',
        data: <String, Object?>{'error': error.runtimeType.toString()},
      );
      return plain.copyWith(
        featuredIds: <String>[for (final model in models) model.id],
      );
    }
  }

  /// The account's settings (pins, default model), which the picker reads,
  /// once they arrive; a server out of reach leaves the device's copy.
  ///
  /// The list waits briefly ([_listSettingsWait]), and only for their first
  /// answer: offline it must answer with what it has. After a failure they are
  /// asked for again. That they are loading says nothing then: Riverpod's own
  /// tries stand still while nobody listens.
  Future<void> _accountSettings({Duration wait = _defaultModelWait}) async {
    try {
      if (_container.read(apiServiceProvider) == null) return;
      forgetFailure(_container, personalizationSettingsProvider);
      if (!_container.read(personalizationSettingsProvider).isLoading) return;
      await readFirstAnswer(
        _container,
        personalizationSettingsProvider,
      ).timeout(wait);
    } on Object {
      // The local pins stand in.
    }
  }

  /// `models.setPinned`: in the account's settings, as mobile's picker pins.
  Future<ModelList> setPinned(SetModelPinned request) async {
    // Pinned for the account that asked: once another is in use, its pins
    // are not changed.
    final account = AccountScope.capture(_container);
    await _accountSettings();
    account.require('the pin is made');
    final pinned = _container.read(effectivePinnedModelIdsProvider);
    if (pinned.contains(request.id) != request.pinned) {
      if (!_container.read(canTogglePinnedModelsProvider)) {
        throw const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'the account settings are not loaded yet',
        );
      }
      await _container
          .read(personalizationSettingsProvider.notifier)
          .togglePinnedModel(request.id);
    }
    // Answered for the account that pinned, right after the pin's last
    // wait: once another is in charge, its chat is never looked up (the
    // window lists its open chat again itself).
    account.require('the pin is answered');
    return _answerPick(request.chatId, account);
  }

  /// `models.options`: reasoning effort (an Ollama model's thinking level)
  /// and Hermes' Fast tier for one model.
  Future<ModelOptionsDto> options(ModelOptionsQuery query) async {
    // A coding agent is found among its terminal's, and offers none: its
    // effort is a control of its own (`models.controls`).
    final account = AccountScope.capture(_container);
    final model = await _controlled(query.modelId, query.chatId, account);
    final options = await _options(model);
    account.require('the model options are answered');
    if (model == null || !_savedOnChat(model)) return options;
    final chatId = query.chatId;
    final params = chatId == null
        ? openWebUiChatParamsFrom(query.draft)
        : (await _conversation(chatId, account))?.chatParams;
    final pick = options.reasoning.current;
    final sent = params == null
        ? pick
        : reasoningEffortSent(model, chatParams: params, pick: pick);
    return options.copyWith.reasoning(current: sent);
  }

  /// `models.setReasoningEffort`: the picker's pick. For an Open WebUI model it
  /// is first saved on the chat; a new chat's lands in the window's draft.
  Future<ModelOptionsDto> setReasoningEffort(SetReasoningEffort request) {
    Future<ModelOptionsDto> pick() => _pickEffort(request);
    final chatId = request.chatId;
    return chatId == null ? pick() : _temporary?.change(chatId, pick) ?? pick();
  }

  /// `models.setFastTier`: Hermes' Fast tier for the next turns, until the
  /// model changes (the core resets it then, as on mobile). A turn's scope
  /// takes it when the turn starts.
  Future<ModelOptionsDto> setFastTier(SetFastTier request) async {
    final account = AccountScope.capture(_container);
    final model = await _model(request.modelId);
    // One switch for the selected model: another model's request would
    // change it for the model in use.
    final selected = (await currentModel(_container))?.id;
    if (model == null ||
        model.metadata?['hermesFast'] != true ||
        model.id != selected) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'id': ?request.modelId},
        debugMessage: 'Fast tier belongs to the selected model that offers it',
      );
    }
    // Checked, written and answered with no wait between: the switch is
    // never left on for another account.
    account.require('the Fast tier is switched');
    _container.read(hermesFastTierSelectionProvider.notifier).set(request.on);
    return _optionsFor(model, selected);
  }

  bool _savedOnChat(core.Model model) =>
      !isHermesModel(model) &&
      _container.read(directModelRegistryProvider).resolve(model) == null;

  Future<ModelOptionsDto> _options(core.Model? model) async =>
      _optionsFor(model, (await currentModel(_container))?.id);

  /// [model]'s options while [selectedId] is the model in use.
  ModelOptionsDto _optionsFor(core.Model? model, String? selectedId) {
    final read = _container.read;
    final policy = reasoningEffortPolicyForModel(read, model);
    final binding = model == null
        ? null
        : read(directModelRegistryProvider).resolve(model);
    final offersFast =
        model != null &&
        model.metadata?['hermesFast'] == true &&
        model.id == selectedId;
    return ModelOptionsDto(
      modelId: model?.id,
      reasoning: ReasoningOptions(
        visible: policy.visible,
        options: policy.options,
        allowsCustom: policy.allowsCustom,
        current: reasoningEffortForModel(read, model),
        ollama: binding?.adapterKey == kOllamaAdapterKey,
      ),
      fastTier: offersFast ? read(hermesFastTierSelectionProvider) : null,
    );
  }

  /// The model [id] names (the selection for null), by the core's one rule
  /// ([modelForId]): a hidden model a chat was saved with included.
  Future<core.Model?> _model(String? id) async {
    if (id == null) return currentModel(_container);
    final account = AccountScope.capture(_container);
    // The settled list first, as before; past it, the core's rule.
    final listed = (await _models()).where((m) => m.id == id).firstOrNull;
    if (listed != null) return listed;
    try {
      return await modelForId(
        _container.read,
        id,
        isCurrent: () => account.isCurrent,
      );
    } on Object {
      return null;
    }
  }

  /// The chat [chatId], read for [account] only, or null when it can't be.
  Future<Conversation?> _conversation(
    String chatId,
    AccountScope account,
  ) async {
    account.require('the chat is read');
    // A Hermes session's chat is its gateway's: never asked of a server.
    if (hermesSessionOf(chatId) != null) return null;
    try {
      final kept = await _temporary?.read(chatId);
      if (kept != null) return kept;
      account.require('the chat is asked for');
      return await readStoredChat(_container, chatId);
    } on Object {
      return null;
    } finally {
      account.require('the chat was read');
    }
  }

  /// Picks [id] for [chatId] (null: New Chat, or a [temporary] new chat,
  /// whose pick is its own and which offers no coding agent).
  Future<ModelList> select(
    String id, {
    String? chatId,
    bool temporary = false,
  }) async {
    // The pick is made for the account it was asked under, or not at all,
    // and only while no later pick was asked (newest wins).
    final account = AccountScope.capture(_container);
    final ticket = ++_pickTickets;
    void stillTheNewest(String what) {
      account.require(what);
      if (ticket != _pickTickets) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          args: <String, String>{'reason': 'superseded'},
          debugMessage: 'a later model pick was asked',
        );
      }
    }

    if (isTerminalAgentModelId(id)) {
      final conversation = chatId == null
          ? null
          : await _conversation(chatId, account);
      if (chatId != null && conversation == null) {
        throw RpcError(
          code: ConduitErrorCodes.notFound,
          args: <String, String>{'id': chatId},
          debugMessage: 'no chat $chatId to pick a coding agent for',
        );
      }
      final agent =
          (await _agents(
            conversation,
            account,
            temporary: temporary,
          )).agents.where((candidate) => candidate.id == id).firstOrNull ??
          // Switch: the chat's own agent, asked of its own terminal (picking
          // it selects that terminal), whichever terminal is selected now.
          (conversation?.model == id ? await _onItsTerminal(id, chatId) : null);
      if (agent == null) {
        throw RpcError(
          code: ConduitErrorCodes.notFound,
          args: <String, String>{'id': id},
          debugMessage: 'the selected terminal does not offer $id here',
        );
      }
      stillTheNewest('the coding agent is selected');
      _picked(() => _selectAgent(agent, chatId), account, chatId, agent);
      return _answerPick(chatId, account, temporary: temporary);
    }
    // A listed model, or one the server hides from the picker but still
    // offers ([_model]): a chat on it lists it, so it can be picked there.
    final model = await _model(id);
    if (model == null) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'id': id},
        debugMessage: 'this server does not offer $id',
      );
    }
    // A Hermes session's chat sends only through its gateway
    // ([hermesSessionChatModel]).
    if (chatId != null &&
        hermesSessionOf(_now(chatId)!) != null &&
        !isHermesModel(model)) {
      throw RpcError(
        code: ConduitErrorCodes.unsupported,
        args: <String, String>{'id': id},
        debugMessage: 'a Hermes chat sends only with a Hermes model',
      );
    }
    stillTheNewest('the model is selected');
    // A temporary chat's pick lives in its own slot only: as the account's
    // selection, New Chat would fall back on it. So does a model the server
    // hides from the picker (a chat's own, listed for it): as on mobile, it
    // is never what New Chat or another chat starts on.
    _picked(
      (temporary && chatId == null) || model.isHidden
          ? () {}
          : () {
              if (_appChatIsAnother(chatId)) return;
              _container.read(selectedModelProvider.notifier).set(model);
              // Chosen by hand, as mobile's picker marks it: the default
              // restored when the account changes leaves it alone.
              _container
                  .read(isManualModelSelectionProvider.notifier)
                  .set(true);
            },
      account,
      _slotOf(chatId, temporary: temporary),
      model,
    );
    return _answerPick(chatId, account, temporary: temporary);
  }

  /// [model] picked for [chatId]: [select] selects it for the account (an
  /// agent's terminal too), and the pick is kept. One `models.changed`, for
  /// whatever it changed: the chat's other windows list it again, though
  /// the account had selected it already, since they show that chat's pick.
  void _picked(
    void Function() select,
    AccountScope account,
    String? chatId,
    core.Model model,
  ) {
    _picking = true;
    try {
      select();
      _pick(account, chatId, model);
    } finally {
      _picking = false;
    }
    _announce();
  }

  /// The list a pick answers with: [chatId]'s, put together for the
  /// account the pick was made for and refused once another is in charge
  /// (never started again for the next account).
  Future<ModelList> _answerPick(
    String? chatId,
    AccountScope account, {
    bool temporary = false,
  }) async {
    final reply = await _list(
      ModelListQuery(chatId: _now(chatId), temporary: temporary),
    );
    account.require('the pick is answered');
    return reply;
  }

  /// The model a turn in [chatId] (null: a new chat) runs with when it
  /// names none: that chat's own pick, else the coding agent or the model it
  /// was saved with, else a regular model (the account's selection when it is one,
  /// else its default, else the first). Never an agent picked for another
  /// chat: with no regular model left, the turn is refused.
  Future<String> modelFor(String? chatId, {bool temporary = false}) async {
    final account = AccountScope.capture(_container);
    final left = beginDefaultModelWait();
    Future<_Resolved?> resolve() async {
      try {
        return await _resolve(chatId, account, temporary: temporary);
      } on RpcError {
        rethrow;
      } on Object {
        // The list itself could not be read, and there is none kept.
        if (!accountModelsUnread(_container.read)) rethrow;
        return null;
      }
    }

    var answer = await resolve();
    if (answer?.refusal == null &&
        answer?.runs == null &&
        await readOpenWebUiModelsAnew(_container.read, limit: left())) {
      account.require('the models are read again');
      answer = await resolve();
    }
    if (answer?.refusal case final refusal?) throw refusal;
    final runs = answer?.runs;
    if (runs == null) {
      throw noModelRefusal(_container, 'no model this chat can run with');
    }
    return runs;
  }

  /// How many times [_resolve] decides before it gives up on inputs that
  /// keep changing under it.
  static const int _resolveAttempts = 4;

  /// The model [chatId] (null: New Chat, or a [temporary] one) shows and the
  /// model a turn there that names none runs on, decided in this one place
  /// for `models.list` and `turns.*`:
  ///
  /// * the chat's own pick, while the server still offers its model (a
  ///   temporary chat runs no coding agent);
  /// * else, for a turn, the coding agent the chat was saved with (the list
  ///   offers it as Switch instead);
  /// * else, for a chat with a model of its own (or a Direct one picked in
  ///   New Chat), what the core's rule says
  ///   ([chatModelOf]): that model, or once it is gone the selection or the
  ///   default, but only one of the same service. Otherwise none is shown
  ///   and a turn is refused;
  /// * else, for a chat that couldn't be read, none, and a turn is refused:
  ///   its own model isn't known, and no other takes its place;
  /// * else, for a new chat of a window's, the Default Model that is set;
  /// * else the account's selection, unless it is what the app's open chat
  ///   uses, while the server still offers it and
  ///   it is not another chat's coding agent; else the account's default,
  ///   else the first model ([_regularDefault]).
  ///
  /// Recheck the inputs after the last await. Retry changed inputs within
  /// the same account, and refuse the request across an account change.
  Future<_Resolved> _resolve(
    String? chatId,
    AccountScope account, {
    bool temporary = false,
    bool waitForLibreChat = true,
  }) async {
    final hermesChat = chatId != null && hermesSessionOf(chatId) != null;
    // Kept alive while it is read, so the chat's saved model is read again
    // after the waits without fetching the chat again.
    final chat = chatId == null || hermesChat
        ? null
        : _container.listen<AsyncValue<Conversation>>(
            loadConversationProvider(chatId),
            (_, _) {},
          );
    _ModelInputs inputs() => (
      // Looked up afresh: a pick moves with its chat's id (`route.remap`).
      pick: _picksOf(account)[_slotOf(chatId, temporary: temporary)],
      selected: _container.read(selectedModelProvider),
      listed: _container.read(modelsProvider).value,
      chat: chat?.read().value,
      defaultId: _defaultIdOrNull(),
      // New Chat's check reads these; a chat's own pick needs neither.
      terminal: chatId == null
          ? _container.read(selectedTerminalIdProvider)
          : null,
      terminals: chatId == null
          ? _container.read(terminalAvailableServersProvider).value
          : null,
    );
    try {
      for (var attempt = 1; ; attempt++) {
        final models = await _models();
        final conversation = chatId == null
            ? null
            : await _conversation(chatId, account);
        // Last before the inputs are read: what it found holds only while
        // the terminal it checked against does, which they include.
        if (chatId == null) await _checkNewChat(account, temporary: temporary);
        account.require('the model in use is read');
        final read = inputs();
        // The list waited for above is the one read now, or the attempt
        // starts over: everything below decides with it.
        if (!identical(read.listed, models)) {
          if (attempt == _resolveAttempts) throw _keptChanging;
          continue;
        }
        final pick = read.pick?.model;
        final pickOffered =
            pick != null &&
            await _stillOffered(pick, models, account, waitForLibreChat);
        final holds = pickOffered && !(isTerminalAgentModel(pick) && temporary);
        // A Hermes session's chat: its gateway's model, by the core's rule,
        // whatever the account selected elsewhere or the list answers late.
        if (hermesChat) {
          final hermes = hermesSessionChatModel(
            models,
            pick: holds ? pick : null,
          );
          account.require('the model in use is read');
          if (_sameInputs(read, inputs())) {
            return (
              shown: hermes,
              runs: hermes?.id,
              refusal: null,
              record: read.pick,
              listed: models,
              conversation: null,
            );
          }
          if (attempt == _resolveAttempts) throw _keptChanging;
          continue;
        }
        final chatRead = read.chat ?? conversation;
        final savedId = chatRead?.model?.trim();
        final savedAgent = savedId != null && isTerminalAgentModelId(savedId)
            ? savedId
            : null;
        final gonePick = pickOffered ? null : pick;
        final unread = chatId != null && pick == null && chatRead == null;
        if (unread) _tellOnceRead(chatId, account);
        final own = unread
            ? _unreadChatsModel
            : !holds &&
                (gonePick != null &&
                        // New Chat has no service to keep to but a Direct
                        // connection's, picked by hand.
                        (chatId != null || directBindingOf(gonePick) != null) ||
                    savedAgent == null && (savedId ?? '').isNotEmpty)
            ? await _ownModel(
                chatId,
                chatRead,
                read,
                gonePick,
                account,
                waitForLibreChat,
              )
            : null;
        // The account's selection, else its default. A new chat shows the
        // model a turn there would run on; a chat with none selected shows
        // none, while a turn still runs on the default.
        core.Model? shownFallback;
        core.Model? runFallback;
        if (!holds && own == null) {
          final selection =
              (chatId == null && _windowsPickModels
                  ? newChatsDefault(_container, models)
                  : null) ??
              await currentModel(_container, forChat: (chatId,));
          if (selection != null &&
              !isTerminalAgentModel(selection) &&
              await _stillOffered(
                selection,
                models,
                account,
                waitForLibreChat,
              )) {
            shownFallback = runFallback = selection;
          } else {
            runFallback = await _regularDefault(models, waitForLibreChat);
            shownFallback = selection == null && chatId != null
                ? null
                : runFallback;
          }
        }
        account.require('the model in use is read');
        if (_sameInputs(read, inputs())) {
          final shown = holds ? pick : own?.model ?? shownFallback;
          return (
            shown: shown,
            runs: pickOffered
                ? pick.id
                : own != null
                ? own.runs
                : savedAgent ?? runFallback?.id,
            refusal: own?.refusal,
            record: read.pick,
            listed: models,
            conversation: chatRead,
          );
        }
        if (attempt == _resolveAttempts) throw _keptChanging;
      }
    } finally {
      chat?.close();
    }
  }

  static const _keptChanging = RpcError(
    code: ConduitErrorCodes.conflict,
    retryable: true,
    debugMessage: "the chat's model kept changing while it was read",
  );

  /// The account's default model id, or null when it cannot be read.
  String? _defaultIdOrNull() {
    try {
      return _defaultModelId();
    } on Object {
      return null;
    }
  }

  /// A terminal offers its own agents. A server can still offer a model
  /// it hides from the picker.
  Future<bool> _stillOffered(
    core.Model model,
    List<core.Model> listed,
    AccountScope account,
    bool waitForLibreChat,
  ) async {
    if (isTerminalAgentModel(model) || listed.any((m) => m.id == model.id)) {
      return true;
    }
    try {
      return await modelForId(
            _container.read,
            model.id,
            waitForLibreChat: waitForLibreChat,
            isCurrent: () => account.isCurrent,
          ) !=
          null;
    } on Object {
      return false;
    }
  }

  /// [agent] for the next turns, on its own terminal (picking an agent
  /// selects its terminal, as on mobile). Another chat open in the app keeps
  /// its terminal too: a turn in [chatId] runs on the agent's own.
  void _selectAgent(core.Model agent, String? chatId) {
    if (_appChatIsAnother(chatId)) return;
    _container
        .read(selectedTerminalIdProvider.notifier)
        .set(terminalAgentTerminalId(agent));
    _container
        .read(selectedModelProvider.notifier)
        .set(agent, allowHidden: true);
  }

  /// The coding agents the selected terminal offers [conversation] (null
  /// for a new chat): none where no agent can answer, or when the terminal
  /// was not reached in time. [asked] tells whether a terminal was asked at
  /// all (the chat can have an agent). Asked and answered for [account]
  /// and for the terminal selected when it was asked: both are checked
  /// right before the terminal is asked (the core reads the account's API
  /// then) and when the answer is back, so no caller goes on (to Switch's
  /// own-terminal lookup, say) for another account, and no list offers one
  /// terminal's agents beside another's selection.
  Future<({List<core.Model> agents, bool asked})> _agents(
    Conversation? conversation,
    AccountScope account, {
    bool temporary = false,
  }) async {
    const none = (agents: <core.Model>[], asked: false);
    final terminal = _container.read(selectedTerminalIdProvider);
    try {
      final scope = await terminalAgentScopeFor(
        _container,
        conversation,
        temporary: temporary,
      );
      account.require('the coding agents are asked for');
      if (_container.read(selectedTerminalIdProvider) != terminal) return none;
      if (scope == null) return none;
      final agents = await terminalAgentModelsIn(_container, scope);
      account.require('the coding agents are answered');
      if (_container.read(selectedTerminalIdProvider) != terminal) return none;
      return (agents: agents, asked: true);
    } on RpcError {
      rethrow;
    } on Object catch (error) {
      DebugLogger.warning(
        'agents-unlisted',
        scope: 'daemon/models',
        data: <String, Object?>{'error': error.runtimeType.toString()},
      );
      return none;
    }
  }

  /// The coding agent [id] as its own terminal offers it to [chatId], or
  /// null when that terminal does not offer it or could not be asked.
  Future<core.Model?> _onItsTerminal(String id, String? chatId) async {
    try {
      return await resolveTerminalAgentModel(
        _container,
        id,
        chatId: chatId,
        timeout: _agentLookupWait,
      );
    } on Object catch (error) {
      DebugLogger.warning(
        'agent-lookup-failed',
        scope: 'daemon/models',
        data: <String, Object?>{'error': error.runtimeType.toString()},
      );
      return null;
    }
  }

  // ── Model controls ──────────────────────────────────────────────────────

  /// `models.controls`: the model's controls, each with the option that
  /// applies now (the user's pick, else the control's default).
  Future<ModelControlList> controls(ModelControlsQuery query) async {
    final account = AccountScope.capture(_container);
    final model = await _controlled(query.modelId, query.chatId, account);
    return _controlsOf(model, account);
  }

  /// `models.setControl`: the pick, saved in the account's Open WebUI
  /// settings through the core (taken back if the server refuses it).
  Future<ModelControlList> setControl(SetModelControl request) async {
    // The pick is saved on the server of the account it was made under
    // ([AccountScope]), or nowhere.
    final account = AccountScope.capture(_container);
    final model = await _controlled(request.modelId, request.chatId, account);
    account.require('the model control is checked');
    final control = modelControlsOf(model)
        .where((c) => c.key == request.key)
        .firstOrNull;
    if (model == null || control == null) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'control': request.key},
        debugMessage: 'the model has no control ${request.key}',
      );
    }
    final value = request.value;
    if (value != null && control.optionFor(value) == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: const <String, String>{'reason': 'option'},
        debugMessage: '${request.key} offers no option $value',
      );
    }
    try {
      await _choices();
      account.require('the model control is saved');
      await _container
          .read(modelControlChoicesProvider.notifier)
          .choose(model, control.key, value);
    } on RpcError {
      rethrow;
    } on Object catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the control was not saved: $error',
      );
    }
    // Saved for that account: answered only to it, never written again
    // for another.
    return _controlsOf(model, account);
  }

  /// [model]'s controls with [account]'s picks, answered only while that
  /// account is in charge.
  Future<ModelControlList> _controlsOf(
    core.Model? model,
    AccountScope account,
  ) async {
    if (model == null || modelControlsOf(model).isEmpty) {
      account.require('the model controls are answered');
      return ModelControlList(modelId: model?.id);
    }
    final choices = await _choices();
    account.require('the model controls are answered');
    return ModelControlList(
      modelId: model.id,
      controls: <ModelControlDto>[
        for (final state in modelControlStates(model, choices))
          ModelControlDto(
            key: state.control.key,
            label: state.control.label,
            description: state.control.description,
            options: <ModelControlOptionDto>[
              for (final option in state.control.options)
                ModelControlOptionDto(value: option.value, label: option.label),
            ],
            defaultValue: state.control.defaultValue,
            value: state.value,
          ),
      ],
    );
  }

  /// The user's picks, once read; none while the server cannot be reached.
  Future<ModelControlChoices> _choices() async {
    try {
      return await readSettled(
        _container,
        modelControlChoicesProvider.future,
      ).timeout(_defaultModelWait);
    } on Object {
      return _container.read(modelControlChoicesProvider).value ??
          const <String, Map<String, String>>{};
    }
  }

  /// The model [id] names (the selection for null), a coding agent among
  /// them: the selected one, else one the terminal offers [chatId].
  Future<core.Model?> _controlled(
    String? id,
    String? chatId,
    AccountScope account,
  ) async {
    final selected = await currentModel(_container);
    if (id == null) return selected;
    if (isTerminalAgentModelId(id)) {
      // The chat's own agent, as it was picked there, else asked of its own
      // terminal: never as the account selected it for another chat, nor on
      // the terminal selected for one. A pick known by its id alone carries
      // no controls.
      if (chatId == null) await _checkNewChat(account);
      final pick = _picksOf(account)[_now(chatId)];
      if (pick != null && pick.model?.id == id && !pick.idOnly) {
        return pick.model;
      }
      // Read again: the selection may have moved during the check above.
      final now = _container.read(selectedModelProvider);
      if (chatId == null && now?.id == id) return now;
      final conversation = chatId == null
          ? null
          : await _conversation(chatId, account);
      if (chatId != null && conversation == null) return null;
      final own = await _onItsTerminal(id, chatId);
      if (own != null) return own;
      return (await _agents(
        conversation,
        account,
      )).agents.where((candidate) => candidate.id == id).firstOrNull;
    }
    // By the core's one rule, never the selection by its id alone: one the
    // server no longer offers takes no control.
    return _model(id);
  }
}

/// One chat's pick, and the revision it was written at.
final class _Pick {
  _Pick(this.model, this.revision, {this.idOnly = false});

  /// Null once the pick is gone (New Chat's, taken by its first send): the
  /// record stays for its revision.
  final core.Model? model;
  final int revision;

  /// Whether [model] is known by its id alone (a coding agent a first send
  /// named), not as a terminal offered it: it has none of its controls.
  final bool idOnly;

  /// Set once [model], New Chat's coding agent, was found gone
  /// ([ModelsService._checkNewChat]): a send that took this pick before then
  /// ran without it, and leaves it to no chat.
  bool gone = false;
}
