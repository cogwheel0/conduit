/// What a message box holds beside its words, for the chat it shows: files
/// (`attachedFilesProvider`), and web pages, notes and knowledge
/// (`contextAttachmentsProvider`). Both follow the draft that the words belong
/// to (`composerDraftKey`): another chat's stay aside with it, and are back when
/// it is, as long as the app runs.
library;

import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show messageBoxesProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show hermesConnectionOfChat;
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show isHermesModel;
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart'
    show hermesDraftOwnerProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        HermesConnectionSave,
        hermesActiveConnectionIdProvider,
        hermesConfigProvider;
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show isNativeHermesConversation;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

/// Whose items a box holds: an open chat's, by its scoped id, or a new chat's,
/// by what tells the drafts of new chats apart. With Hermes, [owner] is whose
/// drafts they are (`HermesConnectionStore.draftOwner`): two of its connections
/// can have a chat of the same id, and one can have another owner than before.
typedef BoxDraft = ({
  String? chat,
  String newChat,
  bool temporary,
  String owner,
});

/// Hears what becomes of the boxes' items, to store them with their drafts.
abstract interface class DraftBoxesWatcher {
  /// A box holds other items than before, or shows another draft.
  void changed();
  void moved(String from, String to);
  void forgotten(String scopedId, {String? owner});

  /// The drafts that [went] takes are not stored any more, nor to be.
  void clearedHermes(bool Function(BoxDraft draft) went);

  /// Deletes the copies of files that nothing holds any more.
  Future<void> sweep();

  /// The boxes are about to be emptied, though nobody took anything out.
  void leaving();

  /// Whether the file at [filePath] is stored with its draft, and so is there
  /// again with it.
  bool keeps(String filePath);
}

final draftBoxesProvider = Provider(DraftBoxes.new);

/// The boxes, asked and told together of what becomes of a chat, without
/// building one: with nothing in it, it is not needed for that.
class DraftBoxes {
  DraftBoxes(this._ref);

  final Ref _ref;
  final _boxes = <DraftBox<Object>>{};
  final _whenEmpty = <void Function()>{};
  final _beforeOpening = <void Function()>{};

  bool _apart = false;
  DraftBoxesWatcher? watcher;

  /// Whether a new chat's boxes hold something. Asked by the temporary switch
  /// (`TemporaryChatEnabled`): they watch that, and so cannot be watched by it.
  bool get heldInNewChat =>
      _boxes.any((box) => box._shown?.chat == null && box._items.isNotEmpty);

  /// What the box of [T] holds, for every chat.
  Iterable<T> held<T extends Object>() => [
    for (final box in _boxes.whereType<DraftBox<T>>())
      for (final items in [box._items, ...box._aside.values]) ...items,
  ];

  /// What the box of [T] holds, by draft.
  Map<BoxDraft, List<T>> drafts<T extends Object>() => {
    for (final box in _boxes.whereType<DraftBox<T>>()) ...{
      ...box._aside,
      ?box._shown: box._items,
    },
  };

  /// The draft that the box of [T] shows.
  BoxDraft? shownBy<T extends Object>() =>
      _boxes.whereType<DraftBox<T>>().firstOrNull?._shown;

  /// Gives the box of [T] what [draft] held when it was stored, before what is
  /// there by now.
  void restore<T extends Object>(BoxDraft draft, List<T> items) {
    for (final box in _boxes.whereType<DraftBox<T>>()) {
      box._restore(draft, items);
    }
  }

  /// Runs [empty] when the boxes are emptied; the answer ends that.
  void Function() whenEmpty(void Function() empty) {
    _whenEmpty.add(empty);
    return () => _whenEmpty.remove(empty);
  }

  void _emptied() {
    if (_boxes.any((box) => box._items.isNotEmpty)) return;
    for (final empty in [..._whenEmpty]) {
      empty();
    }
  }

  /// Runs [leaving] before a chat is opened ([opening]), while everything is
  /// still the one's on screen; the answer ends that.
  void Function() beforeOpening(void Function() leaving) {
    _beforeOpening.add(leaving);
    return () => _beforeOpening.remove(leaving);
  }

  /// [chat] is about to be opened. Without this word a chat that follows a new
  /// one is the one its send made, and keeps what the boxes hold.
  void opening(Conversation chat) {
    for (final leaving in [..._beforeOpening]) {
      leaving();
    }
    for (final box in _boxes) {
      box._opening = conversationScopedId(chat);
    }
  }

  /// Runs [send], whose message was not written in the box: the chat that it
  /// makes over New Chat leaves what the boxes hold there, as it leaves the
  /// words.
  Future<void> apart(Future<void> Function() send) async {
    _apart = true;
    try {
      await send();
    } finally {
      // A box nobody shows has not taken note of that chat yet.
      if (_ref.mounted) {
        for (final box in [..._boxes]) {
          try {
            box._takeNote();
          } catch (error, stackTrace) {
            // The message is sent all the same.
            DebugLogger.error(
              'box-not-worked-out',
              scope: 'chat/draft-boxes',
              error: error,
              stackTrace: stackTrace,
            );
          }
        }
      }
      _apart = false;
    }
  }

  /// Empties every box, though nobody took anything out.
  void leave() {
    watcher?.leaving();
    for (final box in [..._boxes]) {
      box.clearEverywhere();
    }
  }

  /// The account goes, and with it what the boxes of type [B] hold for any
  /// chat. A box outlives the invalidation of its provider, with all it holds.
  void discard<B extends DraftBox<Object>>() {
    watcher?.leaving();
    for (final box in _boxes.whereType<B>()) {
      box._discard();
    }
    _emptied();
  }

  /// The chat [from] goes on as [to] (scoped ids), whether or not it is the one
  /// shown.
  void moved(String from, String to) {
    watcher?.moved(from, to);
    for (final box in _boxes) {
      box._moved(from, to);
    }
  }

  /// The chats that could not be stored, each with its new chat's draft.
  final _notStored = <String, BoxDraft>{};

  /// [chat], which a new chat's first message began, could not be stored: once
  /// it is left nothing can open it. What is in its boxes by then is New Chat's
  /// again, before what was put in there since.
  void notStored(Conversation chat) {
    // Only a server's model stores one so.
    final newChat = '\n${chat.folderId ?? ''}';
    final draft = (chat: null, newChat: newChat, temporary: false, owner: '');
    for (final box in _boxes) {
      box._takeNote();
      box._backToNewChat(conversationScopedId(chat), draft);
    }
    // Still open, it goes by its bare id: it has lost the mark of its store.
    _notStored[chat.id] = draft;
    watcher?.changed();
  }

  /// Whether something waits in the boxes of the chat [scopedId], shown or
  /// aside.
  bool holds(String scopedId) => _boxes.any((box) => box._holds(scopedId));

  /// The chat [scopedId] is deleted, and so is what waited in its boxes: for a
  /// Hermes chat only [owner]'s, as another connection can have that id too.
  void forget(String scopedId, {String? owner}) {
    for (final box in _boxes) {
      box._forget(scopedId, owner);
    }
    watcher?.forgotten(scopedId, owner: owner);
  }

  /// What waits in the boxes for a Hermes owner that is [gone] goes, whether or
  /// not its chat is shown.
  void clearHermes(bool Function(String owner) gone) {
    bool goes(BoxDraft draft) => draft.owner.isNotEmpty && gone(draft.owner);
    for (final box in _boxes) {
      // Else it is worked out amid this, and puts aside what it showed.
      box._takeNote();
      [...box._aside.keys, ?box._shown].where(goes).forEach(box._forgetDraft);
    }
    watcher?.clearedHermes(goes);
  }

  /// [forget] for a chat asked for by [id], scoped or not: one without a
  /// storage names an Open WebUI chat, or one that is stored nowhere.
  void forgetSelection(String id) {
    forget(id);
    if (ChatStorageIdentity.parse(id).storage == null) {
      forget(
        ChatStorageIdentity(rawId: id, storage: ChatStorageKind.openWebUi)
            .scopedId,
      );
    }
  }
}

abstract class DraftBox<T extends Object> extends Notifier<List<T>> {
  DraftBox({this.followsChats = true});

  /// The app's box does. A chat session's belongs to its one chat.
  final bool followsChats;

  /// Whether a Hermes model takes them. Else they stay behind where the app
  /// settles a new chat on one.
  bool get goWithHermes => true;

  final _aside = <BoxDraft, List<T>>{};
  BoxDraft? _shown;
  String? _chatId;

  /// The chat about to be opened, until the box shows a chat.
  String? _opening;

  /// The state, for who asks while it is worked out.
  List<T> _items = const [];

  /// Items that came back with a new chat's draft. They are that draft's; those
  /// added since are the chat's that is begun.
  Set<T> _cameBack = Set.identity();

  @override
  List<T> build() {
    ref.read(draftBoxesProvider)._boxes.add(this);
    return _items = followsChats ? _itemsHere() : const [];
  }

  List<T> _itemsHere() {
    final scopedId = ref.watch(
      activeConversationProvider.select(
        (chat) => chat == null ? null : conversationScopedId(chat),
      ),
    );
    final newChat = scopedId == null ? _newChatDraft() : '';
    final hermes = scopedId == null
        ? newChat.startsWith(_hermes)
        : ref.watch(activeConversationProvider.select(isNativeHermesConversation));
    final own = hermes && scopedId != null
        ? hermesConnectionOfChat(ref.watch, ref.watch(activeConversationProvider))
        : null;
    final owner = own != null
        ? HermesConnectionStore.draftOwner(own) ?? ''
        : hermes
        ? ref.watch(hermesDraftOwnerProvider) ?? ''
        : '';
    final left = _shown;
    final leftId = _chatId;
    _chatId = ref.read(activeConversationProvider)?.id;
    final next = (
      chat: scopedId,
      newChat: newChat,
      temporary: scopedId == null && ref.watch(temporaryChatEnabledProvider),
      owner: owner,
    );
    if (left == next) return _items;
    final told = ref.read(draftBoxesProvider);
    final opened = scopedId != null && _opening == scopedId;
    if (scopedId != null) _opening = null;
    _shown = next;
    final items = _items;
    if (left == null) {
      told.watcher?.changed();
      return items;
    }

    final bool Function(T) goesAlong;
    if (left.owner.isNotEmpty &&
        left.owner != owner &&
        (owner.isNotEmpty && left.chat != null && left.chat == scopedId ||
            ref
                .read(hermesConfigProvider.notifier)
                .draftOwnerGone(left.owner))) {
      // The same chat, or a new one, for somebody else.
      goesAlong = (_) => false;
    } else if (scopedId == null &&
        left.temporary &&
        !next.temporary &&
        !ref.read(temporaryChatEnabledProvider.notifier).setByHand) {
      // Another new chat, which is stored: not what was put in a temporary one.
      goesAlong = (_) => false;
    } else if (left.chat == null &&
        scopedId == null &&
        left.newChat == newChat) {
      // Its temporary switch was turned: what is shown stays, as the words do.
      goesAlong = (_) => true;
    } else if (scopedId == null) {
      // A new chat whose model the app settled late takes what was put in it
      // since it began, unless words typed there stay behind.
      final settled =
          left.chat == null &&
          _folderOf(left.newChat) == _folderOf(newChat) &&
          !ref.read(isManualModelSelectionProvider) &&
          !ref.read(messageBoxesProvider).typedInNewChat;
      final taken = goWithHermes || !newChat.startsWith(_hermes);
      goesAlong = (item) => settled && taken && !_cameBack.contains(item);
    } else {
      // The new chat a send just made, or the same chat under another id.
      final same =
          !opened &&
          (left.chat == null && !told._apart ||
              leftId == _chatId ||
              (ref
                      .read(activeConversationInPlaceRemapProvider)
                      ?.matches(leftId, _chatId) ??
                  false));
      goesAlong = (_) => same;
    }
    final goes = items.where(goesAlong).toList();
    final stays = [
      for (final item in items)
        if (!goes.any((other) => identical(other, item))) item,
    ];
    if (stays.isNotEmpty) {
      final newChat = told._notStored[left.chat];
      _aside[newChat ?? left] = newChat == null
          ? [...?_aside[left], ...stays]
          : _joined(stays, _aside[newChat]);
    }
    final back = _aside.remove(next) ?? <T>[];
    _cameBack = Set.identity()..addAll(scopedId == null ? back : const []);
    told.watcher?.changed();
    return [...back, ...goes];
  }

  /// As the scope of `resolveComposerDraftContext`: a new chat with a Hermes
  /// model has a draft of its own, and so has one in a folder.
  String _newChatDraft() {
    final model = ref.watch(selectedModelProvider);
    final hermes = model != null && isHermesModel(model)
        ? '$_hermes${ref.watch(hermesActiveConnectionIdProvider)}'
        : '';
    return '$hermes\n${ref.watch(newChatDraftFolderProvider) ?? ''}';
  }

  static const _hermes = 'hermes:';

  static String _folderOf(String newChat) => newChat.split('\n').last;

  @override
  set state(List<T> items) {
    final had = state.isNotEmpty;
    super.state = _items = items;
    final told = ref.read(draftBoxesProvider);
    if (had && items.isEmpty) told._emptied();
    told.watcher?.changed();
  }

  /// Works the box out for the chat open now.
  void _takeNote() => state;

  void _discard() {
    _aside.clear();
    _items = const [];
    _cameBack = Set.identity();
  }

  void _moved(String from, String to) {
    BoxDraft now(BoxDraft draft) => (
      chat: to,
      newChat: draft.newChat,
      temporary: draft.temporary,
      owner: draft.owner,
    );
    if (_shown case final shown? when shown.chat == from) _shown = now(shown);
    for (final draft in _asideOf(from)) {
      _aside[now(draft)] = _aside.remove(draft)!;
    }
  }

  void _backToNewChat(String scopedId, BoxDraft draft) {
    final items = [
      for (final left in _asideOf(scopedId)) ..._aside.remove(left)!,
    ];
    if (items.isEmpty) return;
    if (_shown == draft) {
      _cameBack.addAll(items);
      state = _joined(items, state);
    } else {
      _aside[draft] = _joined(items, _aside[draft]);
    }
  }

  List<T> _joined(List<T> items, List<T>? since) => [
    ...items,
    for (final item in since ?? <T>[])
      if (!items.any((other) => sameThing(item, other))) item,
  ];

  /// Whether a box takes only one of the two.
  @protected
  bool sameThing(T one, T other) => false;

  void _restore(BoxDraft draft, List<T> items) {
    if (items.isEmpty) return;
    if (_shown != draft) {
      _aside[draft] = [...items, ...?_aside[draft]];
      return;
    }
    if (draft.chat == null) _cameBack.addAll(items);
    state = [...items, ...state];
  }

  void _forget(String scopedId, String? owner) => {
    ..._asideOf(scopedId),
    if (_shown case final shown? when shown.chat == scopedId) shown,
  }.where((draft) => draft.owner == (owner ?? draft.owner)).forEach(_forgetDraft);

  void _forgetDraft(BoxDraft draft) {
    final items = [...?_aside.remove(draft)];
    if (_shown == draft) {
      items.addAll(state);
      state = const [];
    }
    if (items.isNotEmpty) forgotten(items);
  }

  /// The chat of [items] is gone.
  @protected
  void forgotten(List<T> items) {}

  bool _holds(String scopedId) =>
      _shown?.chat == scopedId && _items.isNotEmpty ||
      _asideOf(scopedId).any((draft) => _aside[draft]!.isNotEmpty);

  /// The drafts of the chat [scopedId] that have something aside.
  List<BoxDraft> _asideOf(String scopedId) => [
    for (final draft in _aside.keys)
      if (draft.chat == scopedId) draft,
  ];

  /// The items of every chat, the shown one's first.
  Iterable<T> get everywhere =>
      _aside.values.fold(state, (all, items) => all.followedBy(items));

  /// The items beside [item] in its own chat's box, itself included: the shown
  /// one's when it is in none.
  List<T> boxOf(T? item) =>
      _aside.values
          .where((items) => items.any((entry) => identical(entry, item)))
          .firstOrNull ??
      state;

  bool isAside(T? item) => item != null && !identical(boxOf(item), state);

  /// Whether [item]'s chat is the open one. Not the same as not aside: who
  /// hears of the next chat before this box does still finds the last one's
  /// items in it.
  bool isInOpenChat(T? item) {
    if (isAside(item)) return false;
    final open = ref.read(activeConversationProvider);
    return !followsChats ||
        _shown?.chat == (open == null ? null : conversationScopedId(open));
  }

  /// Empties every chat's box, as when the account goes.
  void clearEverywhere() {
    ref.read(draftBoxesProvider).watcher?.leaving();
    _aside.clear();
    state = const [];
  }

  /// Takes exactly [items] out, whichever chat's box they are in by now.
  void releaseIdentical(Iterable<T> items) {
    final released = items.toList(growable: false);
    if (released.isEmpty) return;
    changeAll(
      (held) => [
        for (final entry in held)
          if (!released.any((candidate) => identical(candidate, entry))) entry,
      ],
    );
  }

  /// [next] stands for [previous] from now on.
  @protected
  void replaced(T previous, T next) {
    if (_cameBack.remove(previous)) _cameBack.add(next);
  }

  /// Changes every box by [change], and tells of the shown one alone.
  @protected
  void changeAll(List<T> Function(List<T> items) change) {
    _aside
      ..updateAll((_, items) => change(items))
      ..removeWhere((_, items) => items.isEmpty);
    ref.read(draftBoxesProvider).watcher?.changed();
    final items = change(state);
    if (items.length != state.length ||
        items.indexed.any((entry) => !identical(entry.$2, state[entry.$1]))) {
      state = items;
    }
  }
}
