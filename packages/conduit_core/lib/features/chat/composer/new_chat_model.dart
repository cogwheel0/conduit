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
  ({Object conversation, StoredComposerModel model})? build() => null;

  /// The new chat on show is for [model].
  void wait(StoredComposerModel model) => state = (
    conversation: ref.read(chatPicksSessionProvider.notifier).conversation,
    model: model,
  );

  /// Somebody picked one: that counts.
  void picked() => state = null;
}

/// What the new chat on show waits for, if anything.
StoredComposerModel? waitingModel(ChatModelRead read) {
  final waiting = read(waitingModelProvider);
  final shown = read(chatPicksSessionProvider.notifier).conversation;
  return identical(waiting?.conversation, shown) ? waiting!.model : null;
}

/// Keeps the model somebody picks for a new chat with what is written there, and
/// has that chat wait for it when the words are shown again: after a start, on a
/// folder's page, or back from another chat.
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
    container.listen(isManualModelSelectionProvider, (_, _) => keeper.keep()),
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

  Model? get _picked => _read(isManualModelSelectionProvider)
      ? _read(selectedModelProvider)
      : null;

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
    if (place == null) return;
    unawaited(_quietly(() => _show(place, shown!)));
  }

  Future<void> _show(
    ComposerDraftContext place,
    ({ComposerDraftKey place, Object conversation}) shown,
  ) async {
    final store = place.store!;
    final model = await store.readModel(place.scope, place.chatId);
    if (model == null) {
      await store.forgetModelOfNothing(place.scope, place.chatId);
    }
    if (!_ref.mounted || _shown != shown || _place == null) return;
    // One picked meanwhile is for these words, too.
    if (_picked != null) return keep();
    final waiting = _read(waitingModelProvider.notifier);
    if (model == null) {
      // The last place's, of the same new chat.
      if (waitingModel(_read) != null) waiting.picked();
      return;
    }
    if (_read(reviewerModeProvider)) return;
    waiting.wait(model);
    showChatModel(_ref);
  }

  void keep() {
    final (place, model) = (_place, _picked);
    if (place == null || model == null) return;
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
