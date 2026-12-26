import 'dart:async';

import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show modelForId, modelSavedWithChat;
import 'package:conduit_core/features/chat/services/chat_model_service.dart'
    show ModelService;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        OpenWebUiChatSettingsException,
        OpenWebUiChatSettingsFailure,
        OpenWebUiChatSettingsMenuEntry,
        openWebUiChatSettingsAccessProvider,
        pendingOpenWebUiChatSettingsProvider,
        openWebUiChatSettingsMenuEntryFor,
        recordChatSettingsReasoningPick,
        saveOpenWebUiChatSettings;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/openwebui_chat_settings_form.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'event_bus.dart';
import 'models_service.dart' show currentModel;
import 'settled.dart';
import 'stored_chat.dart';

/// The container a chat with a live turn scope runs in, else null.
typedef ChatScopeLookup = ProviderContainer? Function(String chatId);

/// How a temporary chat, stored nowhere, is read and changed
/// (`TurnsService.readTemporary`, `TurnsService.inTemporary`).
typedef TemporaryChatAccess = ({
  Future<Conversation?> Function(String chatId) read,
  Future<T> Function<T>(String chatId, Future<T> Function() change) change,
});

/// What the account may change of a chat's settings: nothing where that can't
/// be read.
Future<OpenWebUiChatSettingsAccess> chatSettingsAccess(
  ProviderContainer container,
) async {
  try {
    return await readSettled(
      container,
      openWebUiChatSettingsAccessProvider.future,
    );
  } on Object {
    return OpenWebUiChatSettingsAccess.denied;
  }
}

/// A refused save, as the protocol's error.
RpcError chatSettingsFailure(OpenWebUiChatSettingsFailure reason) => RpcError(
  code: switch (reason) {
    OpenWebUiChatSettingsFailure.permissionDenied =>
      ConduitErrorCodes.unauthorized,
    OpenWebUiChatSettingsFailure.unavailable => ConduitErrorCodes.notFound,
    OpenWebUiChatSettingsFailure.ownerChanged => ConduitErrorCodes.conflict,
    OpenWebUiChatSettingsFailure.notEditable => ConduitErrorCodes.unsupported,
  },
  args: <String, String>{'reason': reason.name},
  debugMessage: 'chat settings not saved: ${reason.name}',
);

/// Implements `chatSettings.*` and `chats.setSystemPrompt`: a chat's own
/// system prompt and parameters (Open WebUI's `chat.params`), as mobile's
/// Chat Settings sheet edits them.
///
/// The form is the core's [ChatSettingsForm], built afresh from what is
/// saved on every call, with the window's fields applied: the window only
/// draws what this answers, and every rule (what may be edited, how a value
/// parses, what a save writes) is the core's. A new chat's settings are not
/// kept here: the window holds them (the `params` of the last answer) and
/// sends them with its first message, so two windows' new chats never share
/// a draft. The app's own new chat (`openChat`) is the exception: the app
/// keeps its settings, as its own sheet does, until its first message.
final class ChatSettingsService {
  ChatSettingsService(
    this._container, {
    ChatScopeLookup? scopeOf,
    OpenChat Function()? openChat,
    TemporaryChatAccess? temporary,
    EventBus? events,
  }) : _scopeOf = scopeOf,
       _appChat = openChat,
       _temporary = temporary,
       _events = events;

  final ProviderContainer _container;
  final ChatScopeLookup? _scopeOf;

  /// The chat the app's own interface has open (`chats.open`); null on a
  /// host with none.
  final OpenChat Function()? _appChat;

  final TemporaryChatAccess? _temporary;

  /// Told of a save, as what a window shows of the chat can go by it.
  final EventBus? _events;

  /// Runs [change] on [chatId]'s settings, in the chat's own scope when it is
  /// a temporary chat: the only place they are changed.
  Future<T> _changing<T>(String? chatId, Future<T> Function() change) =>
      chatId == null || _temporary == null
      ? change()
      : _temporary.change(chatId, change);

  Future<ChatSettingsState> get(ChatSettingsQuery query) async {
    if (query.accountDefaults) return _defaults(const []);
    final open = await _open(
      query.chatId,
      query.modelId,
      query.draft,
      openChat: query.openChat,
    );
    return _state(open, open.form());
  }

  /// The form with [edit] applied, its errors marked. Writes nothing.
  Future<ChatSettingsState> check(ChatSettingsEdit edit) async {
    if (edit.accountDefaults) return _defaults(edit.fields);
    final open = await _open(
      edit.chatId,
      edit.modelId,
      edit.draft,
      openChat: edit.openChat,
    );
    final form = open.form();
    _apply(form, edit.fields);
    return _state(open, form);
  }

  /// Saves [edit]: only what changed is written, as the core's patch. A
  /// form with errors writes nothing and answers with them marked.
  Future<ChatSettingsState> save(ChatSettingsEdit edit) => edit.accountDefaults
      ? _defaults(edit.fields, save: true)
      : _changing(edit.chatId, () => _save(edit));

  Future<ChatSettingsState> _save(ChatSettingsEdit edit) async {
    final open = await _open(
      edit.chatId,
      edit.modelId,
      edit.draft,
      openChat: edit.openChat,
    );
    final form = open.form();
    _apply(form, edit.fields);
    // Written only where the app's own sheet offers its editor: an Open
    // WebUI model, Advanced on and an account that may edit.
    if (open.appDraft &&
        _entry(open) != OpenWebUiChatSettingsMenuEntry.editor) {
      throw chatSettingsFailure(OpenWebUiChatSettingsFailure.notEditable);
    }
    if (form.hasErrors) return _state(open, form);
    final patch = form.toPatch();
    if (patch.isEmpty) return _state(open, form, saved: true);
    final model = open.model;
    // Read before the save awaits: the key names the model on the server
    // the form was opened on.
    final pickKey = model == null
        ? null
        : localReasoningEffortKeyForModel(open.ref.read, model);
    final Map<String, dynamic> saved;
    if (open.conversation == null && !open.appDraft) {
      _requireAccess(open.access, patch);
      saved = <String, dynamic>{...open.saved, ...patch.set};
      for (final key in patch.remove) {
        saved.remove(key);
      }
    } else {
      saved = await _write(open, set: patch.set, remove: patch.remove);
    }
    // Refused if the chat was deleted meanwhile, before the pick below, which
    // is the model's in every chat.
    if (edit.chatId case final chatId?) {
      _events?.emit(
        ConduitEventSpecs.chatsChanged,
        ChatsChanged(chatId: chatId),
      );
      await _temporary?.read(chatId);
    }
    await recordChatSettingsReasoningPick(
      open.ref.read,
      model: model,
      patch: patch,
      pickKey: pickKey,
    );
    final fresh = open.withSaved(saved);
    return _state(fresh, fresh.form(), saved: true);
  }

  /// The account's default parameters for every chat (`ui.params`), in the
  /// same form: no system prompt (Settings › Personalization keeps the
  /// account's), and a field is the default (absent) or a value of its own.
  /// With [save], what changed is written; the model controls and any key
  /// the form does not offer stay as stored.
  Future<ChatSettingsState> _defaults(
    List<ChatSettingFieldEdit> edits, {
    bool save = false,
  }) async {
    final api =
        _container.read(apiServiceProvider) ??
        (throw const RpcError(
          code: ConduitErrorCodes.unauthenticated,
          debugMessage: 'no Open WebUI account is in use',
        ));
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    void sameAccount() {
      if (!identical(api, _container.read(apiServiceProvider)) ||
          !identical(
            session,
            _container.read(openWebUiAuthSessionEpochProvider),
          )) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the account changed',
        );
      }
    }

    final access = await chatSettingsAccess(_container);
    final current = await api.getUserSettings();
    final stored = Map<String, dynamic>.of(
      openWebUiGlobalParamsFromSettings(current) ?? const <String, dynamic>{},
    )..remove(kChatParamSystem);
    sameAccount();
    ChatSettingsForm formFor(Map<String, dynamic> saved) =>
        ChatSettingsForm(saved: saved);
    var saved = stored;
    var form = formFor(saved);
    // A default is a value or nothing: "the model's default" is nothing.
    _apply(form, <ChatSettingFieldEdit>[
      for (final e in edits)
        if (e.key != kChatParamSystem)
          e.mode == ChatSettingMode.modelDefault
              ? e.copyWith(mode: ChatSettingMode.inherit)
              : e,
    ]);
    var wrote = false;
    if (save && !form.hasErrors) {
      final patch = form.toPatch();
      if (!patch.isEmpty) {
        if (!access.canEditParameters) {
          throw chatSettingsFailure(
            OpenWebUiChatSettingsFailure.permissionDenied,
          );
        }
        final set = <String, dynamic>{
          for (final MapEntry(:key, :value) in patch.set.entries) key: ?value,
        };
        final remove = <String>[
          ...patch.remove,
          for (final MapEntry(:key, :value) in patch.set.entries)
            if (value == null) key,
        ];
        final document = await api.updateUserDefaultParams(
          set: set,
          remove: remove,
        );
        sameAccount();
        if (document == null) {
          // Saved but not read back: this edit over what was shown.
          saved = <String, dynamic>{...saved, ...set};
          for (final key in remove) {
            saved.remove(key);
          }
        } else {
          saved = Map<String, dynamic>.of(
            openWebUiGlobalParamsFromSettings(document) ??
                const <String, dynamic>{},
          )..remove(kChatParamSystem);
        }
        _events?.emit(ConduitEventSpecs.settingsInterfaceChanged, null);
      }
      form = formFor(saved);
      wrote = true;
    }
    final keys = form.parameterKeys;
    return ChatSettingsState(
      entry: access.canEditParameters
          ? ChatSettingsEntry.editor
          : ChatSettingsEntry.applied,
      advanced: true,
      canEditSystemPrompt: false,
      canEditParameters: access.canEditParameters,
      systemPrompt: const ChatSettingField(
        key: kChatParamSystem,
        kind: ChatSettingKind.text,
      ),
      parameters: <ChatSettingField>[
        for (final key in keys) _paramField(form, key),
      ],
      otherKept: saved.keys.any(
        (key) => !keys.contains(key) && chatParamSpecFor(key) == null,
      ),
      applied: <ChatSettingApplied>[
        for (final entry in saved.entries)
          if (chatParamSpecFor(entry.key) case final spec?)
            ChatSettingApplied(
              key: entry.key,
              value: entry.value == null
                  ? null
                  : chatParamToText(spec, entry.value),
            ),
      ],
      params: saved,
      dirty: form.isDirty,
      hasErrors: form.hasErrors,
      saved: wrote,
      accountDefaults: true,
    );
  }

  /// `chats.setSystemPrompt`: the chat's own prompt (`params.system`), or
  /// with an empty [prompt] the user's default again.
  ///
  /// Returns whether the legacy `chat.system` was cleared on the server too:
  /// left there, it would be the chat's prompt again once `params.system`
  /// is gone.
  Future<bool> setSystemPrompt(String chatId, String prompt) =>
      _changing(chatId, () => _setSystemPrompt(chatId, prompt));

  Future<bool> _setSystemPrompt(String chatId, String prompt) async {
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    final api = _container.read(apiServiceProvider);
    final open = await _open(chatId, null, const <String, dynamic>{});
    final trimmed = prompt.trim();
    await _write(
      open,
      set: trimmed.isEmpty
          ? const <String, dynamic>{}
          : <String, dynamic>{kChatParamSystem: trimmed},
      remove: trimmed.isEmpty ? const <String>[kChatParamSystem] : const [],
    );
    final legacy = open.conversation?.systemPrompt?.trim() ?? '';
    if (trimmed.isNotEmpty || legacy.isEmpty || api == null) return false;
    // Written by the account that read the chat, or not at all.
    if (!identical(api, _container.read(apiServiceProvider)) ||
        !identical(
          session,
          _container.read(openWebUiAuthSessionEpochProvider),
        )) {
      return false;
    }
    await api.updateConversation(chatId, systemPrompt: '');
    return true;
  }

  Future<Map<String, dynamic>> _write(
    _Open open, {
    required Map<String, dynamic> set,
    required List<String> remove,
  }) async {
    try {
      return await saveOpenWebUiChatSettings(
        open.ref,
        conversation: open.conversation,
        set: set,
        remove: remove,
      );
    } on OpenWebUiChatSettingsException catch (error) {
      throw chatSettingsFailure(error.reason);
    }
  }

  static void _requireAccess(
    OpenWebUiChatSettingsAccess access,
    ChatParamsPatch patch,
  ) {
    for (final key in <String>{...patch.set.keys, ...patch.remove}) {
      final allowed = key == kChatParamSystem
          ? access.canEditSystemPrompt
          : access.canEditParameters;
      if (!allowed) {
        throw chatSettingsFailure(
          OpenWebUiChatSettingsFailure.permissionDenied,
        );
      }
    }
  }

  /// What the form is built from: the chat (or a new chat's draft), its
  /// model, the account's rights and what is saved.
  Future<_Open> _open(
    String? chatId,
    String? modelId,
    Map<String, dynamic> draft, {
    bool openChat = false,
  }) async {
    if (openChat) _requireAppChat(chatId, draft);
    // Read for the account in use now: once another one is, nothing read
    // is shown to it, and no write starts from it.
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    void sameAccount() {
      if (!identical(
        session,
        _container.read(openWebUiAuthSessionEpochProvider),
      )) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the account changed',
        );
      }
    }

    final scope = chatId == null ? null : _scopeOf?.call(chatId);
    final ref = scope ?? _container;
    Conversation? conversation;
    Map<String, dynamic> saved;
    if (chatId == null) {
      saved = openChat
          ? _container.read(pendingOpenWebUiChatSettingsProvider)
          : openWebUiChatParamsFrom(draft);
    } else {
      conversation = await _conversation(chatId, scope);
      sameAccount();
      if (conversation == null) {
        throw RpcError(
          code: ConduitErrorCodes.notFound,
          args: <String, String>{'id': chatId},
          debugMessage: 'no chat $chatId',
        );
      }
      Map<String, dynamic>? stored;
      try {
        stored = await _container
            .read(appDatabaseProvider)
            ?.chatsDao
            .getChatParams(chatId);
      } on Object {
        // An unreadable row falls back to the copy in memory.
      }
      sameAccount();
      saved = stored ?? conversation.chatParams;
    }
    final model = modelId == null && conversation != null && !openChat
        ? await _savedModel(conversation)
        : await _model(modelId, conversation);
    sameAccount();
    final access = await chatSettingsAccess(_container);
    sameAccount();
    // The new chat's settings are read again as the waits end: by then its
    // first message may have made it.
    if (openChat) _requireAppChat(chatId, draft);
    return _Open(
      ref: ref,
      read: _container.read,
      conversation: conversation,
      model: model,
      access: access,
      saved: saved,
      appDraft: openChat && chatId == null,
    );
  }

  /// Refuses `openChat` on a host with no chat of its own, and once the app
  /// has another chat open than [chatId] (null: its new chat).
  void _requireAppChat(String? chatId, Map<String, dynamic> draft) {
    if (draft.isNotEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'the app keeps its open chat\'s draft',
      );
    }
    final appChat =
        _appChat ??
        (throw const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'this host shows no chat of its own',
        ));
    // A send making the new chat has taken its settings: a change now
    // would not reach it.
    if (appChat().chatId != chatId ||
        (chatId == null &&
            _container
                .read(pendingOpenWebUiChatSettingsProvider.notifier)
                .taken)) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        args: <String, String>{'reason': 'closed'},
        debugMessage: 'the app has another chat open',
      );
    }
  }

  Future<Conversation?> _conversation(
    String chatId,
    ProviderContainer? scope,
  ) async {
    // First: it is refused once deleted, though its scope may still be open.
    if (await _temporary?.read(chatId) case final kept?) return kept;
    final active = scope?.read(activeConversationProvider);
    if (active != null && active.id == chatId) return active;
    try {
      return await readStoredChat(_container, chatId);
    } on Object catch (error) {
      DebugLogger.warning(
        'chat-settings-chat-unread',
        scope: 'daemon/chat-settings',
        data: <String, Object?>{'error': error.runtimeType.toString()},
      );
      return null;
    }
  }

  /// The model [chat], a window's that shows none, was saved with: known by
  /// its id once it is gone, as the chat keeps its settings. Never the
  /// account's selection, which may be another service's, unless it was
  /// saved with none and runs on that.
  Future<core.Model?> _savedModel(Conversation chat) async {
    final id = chat.model?.trim() ?? '';
    if (id.isEmpty) return currentModel(_container, forChat: (chat.id,));
    final account = AccountScope.capture(_container);
    try {
      // By the chat's own service, which another may share the id with.
      final found = await modelSavedWithChat(
        _container.read,
        id,
        chat: chat,
        isCurrent: () => account.isCurrent,
      );
      if (found != null) return found;
    } on Object {
      // Known by its id, as a gone one.
    }
    return _gone(id, chat);
  }

  /// Model [id], which nobody offers now, as [chat]'s (null: a new chat's).
  static core.Model? _gone(String id, Conversation? chat) =>
      ModelService.saved(id, chat).isDirect
      ? null
      : core.Model(id: id, name: id);

  /// The model [chat]'s window shows (null: a new chat's). Once gone it is
  /// known by its id: the account's selection may be another window's, and a
  /// save would change that model's reasoning effort.
  Future<core.Model?> _model(String? modelId, Conversation? chat) async {
    if (modelId == null) return currentModel(_container);
    final account = AccountScope.capture(_container);
    try {
      // By the core's one rule: a hidden model a chat was saved with too.
      return await modelForId(
            _container.read,
            modelId,
            isCurrent: () => account.isCurrent,
          ) ??
          _gone(modelId, chat);
    } on Object {
      return _container
              .read(modelsProvider)
              .value
              ?.where((m) => m.id == modelId)
              .firstOrNull ??
          _gone(modelId, chat);
    }
  }

  static void _apply(ChatSettingsForm form, List<ChatSettingFieldEdit> edits) {
    final offered = <String>{kChatParamSystem, ...form.parameterKeys};
    for (final edit in edits) {
      if (!offered.contains(edit.key)) continue;
      switch (edit.mode) {
        case ChatSettingMode.custom:
          form.setText(edit.key, edit.text);
        case ChatSettingMode.inherit:
          form.setMode(edit.key, ChatParamMode.inherit);
        case ChatSettingMode.modelDefault:
          form.setMode(edit.key, ChatParamMode.modelDefault);
      }
    }
  }

  ChatSettingsState _state(
    _Open open,
    ChatSettingsForm form, {
    bool saved = false,
  }) {
    final read = open.read;
    final entry = _entry(open);
    final keys = form.parameterKeys;
    final otherKept = open.saved.keys.any(
      (key) =>
          key != kChatParamSystem &&
          !keys.contains(key) &&
          chatParamSpecFor(key) == null,
    );
    return ChatSettingsState(
      chatId: open.conversation?.id,
      entry: switch (entry) {
        OpenWebUiChatSettingsMenuEntry.none => ChatSettingsEntry.none,
        OpenWebUiChatSettingsMenuEntry.editor => ChatSettingsEntry.editor,
        OpenWebUiChatSettingsMenuEntry.applied => ChatSettingsEntry.applied,
      },
      advanced: read(appSettingsProvider).advancedFeaturesEnabled,
      canEditSystemPrompt: open.access.canEditSystemPrompt,
      canEditParameters: open.access.canEditParameters,
      systemPrompt: _field(form, kChatParamSystem, open),
      parameters: <ChatSettingField>[
        for (final key in keys) _field(form, key, open),
      ],
      otherKept: otherKept,
      applied: <ChatSettingApplied>[
        if (open.saved.containsKey(kChatParamSystem))
          ChatSettingApplied(
            key: kChatParamSystem,
            value: '${open.saved[kChatParamSystem]}',
          ),
        for (final entry in open.saved.entries)
          if (entry.key != kChatParamSystem)
            ChatSettingApplied(
              key: entry.key,
              value: entry.value == null
                  ? null
                  : chatParamToText(chatParamSpecFor(entry.key), entry.value),
            ),
      ],
      params: open.saved,
      dirty: form.isDirty,
      hasErrors: form.hasErrors,
      saved: saved,
    );
  }

  static OpenWebUiChatSettingsMenuEntry _entry(_Open open) =>
      openWebUiChatSettingsMenuEntryFor(
        open.read,
        model: open.model,
        conversation: open.conversation,
        draftParams: open.conversation == null
            ? open.saved
            : const <String, dynamic>{},
      );

  static ChatSettingField _field(
    ChatSettingsForm form,
    String key,
    _Open open,
  ) {
    final mode = switch (form.modeOf(key)) {
      ChatParamMode.inherit => ChatSettingMode.inherit,
      ChatParamMode.modelDefault => ChatSettingMode.modelDefault,
      ChatParamMode.custom => ChatSettingMode.custom,
    };
    if (key == kChatParamSystem) {
      return ChatSettingField(
        key: key,
        kind: ChatSettingKind.text,
        mode: mode,
        text: mode == ChatSettingMode.custom ? form.textOf(key) : '',
      );
    }
    return _paramField(form, key);
  }

  static ChatSettingField _paramField(ChatSettingsForm form, String key) {
    final mode = switch (form.modeOf(key)) {
      ChatParamMode.inherit => ChatSettingMode.inherit,
      ChatParamMode.modelDefault => ChatSettingMode.modelDefault,
      ChatParamMode.custom => ChatSettingMode.custom,
    };
    final spec = chatParamSpecFor(key)!;
    final reasoning = key == kChatParamReasoningEffort;
    return ChatSettingField(
      key: key,
      kind: switch (spec.kind) {
        ChatParamKind.text => ChatSettingKind.text,
        ChatParamKind.decimal => ChatSettingKind.decimal,
        ChatParamKind.integer => ChatSettingKind.integer,
        ChatParamKind.stopList => ChatSettingKind.stopList,
        ChatParamKind.responseFormat => ChatSettingKind.responseFormat,
        ChatParamKind.choice => ChatSettingKind.choice,
      },
      mode: mode,
      text: mode == ChatSettingMode.custom ? form.textOf(key) : '',
      choices: reasoning
          ? (form.reasoningChoices ?? const <String>[])
          : key == kChatParamFunctionCalling
          ? kChatFunctionCallingChoices
          : const <String>[],
      allowsCustom: reasoning && form.reasoningAllowsCustom,
      min: spec.min?.toDouble(),
      max: spec.max?.toDouble(),
      error: switch (form.errorOf(key)) {
        null => null,
        ChatParamInputError.required => ChatSettingError.required,
        ChatParamInputError.notANumber => ChatSettingError.notANumber,
        ChatParamInputError.notAWholeNumber => ChatSettingError.notAWholeNumber,
        ChatParamInputError.outOfRange => ChatSettingError.outOfRange,
        ChatParamInputError.notJson => ChatSettingError.notJson,
        ChatParamInputError.notAChoice => ChatSettingError.notAChoice,
      },
    );
  }
}

/// One call's view of a chat's settings.
final class _Open {
  _Open({
    required this.ref,
    required this.read,
    required this.conversation,
    required this.model,
    required this.access,
    required this.saved,
    this.appDraft = false,
  });

  /// Where a save runs: the chat's live scope when it has one, so its open
  /// conversation takes the new settings too; else the root.
  final ProviderContainer ref;
  final ReasoningEffortReader read;
  final Conversation? conversation;
  final core.Model? model;
  final OpenWebUiChatSettingsAccess access;
  final Map<String, dynamic> saved;

  /// The app's new chat: a save goes to the settings the app keeps for it.
  final bool appDraft;

  ChatSettingsForm form() {
    // As mobile's sheet: the presets only (a saved odd value still shows);
    // a custom effort is typed in the model picker.
    final policy = reasoningEffortPolicyForModel(read, model);
    return ChatSettingsForm(
      saved: saved,
      reasoningChoices: policy.visible
          ? policy.options
                .where((option) => option != kAutomaticReasoningEffort)
                .toList(growable: false)
          : null,
      offersResponseFormat:
          model?.metadata?['owned_by']?.toString() == 'ollama',
    );
  }

  _Open withSaved(Map<String, dynamic> next) => _Open(
    ref: ref,
    read: read,
    conversation: conversation?.copyWith(chatParams: next),
    model: model,
    access: access,
    saved: next,
    appDraft: appDraft,
  );
}
