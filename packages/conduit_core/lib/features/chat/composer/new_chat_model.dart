import 'dart:async';

import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import '../../../models/model.dart';
import '../../../providers/app_providers.dart';
import '../../../providers/chat_picks_session.dart';
import '../../../utils/debug_logger.dart';
import '../providers/chat_providers.dart';
import 'composer_draft_context.dart';
import 'draft_model.dart';
import 'stored_composer_item.dart';

/// What the draft of a new chat says of the model its words are for.
final class DraftsModel {
  DraftsModel(this._model) : _asked = null;

  /// It is being read.
  DraftsModel.asked() : _asked = Completer();

  final Completer<void>? _asked;
  StoredComposerModel? _model;

  /// Until it has [answered].
  bool get isAsked => !(_asked?.isCompleted ?? true);
  Future<void> get answered => _asked?.future ?? Future.value();

  /// Null for none, also where that could not be read.
  StoredComposerModel? get model => _model;

  void _answer(StoredComposerModel? model) {
    if (!isAsked) return;
    _model = model;
    _asked!.complete();
  }
}

/// The model that New Chat's unsent words were written for, once they are in its
/// message box again. New Chat then has a model of its own, as a saved chat does
/// ([chatModelNow]): while that is looked for Send waits, and once it is gone
/// Send asks for another.
final waitingModelProvider =
    NotifierProvider<
      WaitingModel,
      ({Object conversation, StoredComposerModel model})?
    >(WaitingModel.new);

class WaitingModel
    extends Notifier<({Object conversation, StoredComposerModel model})?> {
  @override
  ({Object conversation, StoredComposerModel model})? build() {
    _asks = null;
    return null;
  }

  Object get _conversation =>
      ref.read(chatPicksSessionProvider.notifier).conversation;

  /// The draft on show while it is read. No state: that begins wherever New Chat
  /// comes on show, also while something is built. Only who sends asks for it.
  ({Object conversation, DraftsModel draft})? _asks;

  void _ask(DraftsModel draft) =>
      _asks = (conversation: _conversation, draft: draft);

  void _answered(DraftsModel draft) {
    if (!identical(_asks?.draft, draft)) return;
    _asks = null;
    ref.notifyListeners();
  }

  /// The new chat on show is for [model].
  void wait(StoredComposerModel model) =>
      state = (conversation: _conversation, model: model);

  /// Somebody picked one: that counts, also for who waits for the draft on show.
  void picked() {
    if (_asks case (:final conversation, :final draft)) {
      // The model is selected right after this.
      scheduleMicrotask(() {
        if (!ref.mounted || !identical(conversation, _conversation)) return;
        final picks = ref.read(isManualModelSelectionProvider.notifier);
        final pick = picks.pickedFor == PickedFor.words
            ? picks.pickIn(ref.read(activeConversationProvider))
            : null;
        if (pick != null) draft._answer(storedModel(ref.read, pick));
      });
    }
    _asks = null;
    state = null;
  }

  /// The new chat on show is for no model of its own.
  void _over() => state = null;
}

/// What the new chat on show waits for, if anything.
StoredComposerModel? waitingModel(ChatModelRead read) {
  final waiting = read(waitingModelProvider);
  final shown = read(chatPicksSessionProvider.notifier).conversation;
  return identical(waiting?.conversation, shown) ? waiting!.model : null;
}

/// What the draft of the new chat on show says, or is asked just now: until then
/// what is selected may be the last chat's, and nothing goes there.
DraftsModel draftsModel(ChatModelRead read) {
  final model = waitingModel(read);
  final asks = read(waitingModelProvider.notifier)._asks;
  final shown = read(chatPicksSessionProvider.notifier).conversation;
  return model == null &&
          asks != null &&
          asks.draft.isAsked &&
          identical(asks.conversation, shown)
      ? asks.draft
      : DraftsModel(model);
}

/// Keeps the model somebody picks for a new chat with what is written there, and
/// has that chat wait for it when the words are shown again: after a start, on a
/// folder's page, or back from another chat.
///
/// Without an account New Chat goes on with the model used last, and that counts as
/// picked: there is no usual one that everything goes to, but other connections.
///
/// The host's start holds it. Hermes' words have a place of their own, which says
/// whose they are. Where each window has a model of its own, the windows do this.
final newChatModelProvider = Provider<void>((ref) {
  if (ref.watch(windowsKeepDraftsProvider)) return;
  final keeper = _Keeper(ref);
  // Not [Ref.listen]: a provider that nobody watches has its listeners paused.
  final container = ref.container;
  final listening = [
    container.listen(composerDraftContextProvider, (_, _) => keeper.look()),
    container.listen(chatPicksSessionProvider, (_, _) => keeper.look()),
    container.listen(selectedModelProvider, (_, _) => keeper.keep()),
    container.listen(isManualModelSelectionProvider, (_, picked) {
      if (picked) return keeper.keep();
      if (!keeper._givesWay) keeper.ask();
    }),
    container.listen(activeConversationProvider, (_, _) => keeper.used()),
  ];
  ref.onDispose(() {
    for (final one in listening) {
      one.close();
    }
  });
  keeper.look();
});

final class _Keeper {
  _Keeper(this._ref);

  final Ref _ref;
  ({ComposerDraftKey place, Object conversation})? _shown;

  /// Whether the draft on show has said which model its words are for. Until then
  /// nothing is stored over that: here alone it is asked, as New Chat comes on show
  /// and once a pick in it doesn't count any more, whoever ended that.
  bool _known = false;
  int _asked = 0;

  /// It could not be read: a pick asks again, to be stored.
  bool _failed = false;

  /// The usual model gives way to the draft's, which is known then.
  bool _givesWay = false;

  /// The model used last in this run: picked, or that of the last chat shown.
  String? _used;

  T _read<T>(ProviderListenable<T> provider) => _ref.container.read(provider);

  /// The new chat on show whose words are kept; none for any other chat.
  ComposerDraftContext? get _place {
    final draft = _read(composerDraftContextProvider);
    return _read(activeConversationProvider) != null ||
            draft.chatId.isNotEmpty ||
            draft.temporary ||
            draft.store == null ||
            draft.owner.backend == 'hermes'
        ? null
        : draft;
  }

  /// What the model selected was picked for, if it was.
  PickedFor? get _pickedFor => _read(isManualModelSelectionProvider)
      ? _read(isManualModelSelectionProvider.notifier).pickedFor
      : null;

  Model? get _picked =>
      _pickedFor == PickedFor.words ? _read(selectedModelProvider) : null;

  /// [_picked], or the one used last where that goes on ([newChatModelProvider]).
  Model? _chosenFor(ComposerDraftContext place) {
    if (_pickedFor != null) return _picked;
    final shown = _read(selectedModelProvider);
    return place.owner.account == 'local' && shown?.id == _used ? shown : null;
  }

  void used() {
    if (_read(activeConversationProvider) == null) return;
    _used = _read(selectedModelProvider)?.id ?? _used;
  }

  void look() {
    final place = _place;
    final shown = place == null
        ? null
        : (
            place: composerDraftKey(place),
            conversation: _read(
              chatPicksSessionProvider.notifier,
            ).conversation,
          );
    if (shown == _shown) return;
    _shown = shown;
    ask();
  }

  void ask() {
    _known = _failed = false;
    final asked = ++_asked;
    final place = _place;
    if (place == null) return;
    final draft = DraftsModel.asked();
    final waiting = _read(waitingModelProvider.notifier);
    if (_pickedFor case null || PickedFor.usual) waiting._ask(draft);
    unawaited(
      _quietly(() => _show(place, asked, draft)).whenComplete(() {
        // Whoever sends goes on, also where it could not be read.
        draft._answer(null);
        if (!_ref.mounted) return;
        waiting._answered(draft);
        if (_asked == asked) _failed = !_known;
      }),
    );
  }

  Future<void> _show(
    ComposerDraftContext place,
    int asked,
    DraftsModel draft,
  ) async {
    final store = place.store!;
    final model = await store.readModel(place.scope, place.chatId);
    try {
      if (model == null) {
        await store.forgetModelOfNothing(place.scope, place.chatId);
      }
      if (_ref.mounted && _asked == asked && _place != null) _apply(model);
    } finally {
      // Whoever waited finds that model selected.
      draft._answer(model);
    }
  }

  /// Has the new chat on show go to [model], which its draft says, if any.
  void _apply(StoredComposerModel? model) {
    _known = true;
    switch (_pickedFor) {
      case null:
        break;
      // One picked meanwhile is for these words, too.
      case PickedFor.words:
        return keep();
      case PickedFor.chatAlone:
        return;
      case PickedFor.usual:
        if (model == null) return;
    }
    final waiting = _read(waitingModelProvider.notifier);
    if (model == null) {
      // The last place's, of the same new chat.
      if (waitingModel(_read) != null) waiting._over();
      return keep();
    }
    if (_read(reviewerModeProvider)) return;
    waiting.wait(model);
    if (_pickedFor == PickedFor.usual) {
      _givesWay = true;
      _read(isManualModelSelectionProvider.notifier).set(false);
      _givesWay = false;
    }
    _used = model.id;
    showChatModel(_ref);
  }

  void keep() {
    used();
    if (_picked case final picked?) _used = picked.id;
    if (!_known) {
      if (_failed && _picked != null) ask();
      return;
    }
    final place = _place;
    final model = place == null ? null : _chosenFor(place);
    if (place == null || model == null || waitingModel(_read) != null) return;
    final stored = storedModel(_read, model);
    unawaited(
      _quietly(() => place.store!.saveModel(place.scope, place.chatId, stored)),
    );
  }

  static Future<void> _quietly(Future<void> Function() work) async {
    try {
      await work();
    } catch (error) {
      DebugLogger.warning(
        'draft-model-not-kept',
        scope: 'chat/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }
}
