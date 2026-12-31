import 'dart:async';

import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/chat_title.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Whose chat is opened: what its page says of a failure depends on it.
enum ChatOpeningKind { openWebUi, libreChat, hermes }

/// A chat whose page is shown while it is still being read.
@immutable
final class ChatOpening {
  const ChatOpening({
    required this.kind,
    required this.id,
    required this.title,
    this.failure,
    this.again = true,
  });

  final ChatOpeningKind kind;
  final String id;
  final String title;

  /// Why it could not be read, or null while it is being read, or waits for
  /// inbuilt Tailscale to come up.
  final Object? failure;

  /// Whether reading it once more can help: not for a chat that is gone.
  final bool again;

  @override
  bool operator ==(Object other) =>
      other is ChatOpening &&
      other.kind == kind &&
      other.id == id &&
      other.title == title &&
      other.failure == failure &&
      other.again == again;

  @override
  int get hashCode => Object.hash(kind, id, title, failure, again);
}

/// What the page of a chat is called: the name [listed] in the chat list, and
/// where the list has none, as after a cold start, the one it was [told].
String openingTitle({required String listed, required String told}) =>
    told.isNotEmpty && isPlaceholderChatTitle(listed) ? told : listed;

/// How one try to open the chat went.
enum ChatOpenTry { opened, overtaken, failed }

/// Where the server of the chat is, to tell whether it only waits for inbuilt
/// Tailscale.
typedef ChatOpeningServer = ({String url, ServerTailscaleRouting? routing});

/// One try to open a chat, as [ChatOpenings.open] runs it.
final class ChatOpenAttempt {
  ChatOpenAttempt._(this._openings, this._opening);

  final ChatOpenings _openings;
  final int _opening;
  Object? _failure;
  bool _again = true;

  /// Whether this opening is still the wanted one: nothing else was chosen
  /// since, whoever asked for it still wants it, and it is in charge whom it
  /// was asked for. Whatever a try does that can be seen (its page, a switch, a
  /// sign-in, a word, the chat) asks this right before.
  bool get stillWanted => _openings._isWanted(_opening);

  /// Completes once the chat no longer may.
  Future<void> get over => _openings._over.future;

  /// The chat is not here: its page is shown while it is waited for, unless it
  /// is on screen already.
  void waits() {
    if (stillWanted) _openings._show();
  }

  /// Runs [enter], which puts the chat's account in use. What that closes, or
  /// shows for a moment, is no choice of the user's; the page is in front again
  /// once the account is in use. Once this chat's opening is over, whose the
  /// next one is stays as it was.
  Future<bool> entering(Future<bool> Function() enter) async {
    bool underWay() => _openings._isUnderWay(_opening);
    if (underWay()) _openings._entering = _opening;
    final bool entered;
    try {
      entered = await enter();
    } finally {
      if (underWay()) {
        _openings
          .._entering = null
          .._person = _openings._personNow();
      }
    }
    if (entered && stillWanted) _openings._bringBack();
    return entered && stillWanted;
  }

  /// What a try overtaken by something is: over, once it is not wanted any
  /// more. Its own account or connection can do it, too, as its client is made
  /// anew: a page that waits goes on then as after a failed try.
  ChatOpenTry overtaken() => stillWanted && _openings._isShown
      ? ChatOpenTry.failed
      : ChatOpenTry.overtaken;

  /// Why this try failed, and whether another one can help.
  void failed(Object error, {bool again = true}) {
    _failure = error;
    _again = again;
  }
}

/// The chat being opened whose page is shown, or null. It is read again by
/// itself once what it waits for is there.
///
/// It is of the place and of the account, or the Hermes connection, it was
/// opened in. Once another page is in front ([ChatOpenings.leave]), another
/// chat chosen or another account in use, it is over, also when that one is
/// left again.
final chatOpeningProvider = NotifierProvider<ChatOpenings, ChatOpening?>(
  ChatOpenings.new,
);

final class ChatOpenings extends Notifier<ChatOpening?> {
  /// Which opening is under way: one that is over opens nothing.
  int _opening = 0;

  /// What [_opening] opens, its page shown or not yet.
  ({
    ChatOpening chat,
    PrimaryAccountRef? account,
    void Function() onShown,
    void Function()? cancel,
  })?
  _now;

  /// Whether whoever asked for it last still wants it.
  bool Function()? _wanted;

  /// Whom it was asked for; null when there was no account yet.
  Object? _person;
  Future<ChatOpenTry>? _outcome;
  ChatOpeningServer? Function()? _server;

  /// While a try begins: a Hermes chat is claimed then, which is no other's.
  bool _claims = false;

  /// Completed as [_opening] ends.
  Completer<void> _over = Completer<void>();

  /// The opening that is putting its account in use.
  int? _entering;
  Completer<void>? _again;

  /// How often something came that makes another try worth it.
  int _told = 0;

  /// Whether the chat's account is being put in use.
  bool get entersAccount => _entering == _opening;

  @override
  ChatOpening? build() {
    // Another chat, or a new one, takes its place.
    ref.listen(hermesSessionNavigationEpochProvider, (_, _) {
      if (!entersAccount) givesWay();
    });
    ref.listen(hermesActiveConnectionIdProvider, (_, _) {
      if (_now?.chat.kind == ChatOpeningKind.hermes) _end();
    });
    // Another account, or none: a chat waited for is the last one's, unless
    // that is its own, in use at last. A try under way finds that out itself,
    // and may be what switches.
    var inUse = ref.read(primaryAccountProvider);
    ref.listen(personInChargeProvider, (_, _) {
      final before = inUse;
      inUse = ref.read(primaryAccountProvider);
      final now = _now;
      if (_again == null || now?.chat.kind == ChatOpeningKind.hermes) return;
      if (before == inUse || inUse != now?.account) return _end();
      _person = _personNow();
      _wake();
    });

    ref.listen(tailscaleReleasesProvider, (_, _) => _wake());
    ref.listen(isOnlineProvider, (was, online) {
      if (was == false && online) _wake();
    });
    // Its secrets read, or signed in to again.
    ref.listen(hermesApiServiceProvider, (_, service) {
      if (service != null && _now?.chat.kind == ChatOpeningKind.hermes) _wake();
    });
    // Tailscale no longer starting: up, or stopped for a reason to be told.
    final routes = ref.watch(tailscaleRouterProvider).changes.listen((_) {
      if (state?.failure == null && !_waitsForNode()) _wake();
    });
    final phases = ref.watch(appLifecycleProvider).changes.listen((phase) {
      if (phase == AppLifecyclePhase.resumed) _wake();
    });
    ref.onDispose(() {
      routes.cancel();
      phases.cancel();
      _letGo();
    });
    return null;
  }

  bool _isUnderWay(int opening) => ref.mounted && _opening == opening;

  bool _isWanted(int opening) =>
      _isUnderWay(opening) &&
      (_wanted?.call() ?? true) &&
      (entersAccount || _isInCharge());

  /// A Hermes chat is its connection's, whoever has the Chats tab.
  bool _isInCharge() {
    if (_now?.chat.kind == ChatOpeningKind.hermes) return true;
    return _person == null || _person == _personNow();
  }

  Object? _personNow() => ref.read(primaryAccountProvider).id == null
      ? null
      : ref.read(personInChargeProvider);

  /// Something came that makes another try worth it.
  void _wake() {
    _told++;
    if (state?.again ?? true) _letGo();
  }

  void _letGo() {
    final again = _again;
    if (again != null && !again.isCompleted) again.complete();
  }

  /// Opens [chat]: runs [attempt] until it opened the chat or something else
  /// took its place. The page is shown with [atOnce], else once the attempt
  /// waits ([ChatOpenAttempt.waits]); [onShown] brings the chat page to the
  /// front then. [cancel] calls off a try under way.
  ///
  /// A try that failed is told on the page. Without one it is
  /// [ChatOpenTry.failed], for the caller to tell: nothing was waited for, or
  /// the chat is on screen already, which gets no page.
  ///
  /// [wanted] says whether the caller still wants it, asked with everything
  /// else at each step ([ChatOpenAttempt.stillWanted]). [account] is whose the
  /// chat is, by default the account in charge.
  ///
  /// The chat of that account that is being opened already goes on, for the
  /// newest who asked, and is tried again if it had failed.
  Future<ChatOpenTry> open(
    ChatOpening chat, {
    required Future<ChatOpenTry> Function(ChatOpenAttempt attempt) attempt,
    required void Function() onShown,
    void Function()? cancel,
    ChatOpeningServer? Function()? server,
    bool Function()? wanted,
    PrimaryAccountRef? account,
    bool atOnce = false,
  }) {
    // What it listens to is only heard while somebody watches it, and the page
    // is not there yet.
    final held = ref.container.listen(chatOpeningProvider, (_, _) {});
    if (chat.kind != ChatOpeningKind.hermes) {
      account ??= ref.read(primaryAccountProvider);
    }
    final now = _now;
    if (now != null &&
        now.chat.kind == chat.kind &&
        now.chat.id == chat.id &&
        now.account == account) {
      held.close();
      _now = (
        chat: now.chat,
        account: account,
        onShown: onShown,
        cancel: cancel,
      );
      _wanted = wanted;
      if (state != null) onShown();
      if (state?.failure != null) _letGo();
      return _outcome!;
    }
    _end();
    _now = (chat: chat, account: account, onShown: onShown, cancel: cancel);
    _wanted = wanted;
    _person = _personNow();
    _server = server;
    if (atOnce) _show();
    return _outcome = _run(chat, attempt).whenComplete(held.close);
  }

  Future<ChatOpenTry> _run(
    ChatOpening chat,
    Future<ChatOpenTry> Function(ChatOpenAttempt attempt) attempt,
  ) async {
    final opening = _opening;
    while (true) {
      final told = _told;
      final trying = ChatOpenAttempt._(this, opening);
      _claims = true;
      ChatOpenTry outcome;
      try {
        final Future<ChatOpenTry> result;
        try {
          result = attempt(trying);
        } finally {
          _claims = false;
        }
        outcome = await result;
      } catch (error, stackTrace) {
        DebugLogger.error(
          'open-failed',
          scope: 'navigation/chat-opening',
          error: error,
          stackTrace: stackTrace,
        );
        trying.failed(error);
        outcome = ChatOpenTry.failed;
      }
      if (outcome != ChatOpenTry.failed) {
        if (_isUnderWay(opening)) _end();
        return outcome;
      }
      if (!trying.stillWanted) return _overtaken(opening);
      if (state == null) {
        _end();
        return ChatOpenTry.failed;
      }
      final failure = trying._failure;
      if (!_waitsForNode()) {
        // Told while it was read: that try may have begun too early. With
        // nothing new told, another at once would only fail again.
        if (_told != told && trying._again) continue;
        state = ChatOpening(
          kind: chat.kind,
          id: chat.id,
          title: chat.title,
          failure: failure ?? StateError('The chat could not be read.'),
          again: trying._again,
        );
      }
      final again = _again = Completer<void>();
      await again.future;
      if (!trying.stillWanted) return _overtaken(opening);
      _again = null;
      state = chat;
    }
  }

  ChatOpenTry _overtaken(int opening) {
    if (_isUnderWay(opening)) _end();
    return ChatOpenTry.overtaken;
  }

  void _show() {
    final now = _now;
    if (now == null || state != null || _isOnScreen(now.chat)) return;
    state = now.chat;
    now.onShown();
  }

  bool get _isShown => state != null;

  void _bringBack() {
    if (_isShown) _now?.onShown();
  }

  bool _isOnScreen(ChatOpening chat) {
    final storage = switch (chat.kind) {
      ChatOpeningKind.openWebUi => ChatStorageKind.openWebUi,
      ChatOpeningKind.libreChat => ChatStorageKind.libreChat,
      ChatOpeningKind.hermes => null,
    };
    final open = ref.read(activeConversationProvider);
    return storage != null &&
        open?.id == chat.id &&
        chatStorageKindOf(open) == storage;
  }

  /// Whether the chat's server is only out of reach until inbuilt Tailscale
  /// has started.
  bool _waitsForNode() {
    final server = _server?.call();
    final url = Uri.tryParse(server?.url ?? '');
    if (server == null || url == null) return false;
    final route = ref
        .read(tailscaleRouterProvider)
        .decide(url, explicitOverride: server.routing);
    return route is TailscaleRefusedRoute &&
        route.reason == TailscaleRefusalReason.starting;
  }

  /// The person has signed in again: nothing else says so.
  void signedIn() => _wake();

  /// Retry: the person wants it, whatever was asked for since.
  void readAgain() {
    if (state?.failure == null) return;
    _wanted = null;
    _letGo();
  }

  /// Back, or another page: what still comes in opens nothing. Returns whether
  /// there was a page to leave.
  bool leave() {
    final now = _now;
    if (now == null) return false;
    final shown = state != null;
    _end();
    now.cancel?.call();
    ref.read(hermesSessionNavigationEpochProvider.notifier).bump();
    return shown;
  }

  /// Something else is chosen: the chat being opened gives way to it.
  void givesWay() {
    if (!_claims) _end();
  }

  void _end() {
    _opening++;
    _over.complete();
    _over = Completer<void>();
    _now = null;
    _wanted = null;
    _person = null;
    _outcome = null;
    _server = null;
    _letGo();
    _again = null;
    if (state != null) state = null;
  }
}
