import 'dart:async';
import 'dart:convert';

import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart'
    show joinDrafts;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesApprovalMeta, kHermesDecisionMeta, kHermesTransport;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/message_voice.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/voice/voice_session.dart';

import 'bridge_call_host.dart';

import 'package:conduit_core/features/chat/realtime_call/realtime_call_state.dart'
    show stopAnswerWait;

/// Whether this host keeps a composer's draft as its plain text, not as the
/// app's own input snapshot.
final draftsArePlainTextProvider = Provider<bool>((_) => false);

/// Words the user said that are not in the chat yet, and the message they are
/// on their way in, once there is one.
final class _OwedWords {
  _OwedWords(this.words);

  final String words;
  ChatSendPlaceholderHandle? handle;
  bool kept = false;

  /// Whether the chat gets them no more.
  bool takeBack() => handle?.withdraw() ?? true;
}

/// The chat a bridge call talks in: the one open when the call started, or
/// the one its first send creates.
///
/// A delegated request is sent like a typed message, through the chat's own
/// send, so it uses the selected model, its tools and history, and the
/// chat's storage. A reply the voice gives itself is stored the same way,
/// already answered. Nothing the call says is written to another chat.
final class ChatBridgeCallHost implements BridgeCallHost {
  ChatBridgeCallHost(
    this._ref, {
    required void Function(ChatVoiceModeNotice) onNotice,
    this._account,
    this._firstTurn,
  }) : _onNotice = onNotice,
       _chat = _ref.read(activeConversationProvider);

  final Ref _ref;
  final void Function(ChatVoiceModeNotice) _onNotice;

  /// Whose the call is. Once an account of it is gone nothing it still holds is
  /// stored: a chat not begun yet would begin in the next account.
  final VoiceCallAccount? _account;

  /// The yes the call took its chat along with, once.
  EarlierMessagesYes? _firstTurn;
  bool get _accountGone => _account?.isGone ?? false;
  Conversation? _chat;
  final _sentMessageIds = <String>{};
  final _turns = <_ChatTurn>{};

  /// The call's chat by its latest id, or null before its first send.
  String? get chatId => _chat?.id;

  /// Whether [chat] is the one the call's first send created: it holds what
  /// that send placed. Any other chat opened meanwhile is not the call's.
  bool createdChat(Conversation? chat) =>
      _chat == null &&
      chat != null &&
      chat.messages.any((message) => _sentMessageIds.contains(message.id));

  final _owed = <String, _OwedWords>{};

  /// The box of the call's chat, in the account the call was in.
  ComposerDraftContext? _box;

  @override
  void owes(String itemId, String words) {
    if (_accountGone || !_inCallChat) return;
    _owed.putIfAbsent(itemId, () => _OwedWords(words));
    try {
      final box = resolveComposerDraftContext(
        _ref.read,
        active: _chat,
        selected: _ref.read(selectedModelProvider),
        pendingFolderId: _ref.read(pendingFolderIdProvider),
        temporaryEnabled: openChatIsTemporary(_ref.read),
      );
      // A store that has closed since is still the one of that account.
      if (box.store != null || _box == null) _box = box;
    } on Object catch (error) {
      // The call goes on without a place to keep them.
      DebugLogger.warning(
        'call-box-unknown',
        scope: 'realtime/host',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  @override
  void owesNoMore(String itemId) => _owed.remove(itemId);

  /// The account of the call is gone: the words still on their way go into the
  /// message box of its chat instead, once, below what is there. Written at
  /// once, as its database closes. Says what came of it.
  void keepOwed() {
    final words = [
      for (final owed in _owed.values)
        if (owed.takeBack()) (owed..kept = true).words,
    ].join('\n');
    _owed.clear();
    if (words.isEmpty) return;
    final store = _box?.store;
    if (store == null) return _onNotice(ChatVoiceModeNotice.transcriptNotSaved);
    final plain = _ref.read(draftsArePlainTextProvider);
    unawaited(
      store
          .saveOver(
            _box!.scope,
            _box!.chatId,
            (row) => plain
                ? [if (row.isNotEmpty) row, words].join('\n')
                : joinDrafts(row, jsonEncode({'v': 1, 'text': words}))!,
          )
          .then(
            (_) => _onNotice(ChatVoiceModeNotice.wordsKeptAsDraft),
            onError: (Object error) {
              DebugLogger.warning(
                'call-words-not-kept',
                scope: 'realtime/host',
                data: {'errorType': error.runtimeType.toString()},
              );
              _onNotice(ChatVoiceModeNotice.transcriptNotSaved);
            },
          ),
    );
  }

  static String _itemOf(Map<String, Object?> userVoice) =>
      '${userVoice['input_item_id'] ?? userVoice['delegation_id']}';

  /// Runs [send], which takes the words of [userVoice] into the chat.
  Future<T> _owing<T>(
    Map<String, Object?> userVoice,
    String words,
    Future<T> Function(void Function(ChatSendPlaceholderHandle) placed) send,
  ) async {
    final itemId = _itemOf(userVoice);
    owes(itemId, words);
    final owed = _owed[itemId];
    try {
      final result = await send((handle) {
        _sent(handle);
        owed?.handle = handle;
        if (owed?.kept ?? false) handle.withdraw();
        unawaited(handle.whenTaken.then((_) => owesNoMore(itemId)));
      });
      owesNoMore(itemId);
      return result;
    } on Object {
      if (_accountGone) {
        // Also where the call had ended before its account did.
        keepOwed();
      } else {
        owesNoMore(itemId);
      }
      rethrow;
    }
  }

  /// Follows the call's chat to [chat]: the one its send created, or the
  /// same chat under its server id.
  void followChat(Conversation? chat) => _chat = chat;

  /// Stops following the delegated turns still running; the chat goes on
  /// answering them.
  void close() {
    for (final turn in List.of(_turns)) {
      turn.close();
    }
  }

  /// Whether a send reaches the call's chat: the chat send writes to the
  /// open one.
  bool get _inCallChat =>
      _ref.mounted &&
      !_accountGone &&
      _ref.read(activeConversationProvider)?.id == _chat?.id;

  /// Waits while the chat is answering, whoever asked: an answer still
  /// running must stay the chat's last message, so it can be stopped. Words
  /// said meanwhile wait up to [_runningAnswerWait], then stay in captions.
  Future<void> _afterRunningAnswer() async {
    if (!_ref.read(isChatStreamingProvider)) return;
    final idle = Completer<void>();
    final subscription = _ref.listen<bool>(isChatStreamingProvider, (_, busy) {
      if (!busy && !idle.isCompleted) idle.complete();
    });
    try {
      await idle.future.timeout(_runningAnswerWait);
    } finally {
      subscription.close();
    }
  }

  static const _runningAnswerWait = Duration(minutes: 10);

  void _sent(ChatSendPlaceholderHandle handle) {
    final userMessageId = handle.userMessageId;
    if (userMessageId != null) _sentMessageIds.add(userMessageId);
    _sentMessageIds.add(handle.assistantMessageId);
  }

  /// The call's chat as the voice reads it; another chat open now is not
  /// the voice's to read.
  @override
  List<Map<String, String>> chatSnapshot() => _inCallChat
      ? realtimeChatSnapshot(_ref.read(chatMessagesProvider))
      : const [];

  /// Small talk said while the chat was answering, saved in order once it
  /// is not. Kept apart from the call's own writes, so a request made
  /// meanwhile still hears at once that the chat is busy.
  Future<void> _held = Future.value();

  @override
  Future<void> recordExchange(RealtimeVoiceExchange exchange) async {
    if (!_inCallChat) throw StateError("The call's chat is not open.");
    final itemId = _itemOf(exchange.userVoice);
    owes(itemId, exchange.userText);
    if (_ref.read(isChatStreamingProvider)) {
      _held = _held
          .then((_) => _afterRunningAnswer())
          .then((_) => _saveExchange(exchange))
          .catchError((Object _) {
            owesNoMore(itemId);
            notice(ChatVoiceModeNotice.transcriptNotSaved);
          });
      return;
    }
    await _held;
    await _saveExchange(exchange);
  }

  /// Asked right before words go out: the call's own chat is open, and whose
  /// the call is allows them ([VoiceCallAccount.speaks]).
  void _requireMaySpeak() {
    if (!_inCallChat || !(_account?.speaks() ?? true)) {
      throw StateError("The call's chat is not open.");
    }
  }

  EarlierMessagesYes? _takeFirstTurn() {
    final yes = _firstTurn;
    _firstTurn = null;
    return yes;
  }

  Future<void> _saveExchange(RealtimeVoiceExchange exchange) =>
      _owing(exchange.userVoice, exchange.userText, (placed) async {
        _requireMaySpeak();
        await _ref.read(chatVoiceSendProvider)(
          _ref,
          exchange.userText,
          contextAttachments: const [],
          voice: ChatSendVoiceContext.answered(
            userVoice: exchange.userVoice,
            reply: ChatVoiceReply(
              text: exchange.replyText,
              model: exchange.voiceModel,
              voice: exchange.replyVoice,
            ),
          ),
          onAssistantPlaceholderCreated: placed,
          agreed: _takeFirstTurn(),
        );
      });

  @override
  Future<DelegatedTurn> delegate(
    String text, {
    required Map<String, Object?> userVoice,
    String? spokenContext,
  }) => _owing(
    userVoice,
    text,
    (sent) => _delegate(
      text,
      sent,
      userVoice: userVoice,
      spokenContext: spokenContext,
    ),
  );

  Future<DelegatedTurn> _delegate(
    String text,
    void Function(ChatSendPlaceholderHandle) sent, {
    required Map<String, Object?> userVoice,
    required String? spokenContext,
  }) async {
    if (!_inCallChat) throw StateError("The call's chat is not open.");
    // A turn the call did not start is still answering; this one waits.
    if (_ref.read(isChatStreamingProvider)) return const _DeferredTurn();
    // What was said while that answer ran comes before this request.
    await _held;
    if (!_inCallChat) throw StateError("The call's chat is not open.");
    if (_ref.read(isChatStreamingProvider)) return const _DeferredTurn();
    _requireMaySpeak();
    final placed = Completer<String>();
    ChatSendPlaceholderHandle? placeholder;
    _ChatTurn? turn;
    var sendFailed = false;
    final sending = _ref.read(chatVoiceSendProvider)(
      _ref,
      text,
      toolIds: _ref.read(selectedToolIdsProvider),
      contextAttachments: const [],
      voice: ChatSendVoiceContext.delegated(
        userVoice: userVoice,
        spokenContext: spokenContext,
      ),
      onAssistantPlaceholderCreated: (handle) {
        sent(handle);
        placeholder = handle;
        if (!placed.isCompleted) placed.complete(handle.assistantMessageId);
      },
      agreed: _takeFirstTurn(),
    );
    unawaited(
      sending.then(
        (_) {
          if (!placed.isCompleted) {
            placed.completeError(StateError('The chat took no turn.'));
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!placed.isCompleted) {
            return placed.completeError(error, stackTrace);
          }
          // The answer was placed but its send failed: it will not finish,
          // and the chat must not keep showing it as running.
          if (_ref.mounted) recoverFailedChatSend(_ref, error, placeholder);
          sendFailed = true;
          turn?.sendFailed();
        },
      ),
    );
    final assistantMessageId = await placed.future;
    final chatTurn = turn = _follows(assistantMessageId);
    if (sendFailed) chatTurn.sendFailed();
    return chatTurn;
  }

  /// The turn that answers in message [assistantMessageId].
  _ChatTurn _follows(String assistantMessageId) {
    final turn = _ChatTurn(_ref, assistantMessageId, onClosed: _turns.remove);
    _turns.add(turn);
    return turn;
  }

  @visibleForTesting
  DelegatedTurn follows(String assistantMessageId) =>
      _follows(assistantMessageId);

  @override
  Future<void> mergeSpeech(
    String assistantMessageId,
    Map<String, Object?> voice,
  ) async {
    // The answer is in the call's chat, open or not.
    final chat = _chat;
    if (chat == null || !_ref.mounted || _accountGone) return;
    final ChatDatabaseRepository repository = _ref.read(
      chatDatabaseRepositoryProvider,
    );
    final location = await repository.resolveChat(
      chat.id,
      preferred: chatStorageKindOf(chat),
    );
    if (!_ref.mounted || _accountGone) return;
    if (_ref.read(activeConversationProvider)?.id == _chat?.id) {
      _ref
          .read(chatMessagesProvider.notifier)
          .updateMessageById(
            assistantMessageId,
            (message) => message.copyWith(
              metadata: {...?message.metadata, kMessageVoiceMetadataKey: voice},
            ),
          );
    }
    if (location == null) return;
    final syncs = location.storage == ChatStorageKind.openWebUi;
    var written = false;
    await _ref.read(chatLocksProvider).runExclusive(chat.id, () async {
      if (!_ref.mounted || _accountGone) return;
      written = await location.database.chatsDao.patchMessageVoice(
        chat.id,
        assistantMessageId,
        voice: voice,
        updatedAt: _ref.read(syncClockProvider).nowEpochSeconds(),
        enqueueUpdate: syncs,
      );
    });
    if (!written || !syncs || !_ref.mounted || _accountGone) return;
    try {
      await _ref
          .read(syncEngineProvider.notifier)
          .drainNowForDatabase(location.database);
    } catch (error) {
      // The update is queued; a later drain pushes it.
      DebugLogger.warning(
        'voice-merge-drain-failed',
        scope: 'realtime/host',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  @override
  void notice(ChatVoiceModeNotice notice) {
    // Then [keepOwed] says it.
    if (!_accountGone) _onNotice(notice);
  }
}

/// The chat as a realtime voice reads it: the user's words, and each answer
/// labeled with its state, so the voice can tell finished work from work it
/// only said was coming. What was spoken is marked as past speech.
List<Map<String, String>> realtimeChatSnapshot(List<ChatMessage> messages) {
  final snapshot = <Map<String, String>>[];
  for (final message in messages) {
    if (message.metadata?['archivedVariant'] == true) continue;
    if (message.role == 'user') {
      if (message.content.trim().isNotEmpty) {
        snapshot.add({'role': 'user', 'content': message.content});
      }
      continue;
    }
    if (message.role != 'assistant') continue;
    final replay = voiceReplayFor(message);
    if (replay.spokenOnly) {
      if (replay.speech.isNotEmpty) {
        snapshot.add({
          'role': 'assistant',
          'content': replay.speech.join('\n'),
        });
      }
      continue;
    }
    final state = _answerState(message);
    final answer = state == DelegatedTurnState.completed
        ? _answerText(message)
        : '';
    snapshot.add({
      'role': 'assistant',
      'content': [
        '[Chat model answer; message ${message.id}; ${state.name}]',
        if (answer.isNotEmpty) answer,
        ...replay.speech,
      ].join('\n'),
    });
  }
  return snapshot;
}

DelegatedTurnState _answerState(ChatMessage message) {
  if (message.error != null) return DelegatedTurnState.failed;
  if (findPendingOpenWebUiToolPrompt([message]) != null ||
      _hermesAwaitsUser(message)) {
    return DelegatedTurnState.approval;
  }
  return assistantMessageResponseCompleted(message)
      ? DelegatedTurnState.completed
      : DelegatedTurnState.working;
}

/// Whether a Hermes answer waits for the user: an approval, or a question it
/// asked, both answered in the chat.
bool _hermesAwaitsUser(ChatMessage message) {
  final metadata = message.metadata;
  if (metadata?['transport'] != kHermesTransport) return false;
  final approval = metadata?[kHermesApprovalMeta];
  if (approval is Map &&
      (approval['state'] == null ||
          approval['state'] == 'pending' ||
          approval['state'] == 'resolving')) {
    return true;
  }
  final decision = metadata?[kHermesDecisionMeta];
  return decision is Map && decision['state'] == 'pending';
}

/// The chat as a GPT-Live voice starts with: the newest messages as plain
/// text, within the bounds Hermes's own client keeps (24 messages, 1200
/// characters each, 6000 in all).
List<Map<String, Object?>> gptLiveHistory(List<ChatMessage> messages) {
  const maxMessages = 24;
  const maxMessageCharacters = 1200;
  var budget = 6000;
  final history = <Map<String, Object?>>[];
  for (final message in messages.reversed) {
    if (history.length >= maxMessages || budget <= 0) break;
    if (message.metadata?['archivedVariant'] == true) continue;
    final user = message.role == 'user';
    if (!user && message.role != 'assistant') continue;
    if (!user && !assistantMessageResponseCompleted(message)) continue;
    var text = user ? message.content.trim() : _answerText(message);
    if (text.isEmpty) continue;
    final limit = budget < maxMessageCharacters ? budget : maxMessageCharacters;
    if (text.length > limit) text = text.substring(0, limit);
    budget -= text.length;
    history.insert(0, {
      'type': 'message',
      'role': message.role,
      'content': [
        {'type': user ? 'input_text' : 'output_text', 'text': text},
      ],
    });
  }
  return history;
}

/// The answer as the voice should read it: the reply without its reasoning
/// and tool blocks.
String _answerText(ChatMessage message) =>
    ConduitMarkdownPreprocessor.removeAllDetails(message.content).trim();

/// A delegated turn running in the chat, followed through its answer.
final class _ChatTurn implements DelegatedTurn {
  _ChatTurn(
    this._ref,
    this.assistantMessageId, {
    required void Function(_ChatTurn) onClosed,
  }) : _onClosed = onClosed {
    _subscription = _ref.listen<List<ChatMessage>>(
      chatMessagesProvider,
      (_, messages) => _follow(messages),
    );
    _follow(_ref.read(chatMessagesProvider));
  }

  final Ref _ref;
  final void Function(_ChatTurn) _onClosed;
  late final ProviderSubscription<List<ChatMessage>> _subscription;
  final _changes = StreamController<DelegatedTurnState>.broadcast();
  var _cancelled = false;
  var _stopping = false;
  var _sendFailed = false;

  @override
  final String assistantMessageId;

  @override
  var state = DelegatedTurnState.working;

  @override
  var answer = '';

  void _follow(List<ChatMessage> messages) {
    if (_changes.isClosed || _stopping) return;
    final message = messages
        .where((message) => message.id == assistantMessageId)
        .firstOrNull;
    var next = _cancelled
        ? DelegatedTurnState.cancelled
        : message == null
        ? DelegatedTurnState.working
        : _answerState(message);
    if (_sendFailed &&
        (next == DelegatedTurnState.working ||
            next == DelegatedTurnState.approval)) {
      next = DelegatedTurnState.failed;
    }
    if (next == DelegatedTurnState.completed && message != null) {
      answer = _answerText(message);
    }
    if (next == state) return;
    state = next;
    _changes.add(next);
    if (next == DelegatedTurnState.completed ||
        next == DelegatedTurnState.failed ||
        next == DelegatedTurnState.cancelled) {
      close();
    }
  }

  /// The send behind this answer failed after placing it.
  void sendFailed() {
    if (_changes.isClosed) return;
    _sendFailed = true;
    _follow(_ref.read(chatMessagesProvider));
  }

  @override
  void close() {
    if (_changes.isClosed) return;
    _subscription.close();
    unawaited(_changes.close());
    _onClosed(this);
  }

  @override
  Stream<DelegatedTurnState> get changes => _changes.stream;

  /// Stops the answer once the chat's stop ends no other, also after the call
  /// has let go of the turn.
  void _stopOnceAlone() {
    var asking = false;
    var changed = false;
    late final ProviderSubscription<List<ChatMessage>> watch;
    void look(List<ChatMessage> messages) {
      final answer = messages
          .where((message) => message.id == assistantMessageId)
          .firstOrNull;
      if (answer == null) return;
      if (asking) {
        changed = true;
        return;
      }
      if (!answer.isStreaming) return watch.close();
      asking = true;
      changed = false;
      // Not while the chat tells of the change. Another answer can start
      // before that: then the next change is looked at again.
      scheduleMicrotask(() async {
        if (!_ref.mounted) return watch.close();
        final asked = await _askStop();
        asking = false;
        if (asked != null) return watch.close();
        if (!changed) return;
        if (!_ref.mounted) return watch.close();
        look(_ref.read(chatMessagesProvider));
      });
    }

    // A provider's own listening pauses while nobody watches it, as the call's
    // may once it is over.
    watch = _ref.container.listen(
      chatMessagesProvider,
      (_, messages) => look(messages),
    );
    // The other answer can have ended as the first ask was out.
    look(_ref.read(chatMessagesProvider));
  }

  Future<bool?> _askStop() => _ref
      .read(stopOneAnswerProvider)(assistantMessageId)
      .timeout(stopAnswerWait, onTimeout: () => false)
      .catchError((Object _) => false);

  Future<DelegatedStop>? _stop;

  @override
  Future<DelegatedStop> cancel({bool owed = false}) =>
      _stop ??= _cancel(owed: owed).then((stop) {
        if (stop == DelegatedStop.notAsked) _stop = null;
        return stop;
      });

  Future<DelegatedStop> _cancel({required bool owed}) async {
    if (_changes.isClosed || !_ref.mounted) return DelegatedStop.stopped;
    final answer = _ref
        .read(chatMessagesProvider)
        .where((message) => message.id == assistantMessageId)
        .firstOrNull;
    // One that only waits for the user has nothing to stop.
    final waits = answer != null && !answer.isStreaming;
    // The chat shows it ended at once: what came of the stop is told, not that.
    _stopping = true;
    final asked = waits ? true : await _askStop();
    _stopping = false;
    if (asked == null) {
      if (owed) _stopOnceAlone();
      if (_ref.mounted) _follow(_ref.read(chatMessagesProvider));
      return DelegatedStop.notAsked;
    }
    _cancelled = true;
    if (_ref.mounted) _follow(_ref.read(chatMessagesProvider));
    return asked ? DelegatedStop.stopped : DelegatedStop.unconfirmed;
  }
}

/// A request the chat could not take now; nothing was sent.
final class _DeferredTurn implements DelegatedTurn {
  const _DeferredTurn();

  @override
  String? get assistantMessageId => null;

  @override
  DelegatedTurnState get state => DelegatedTurnState.deferred;

  @override
  Stream<DelegatedTurnState> get changes => const Stream.empty();

  @override
  String get answer => '';

  @override
  Future<DelegatedStop> cancel({bool owed = false}) async =>
      DelegatedStop.stopped;

  @override
  void close() {}
}
