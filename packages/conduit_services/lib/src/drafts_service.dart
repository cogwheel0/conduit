import 'dart:async';

import 'package:collection/collection.dart' show ListEquality;
import 'package:conduit_core/database/daos/composer_drafts_dao.dart'
    show ComposerDraftsDao;
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart'
    show openWebUiAccountOwnerMarkerStoreProvider;
import 'package:conduit_core/auth/openwebui_account_summaries.dart'
    show openWebUiAccountSummariesProvider;
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart'
    show AttachmentDestination;
import 'package:conduit_core/features/channels/providers/channel_drafts.dart'
    show ChannelDrafts, channelDraftsProvider;
import 'package:conduit_core/features/chat/providers/undecided_replies.dart'
    show undecidedRepliesProvider;
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart'
    show ComposerDraftStore, draftIsBlank, draftWithMessages;
import 'package:conduit_core/features/chat/composer/draft_model.dart';
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart'
    show StoredComposerModel;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show FindingModel, NoModel, UsesModel;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directModelDiscoveryProvider;
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart'
    show isTerminalAgentModelId;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show accountStoreForRead, kAccountRightsWait;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/shared_link_chat.dart' show isSharedLinkChatId;
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/demo_mode.dart' show demoWentTo;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show libreChatAuthNavigationStateProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider, libreChatDatabaseProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'composer_wire.dart' show contextToDto;
import 'draft_items_service.dart';
import 'draft_mentions.dart';
import 'hermes_service.dart';
import 'hermes_words.dart' show KeptWords;
import 'settled.dart';
import 'stored_chat.dart';
import 'temporary_chats.dart';

part 'channel_boxes.dart';

/// The account that has the chats: no [id] while it isn't known yet, and
/// Open WebUI's [session] alone, as LibreChat's opens for its account's user
/// only.
typedef _Account = ({PrimaryAccountKind kind, String? id, Object? session});

/// Implements `drafts.*`: the composer's text, and what it holds beside it
/// ([DraftItemsService]), kept per chat in the account's database as mobile
/// keeps it.
///
/// Where a draft lives is the core's [resolveComposerDraftContext]: a stored
/// chat's under its id, a new chat's under its folder, a Hermes session's
/// under its connection, in the database its messages use. A temporary or
/// read-only chat keeps none.
final class DraftsService {
  DraftsService(
    this._container, {
    required TemporaryChats temporary,
    bool windowsPickModels = false,
    DraftItemsService? items,
    void Function()? modelsChanged,
    Timer Function(Duration, void Function())? deadline,
  }) : _temporary = temporary,
       _deadline = deadline ?? Timer.new,
       _modelsChanged = modelsChanged,
       _items = items,
       _windowsPickModels = windowsPickModels;

  final ProviderContainer _container;
  final TemporaryChats _temporary;

  /// Starts a read's time limit (a [Timer]; a test has its own).
  final Timer Function(Duration, void Function()) _deadline;

  /// Reads a chat from its server, if it isn't open.
  Future<void> Function(String chatId)? readsChat;

  /// The connection that a Hermes session is known to be on, where it isn't the one
  /// in use.
  String? Function(String sessionId)? hermesElsewhere;

  /// Tells the windows that what was said of a model may be another now.
  final void Function()? _modelsChanged;

  /// The drafts' models that are being looked for.
  final _lookedFor = <String>{};

  /// None where the app's own composer stores what it holds.
  final DraftItemsService? _items;

  /// Whether each window shows a model of its own. The app's selected one is
  /// then no window's, and a new chat has one draft, whatever model it is for;
  /// else that is where the app's own composer keeps it.
  final bool _windowsPickModels;

  /// What was typed in the demo, by its box: kept while the app runs, and stored
  /// nowhere.
  final _demo = <({String? chatId, String? folderId}), Draft>{};

  /// The box of [chatId], or of a new chat in [folderId]: an existing chat's is the
  /// same whatever folder is named with it.
  static ({String? chatId, String? folderId}) _boxOf(
    String? chatId,
    String? folderId,
  ) => (chatId: chatId, folderId: chatId == null ? folderId : null);
  ProviderSubscription<Object>? _afterDemo;
  ProviderSubscription<int>? _signedOutOfDemo;
  Future<void>? _takingOver;

  bool _keptInDemo(String? chatId) =>
      demoIsOn(_container.read) && !_temporary.contains(chatId ?? '');

  Draft _keepInDemo(DraftSave request) {
    // The words of its New Chat are for whatever has the chats after it.
    _afterDemo ??= _container.listen(
      newChatDraftStoresProvider,
      (_, _) => unawaited(_takeOver()),
    );
    // Signed out of, it takes them along.
    _signedOutOfDemo ??= _container.listen(
      demoRunProvider,
      (_, _) => _demo.clear(),
    );
    final box = _boxOf(request.chatId, request.folderId);
    final before = _demo[box] ?? const Draft();
    return _demo[box] = before.copyWith(
      text: request.text ?? before.text,
      mentions: request.text == null ? before.mentions : request.mentions,
    );
  }

  /// Stores the words left in the demo's New Chat once it went over into an account
  /// or a connection, and that one's storage is open.
  Future<void> _takeOver() => _takingOver = () async {
    await _takingOver;
    final left = _demo[_boxOf(null, null)];
    final words = left?.text ?? '';
    final to = demoWentTo(_container);
    if (words.isEmpty || to == null || demoIsOn(_container.read)) return;
    // An account's are for no other, and wait for its sign-in.
    if (to.account case final account?
        when account != _account().id ||
            DraftItemsService.storageOfAccount(_container) == null) {
      return;
    }
    final draft = newChatDraftOfAnyModel(_container.read, folderId: null);
    final store = draft.store;
    if (store == null) return;
    try {
      await store.saveOver(
        draft.scope,
        draft.chatId,
        // The window can have had them stored itself.
        (row) => row.contains(words)
            ? row
            : draftWithMessages(row, [words], plain: true),
      );
      // Not what was typed since, back in the demo.
      _demo.removeWhere((_, draft) => identical(draft, left));
    } on Object catch (error) {
      // They are looked for again with the next read.
      DebugLogger.warning(
        'demo-words-not-stored',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }();

  /// The words left in the demo's New Chat, while the account added from there is in
  /// use and its storage isn't open yet: its box has them at once.
  Draft? _stillToStore() {
    final left = _demo[_boxOf(null, null)];
    final account = demoWentTo(_container)?.account;
    if (left == null ||
        left.text.isEmpty ||
        account == null ||
        account != _account().id ||
        demoIsOn(_container.read) ||
        DraftItemsService.storageOfAccount(_container) != null) {
      return null;
    }
    return left.copyWith(items: _items == null ? null : const []);
  }

  Future<Draft> get(DraftRef ref) async {
    if (ref.channelId case final channelId?) return _getOfChannel(ref, channelId);
    if (_keptInDemo(ref.chatId)) {
      return _demo[_boxOf(ref.chatId, ref.folderId)] ?? const Draft();
    }
    if (ref.chatId == null && _demo.isNotEmpty) {
      await _takeOver();
      if (ref.folderId == null) {
        if (_stillToStore() case final left?) return left;
      }
    }
    final context = await contextFor(ref.chatId, ref.folderId);
    final storage = await _storageInCharge();
    final store = context.store;
    if (store == null) {
      if (ref.chatId case final chatId?
          when _windowsPickModels && !_isElsewhere(chatId)) {
        _checkStorage(_account());
      }
      return switch (ref.chatId) {
        final chatId? => _returnedTo(chatId).copyWith(
          keptIn: await DraftItemsService.idOf(storage),
        ),
        null => const Draft(stored: false),
      };
    }
    if (ref.chatId case final chatId?
        when await store.hasUnsettledEdits(context.scope, context.chatId)) {
      try {
        // Its chat says whether Hermes has them.
        await readsChat?.call(chatId);
      } on Object {
        // Not now: they are left out, and wait for the next read.
      }
    }
    final (unsent: stored, :returned) = _windowsPickModels
        ? await store.show(context.scope, context.chatId)
        : (
            unsent: await store.readAll(context.scope, context.chatId),
            returned: const <String>[],
          );
    final mentions = DraftMentions.of(stored.items, stored.text);
    return Draft(
      text: stored.text,
      mentions: _items == null || mentions.isEmpty ? null : mentions,
      items: _items == null ? null : DraftItemsService.told(stored.items),
      model: switch (stored.model) {
        final model? when ref.chatId == null => _told(model),
        _ => null,
      },
      keptIn: await DraftItemsService.idOf(storage),
      returned: returned.isEmpty ? null : returned,
    );
  }

  /// [text] is the draft's from now on, with [mentions] in it: one write.
  Future<void> _saveWords(
    ComposerDraftContext draft,
    String text,
    List<ComposerMentionDto> mentions,
    List<String> returned,
    ({StoredComposerModel? model})? wordsFor, {
    Future<void> Function(ComposerDraftsDao drafts)? along,
  }) async {
    if (_items case final items?) {
      await items.saveWords(
        draft,
        text,
        DraftMentions.encode(text, mentions),
        returned: returned,
        wordsFor: wordsFor,
        along: along,
      );
    } else {
      await draft.store!.save(draft.scope, draft.chatId, text, along: along);
    }
  }

  /// What was given back to the windows' chats of a sign-in, until one has said that
  /// it has it.
  final _given = Expando<Map<String, Draft>>();

  /// The replies that did not arrive in another person's chat, with what went
  /// along. Nothing else has them, and the answer can be lost: they are given until
  /// a window's save names all of it ([_gotBack]).
  Draft _returnedTo(String chatId) {
    final replies = _container.read(undecidedRepliesProvider);
    final given = _given[replies] ??= {};
    final before = given[chatId];
    final items = [...?before?.items];
    final words = replies.takeReturned(
          chatId,
          into: (along) => items.addAll([
            for (final file in along.files)
              DraftItemDto(
                file: DraftFileDto(
                  name: file.fileName,
                  size: file.fileSize,
                  fileId: file.fileId,
                  destination: AttachmentDestination.openWebUi.name,
                  account: _container.read(apiServiceProvider)?.serverConfig.id,
                ),
              ),
            for (final item in along.context)
              DraftItemDto(context: contextToDto(item)),
          ]),
        );
    final now = Draft(
      text: [
        if (before != null && before.text.isNotEmpty) before.text,
        ...words,
      ].join('\n\n'),
      items: items.isEmpty ? null : items,
      stored: false,
    );
    if (now.text.isNotEmpty || items.isNotEmpty) given[chatId] = now;
    return now;
  }

  /// A window has what chat [chatId] was given back, if its save names just that.
  void _gotBack(String chatId, String? text, List<DraftItemDto>? items) {
    final given = _given[_container.read(undecidedRepliesProvider)];
    final Draft(text: words, items: along) =
        given?[chatId] ?? const Draft(stored: false);
    if (text == words &&
        const ListEquality<DraftItemDto>().equals(items ?? [], along ?? [])) {
      given?.remove(chatId);
    }
  }

  DraftModelDto _told(StoredComposerModel model) {
    return DraftModelDto(
      id: model.id,
      name: model.name,
      state: isTerminalAgentModelId(model.id)
          ? 'gone'
          : switch (draftModelNow(_container.read, model)) {
              UsesModel() => 'offered',
              FindingModel(:final find) => _look(model, find),
              NoModel() => 'gone',
            },
    );
  }

  /// Has [model] looked for, once at a time: a list doesn't always come by itself,
  /// and of a model it leaves out only the server can tell. Nobody waits for it
  /// with the words; the windows ask again once it is known.
  String _look(StoredComposerModel model, Future<void> Function() find) {
    final looked = model.encode();
    if (_lookedFor.add(looked)) {
      unawaited(
        find()
            .then((_) => _modelsChanged?.call())
            // Nobody can say now: the next that asks tries again.
            .catchError((Object _) {})
            .whenComplete(() => _lookedFor.remove(looked)),
      );
    }
    return 'looking';
  }

  /// The model [request] goes to, whichever box it was written in.
  StoredComposerModel _sentTo(SendTurn request) {
    if (request.compareModels.isNotEmpty) return StoredComposerModel.undecided;
    // What New Chat is on while nobody picked one there.
    final listed = _container.read(modelsProvider).value ?? const [];
    final usual =
        (_windowsPickModels
                ? newChatsDefault(_container.read, listed)
                : null) ??
        _container.read(selectedModelProvider);
    final id = request.model ?? usual?.id;
    return id == null
        ? StoredComposerModel.undecided
        : _picked(id, usual: id == usual?.id);
  }

  StoredComposerModel _picked(String id, {bool usual = false}) {
    final listed = [
      ...?_container.read(modelsProvider).value,
      ...?_container.read(directModelDiscoveryProvider).value?.models,
    ].where((model) => model.id == id).firstOrNull;
    return storedModel(
      _container.read,
      listed ?? Model(id: id, name: id),
      listed: listed != null,
      usual: usual,
    );
  }

  Future<Draft> save(DraftSave request) async {
    if (request.channelId case final channelId?) {
      return _saveOfChannel(request, channelId);
    }
    final DraftSave(:text, :mentions, :items, :account, :model, :returned) =
        request;
    if (account != null) {
      // The place found from here on is this account's ([_checkAccount]).
      if (_account().id == null) await _serverKnown();
      if (_account().id != account) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the draft is of another account',
        );
      }
    }
    // To the end: once another account is in charge, nothing more is written.
    final its = _account();
    void sameAccount() => _checkAccount(its, settling: true);
    if (_keptInDemo(request.chatId)) return _keepInDemo(request);
    if (request.chatId == null) await _takingOver;
    final context = await _context(request.chatId, request.folderId);
    final store = context.store;
    if (store == null) {
      if (request.chatId case final chatId?) _gotBack(chatId, text, items);
      return Draft(text: text ?? '', stored: false);
    }
    try {
      // In line before what the draft held is looked at, and before the words.
      final has = returned == null
          ? null
          : store.hasReturned(context.scope, context.chatId, returned);
      has?.ignore();
      Future<bool> save([SeenInDraft? seen]) async {
        sameAccount();
        final wordsFor = model != null && request.chatId == null
            ? (model: model.isEmpty ? null : _picked(model))
            : null;
        // Before what it is for, if not in one write with that.
        if (wordsFor != null && (text == null || _items == null)) {
          await store.saveModel(
            context.scope,
            context.chatId,
            wordsFor.model,
            // Alone it is a pick; else it goes along with what is written.
            picked: text == null && items == null,
          );
        }
        if (text != null) {
          await _saveWords(
            context,
            text,
            mentions ?? const [],
            returned ?? const [],
            wordsFor,
          );
        }
        if (items != null && _items != null) {
          final stored = await _items.save(
            context,
            items,
            atWrite: sameAccount,
            seen: seen,
          );
          if (stored == null) return false;
        }
        // Now, not as somebody reads it: another window may just have picked one.
        if (request.chatId == null &&
            (text != null || items != null) &&
            draftIsBlank(text)) {
          try {
            await store.forgetModelOfNothing(context.scope, context.chatId);
          } on StateError {
            // Its storage is closed. What was to be stored is.
          }
        }
        return true;
      }

      final stored =
          await (items == null || _items == null
              ? save()
              : _items.beforeSave(context, items, save));
      await has;
      if (!stored) return Draft(text: text ?? '', stored: false);
    } on StateError catch (error) {
      DebugLogger.warning(
        'draft-not-kept',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
      // The chat was deleted, here or elsewhere: nothing to keep it under.
      return Draft(text: text ?? '', stored: false);
    }
    return Draft(text: text ?? '');
  }

  /// [keepSent] for [words] of the Hermes chat [chatId] that go out by another call than
  /// a send: a command as it was typed, or what a steer says. They are kept as they are.
  /// The chat's draft can still say what they were typed from a moment before, and that
  /// is taken out of it; what is attached there stays. Without [mentions] the draft's
  /// are kept with words that are all of it. The app's own composer keeps its words
  /// itself.
  Future<KeptWords?> keepWords(
    String chatId,
    String words, [
    List<ComposerMentionDto>? mentions,
  ]) async {
    if (!_windowsPickModels || demoIsOn(_container.read)) return null;
    try {
      final draft = await contextFor(chatId, null);
      final store = draft.store;
      if (store == null) return null;
      final stored = await store.readAll(draft.scope, draft.chatId);
      final typedFrom = stored.text.trim();
      final fromDraft = typedFrom.isNotEmpty && _isTypedFrom(words, typedFrom);
      final sent = _container
          .read(sentMessagesProvider)
          .keep(
            draft,
            words,
            model: StoredComposerModel.undecided,
            plain: true,
            withItems: false,
            takes: fromDraft,
            typedFrom: typedFrom,
            picked: DraftMentions.encode(
              words,
              mentions ??
                  (words == stored.text
                      ? DraftMentions.of(stored.items, stored.text)
                      : const []),
            ),
          );
      await sent?.stored;
      return sent == null ? null : (sent: sent, fromDraft: fromDraft);
    } on Object catch (error) {
      DebugLogger.warning(
        'sent-words-not-kept',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
  }

  /// Whether a box that said [draft] can say [words] a moment later: more was typed, or a
  /// command put before it, or another one.
  static bool _isTypedFrom(String words, String draft) =>
      words.replaceFirst(_command, '').startsWith(draft.replaceFirst(_command, ''));

  static final _command = RegExp(r'^/\S*(\s+|$)');

  /// Keeps the message that [request] sends until it is safe, and has it out of
  /// the windows' draft it was written in ([SendTurn.fromDraft]) in the same
  /// write. Null where nothing is kept of it, as of a temporary chat's. A draft
  /// that can't be reached holds up no message.
  Future<SentMessage?> keepSent(SendTurn request) async {
    if (request.chatId == null &&
        (request.temporary || _container.read(temporaryChatEnforcedProvider))) {
      return null;
    }
    if (demoIsOn(_container.read)) {
      // Its chat is stored nowhere: nobody would ever say that it is safe.
      if (request.fromDraft) {
        _demo.remove(_boxOf(request.chatId, request.folderId));
      }
      return null;
    }
    try {
      // The app's own composer sends all but a follow-up.
      final fromBox = !_windowsPickModels && !request.followUp;
      final draft = await contextFor(request.chatId, request.folderId);
      final sent = _container
          .read(sentMessagesProvider)
          .keep(
            draft,
            request.text,
            model: _sentTo(request),
            plain: _windowsPickModels,
            withItems: fromBox || request.fromDraft,
            takes: request.fromDraft,
            picked: _windowsPickModels
                ? DraftMentions.encode(request.text, request.mentions)
                : null,
            boxTakesBack: fromBox,
          );
      await sent?.stored;
      return sent;
    } on Object catch (error) {
      DebugLogger.warning(
        'sent-words-not-kept',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
  }

  /// Where [chatId]'s draft (a new chat's in [folderId]) lives, for what
  /// else is kept with it: its recordings (`recordings.*`).
  Future<ComposerDraftContext> contextFor(
    String? chatId,
    String? folderId,
  ) async {
    if (!_windowsPickModels) return _context(chatId, folderId);
    if (chatId != null) return _ofChat(chatId);
    final (:draft, :account) = await _newChat(folderId);
    void sameAccount() => _checkAccount(account);
    try {
      await bringHermesNewChatDrafts(draft, atWrite: sameAccount);
    } on Object catch (error) {
      sameAccount();
      // They stay where they are, and are looked for again next time.
      DebugLogger.warning(
        'hermes-drafts-not-moved',
        scope: 'daemon/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    return draft;
  }

  /// Where the stored chat [chatId] keeps its draft. As a new chat's ([_newChat]), one
  /// that the account has is waited for: a process just started would say that
  /// nothing is stored.
  Future<ComposerDraftContext> _ofChat(String chatId) {
    if (_isElsewhere(chatId)) return _context(chatId, null);
    return _inTime((inTime) async {
      final asked = _account();
      await _signInSettled(inTime);
      final account = _checkAccount(asked, settling: true);
      await inTime(accountStoreForRead(_container) ?? Future<void>.value());
      _checkAccount(account);
      final draft = await _context(chatId, null);
      if (draft.store == null && _storageToCome()) throw _notOpenYet;
      return draft;
    });
  }

  /// Whether [chatId]'s draft, if it has one, is not the account's.
  bool _isElsewhere(String chatId) =>
      chatId.startsWith('direct-local:') ||
      hermesSessionOf(chatId) != null ||
      isSharedLinkChatId(chatId) ||
      ownerOfReplied(_container, chatId) != null ||
      _temporary.contains(chatId);

  /// [account] has its drafts in its own storage only: this device's are nobody's.
  /// Without a session it isn't open, and nobody can say what is in it.
  void _checkStorage(_Account account) {
    if (account.id == null ||
        DraftItemsService.storageOfAccount(_container) != null ||
        // The demo has none, whatever account is there.
        _container.read(reviewerModeProvider)) {
      return;
    }
    throw const RpcError(
      code: ConduitErrorCodes.sessionExpired,
      debugMessage: 'the account has no storage without a session',
    );
  }

  /// Whether nobody ever signed in to [account]. It has no words then, and a new
  /// chat's are this device's, where its messages go too. The sign-in's own state
  /// is the same for an account whose session ran out. [account] can be another one
  /// by the time this is answered.
  Future<bool> _nobodysYet(_Account account) async {
    final id = account.id;
    if (id == null ||
        account.kind != PrimaryAccountKind.openWebUi ||
        _container.read(openWebUiAccountSummariesProvider)[id]?.name != null ||
        // Older versions left this one only.
        _container.read(openWebUiAccountOwnerMarkerStoreProvider).read(id) !=
            null) {
      return false;
    }
    try {
      // Neither could be written, perhaps, as somebody signed in.
      final signedIn = await _container
          .read(optimizedStorageServiceProvider)
          .accountIdsWithSession();
      return !signedIn.contains(id);
    } on Object {
      // Not known: as an account's.
      return false;
    }
  }

  /// What [Draft.keptIn] stands for: the storage of the account in charge, or this
  /// device's where that one is [_nobodysYet].
  Future<AppDatabase?> _storageInCharge() async {
    if (_items == null) return null;
    return _items.ofAccount ??
        (await _nobodysYet(_account())
            ? _container.read(directLocalDatabaseProvider)
            : null);
  }

  static final _notOpenYet = TimeoutException(
    "the account's storage is not open yet",
  );

  /// How long a read waits for the account: nobody can type in its box
  /// meanwhile. As long as a new chat waits for the account's rights.
  static const Duration _settling = kAccountRightsWait;

  /// With [settled], once the account in use is known and its storage open.
  /// Before that a draft would be taken for empty, and written over: where it
  /// takes longer than [_settling], this fails. Without it, it fails at once,
  /// so that nothing is taken for saved.
  Future<({ComposerDraftContext draft, _Account account})> _newChat(
    String? folderId, {
    bool settled = true,
  }) {
    final asked = _account();
    return _inTime((inTime) async {
      var account = asked;
      if (settled) {
        await _signInSettled(inTime);
        // Its sign-in was still to come: another session is no other account.
        account = _checkAccount(asked, settling: true);
      }
      if (settled) {
        await inTime(accountStoreForRead(_container) ?? Future<void>.value());
      } else {
        await _serverKnown();
      }
      final nobodys = _nobodysYet(_checkAccount(account));
      await inTime(nobodys);
      final isNobodys = await nobodys;
      account = _checkAccount(account);
      final draft = newChatDraftOfAnyModel(_container.read, folderId: folderId);
      if (draft.store == null && _storageToCome()) throw _notOpenYet;
      if (!isNobodys) _checkStorage(account);
      return (draft: draft, account: account);
    });
  }

  /// Runs [work], whose waits end after [_settling]: it fails then.
  Future<T> _inTime<T>(
    Future<T> Function(Future<void> Function(Future<void> wait) inTime) work,
  ) async {
    final late = Completer<void>();
    late.future.ignore();
    final limit = _deadline(
      _settling,
      () => late.completeError(TimeoutException('the account is not settled')),
    );
    try {
      return await work((wait) => Future.any([wait, late.future]));
    } on TimeoutException {
      throw const RpcError(
        code: ConduitErrorCodes.timeout,
        debugMessage: "the account's drafts cannot be read yet",
      );
    } finally {
      limit.cancel();
    }
  }

  /// Whether the account in use has storage that isn't open yet. The demo waits for
  /// none.
  bool _storageToCome() =>
      _accountStorageToCome() && !demoIsOn(_container.read);

  bool _accountStorageToCome() =>
      _container.read(primaryAccountKindProvider) ==
          PrimaryAccountKind.libreChat
      ? _container.read(libreChatDatabaseProvider) == null &&
            _container.read(libreChatAuthNavigationStateProvider) !=
                AuthNavigationState.needsLogin
      : _container.read(appDatabaseProvider) == null &&
            (_container.read(activeServerProvider).value != null &&
                    // Not said to be there while its sign-in is still read.
                    _container.read(authNavigationStateProvider) ==
                        AuthNavigationState.loading ||
                _container.read(openWebUiAccountAvailableProvider) &&
                    _container.read(openWebUiDatabaseAccessProvider) !=
                        OpenWebUiDatabaseAccessPhase.closed);

  Future<void> _serverKnown() async {
    try {
      await readSettled(_container, activeServerProvider.future);
    } on Object {
      // None can be read: as without one.
    }
  }

  Future<void> _signInSettled(
    Future<void> Function(Future<void> wait) inTime,
  ) async {
    if (_container.read(primaryAccountKindProvider) ==
        PrimaryAccountKind.libreChat) {
      return _until(
        [libreChatDatabaseProvider, libreChatAuthNavigationStateProvider],
        () => !_storageToCome(),
        inTime,
      );
    }
    await inTime(_serverKnown());
    if (_container.read(activeServerProvider).value == null) return;
    await _until(
      [authNavigationStateProvider],
      () =>
          _container.read(authNavigationStateProvider) !=
          AuthNavigationState.loading,
      inTime,
    );
  }

  /// Waits [inTime] until [settled], asked whenever one of [providers] changes.
  Future<void> _until(
    List<ProviderListenable<Object?>> providers,
    bool Function() settled,
    Future<void> Function(Future<void> wait) inTime,
  ) async {
    final done = Completer<void>();
    void look() {
      if (!done.isCompleted && settled()) done.complete();
    }

    final watches = <ProviderSubscription<Object?>>[];
    try {
      for (final provider in providers) {
        watches.add(_container.listen<Object?>(provider, (_, _) => look()));
      }
      look();
      await inTime(done.future);
    } finally {
      for (final watch in watches) {
        watch.close();
      }
    }
  }

  _Account _account() {
    final kind = _container.read(primaryAccountKindProvider);
    if (kind == PrimaryAccountKind.libreChat) {
      final account = _container.read(activeLibreChatAccountProvider);
      return (kind: kind, id: account?.id, session: null);
    }
    final server = _container.read(activeServerProvider);
    return (
      kind: kind,
      id: server.isLoading ? null : server.value?.id,
      session: _container.read(openWebUiAuthSessionEpochProvider),
    );
  }

  /// The account that has the chats now. Throws once that is another than
  /// [before], or another session of it. While it is [settling], its session may
  /// be another, and none may be known for a moment, as on the way to another
  /// one: it is still held to the one known [before].
  _Account _checkAccount(_Account before, {bool settling = false}) {
    final now = _account();
    if (now.kind == before.kind &&
        (now.id == before.id ||
            before.id == null ||
            settling && now.id == null) &&
        (settling || identical(now.session, before.session))) {
      return (kind: now.kind, id: now.id ?? before.id, session: now.session);
    }
    throw const RpcError(
      code: ConduitErrorCodes.sessionExpired,
      debugMessage: 'the account changed',
    );
  }

  Future<ComposerDraftContext> _context(
    String? chatId,
    String? folderId,
  ) async {
    if (_windowsPickModels && chatId == null) {
      // Not waiting for another account: these words are not its own.
      return (await _newChat(folderId, settled: false)).draft;
    }
    // Placed for the account in use when asked: once another one is, the
    // chat id may name one of its chats, whose draft is not this one's.
    final account = _account();
    final active = switch (chatId) {
      null => null,
      // Not waited for: another connection can be in use after that.
      final id => _hermesConversation(id) ?? await _conversation(id),
    };
    _checkAccount(account);
    return resolveComposerDraftContext(
      _container.read,
      active: active,
      selected: _container.read(selectedModelProvider),
      pendingFolderId: chatId == null ? folderId : null,
      temporaryEnabled: false,
    );
  }

  static Conversation _bare(String chatId) {
    final now = DateTime.now();
    return Conversation(id: chatId, title: '', createdAt: now, updatedAt: now);
  }

  /// [_conversation] of a Hermes chat, whose transcript is not fetched for that; null
  /// for any other.
  Conversation? _hermesConversation(String chatId) {
    final sessionId = hermesSessionOf(chatId);
    if (sessionId == null) return null;
    return markNativeHermesConversation(
      _bare(chatId).copyWith(
        metadata: <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': sessionId,
          kHermesConnectionIdentityMetadataKey: ?hermesElsewhere?.call(sessionId),
        },
      ),
    );
  }

  /// Enough of [chatId]'s conversation to place its draft: whose it is, and
  /// where its messages are kept. A temporary chat's transcript is not
  /// fetched for that, nor that of one opened by a shared link, which
  /// keep no draft.
  Future<Conversation> _conversation(String chatId) async {
    final bare = _bare(chatId);
    if (_temporary.contains(chatId) || isSharedLinkChatId(chatId)) return bare;
    // Never read from the server, which does not know such an id.
    if (TemporaryChats.isTemporary(chatId)) {
      return await _keptHere(chatId)
          ? withChatStorageProvenance(bare, ChatStorageKind.openWebUi)
          : bare;
    }
    // Another person's stays theirs, also while it can't be read: nothing of it is
    // stored.
    if (ownerOfReplied(_container, chatId) case final owner?) {
      return bare.copyWith(userId: owner);
    }
    try {
      return await readStoredChat(_container, chatId);
    } on Object {
      // Not readable now: its draft stays where its messages are kept.
      return chatId.startsWith('direct-local:')
          ? withChatStorageProvenance(bare, ChatStorageKind.directLocal)
          : bare;
    }
  }

  /// Whether the account's database holds the chat first made as [chatId],
  /// under the id its server gave it since too. It holds no temporary chat.
  Future<bool> _keptHere(String chatId) async {
    final database = _container.read(appDatabaseProvider);
    if (database == null) return false;
    try {
      // In one transaction, as the chat takes its server's id in one: between
      // the two reads it would be found under neither.
      return await database.transaction(() async {
        final id = await database.composerDraftsDao.resolveChatId(
          'chat',
          chatId,
        );
        return await database.chatsDao.getChat(id) != null;
      });
    } on Object {
      // Closed under this read, as an account change does.
      return false;
    }
  }
}
