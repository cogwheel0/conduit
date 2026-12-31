/// The rule an Open WebUI server's admin sets for pages made of someone else's
/// HTML in its chats (`IFRAME_CSP`): a tool's page, a preview of code, a chart.
/// Open WebUI's web client puts it into each of them, and so does Conduit.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:riverpod/riverpod.dart';

import '../../providers/app_providers.dart';
import '../../providers/backend_mode_providers.dart';
import '../../services/connectivity_service.dart';

/// The rule of the active account's server, a content security policy; empty
/// for none, as where no Open WebUI account is in charge. Null while it isn't
/// known: no such page is shown then, and one that waits has it asked for
/// ([webEmbedServerRuleWaitProvider]).
final webEmbedServerRuleProvider = Provider<String?>((ref) {
  if (ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
    return '';
  }
  final active = ref.watch(activeServerProvider);
  // Not the last one's while another is read.
  final settled = !active.isLoading && !active.hasError;
  final server = settled ? active.value?.id : null;
  if (settled && server == null) return '';
  final config = ref.watch(backendConfigProvider).value;
  final rule = server != null && config?.serverId == server
      ? config?.embedRule
      : null;
  return rule;
});

/// Keeps asking for the rule while a page waits for it: at once, then after 2, 5
/// and 15 seconds and every 30 from there on, each counted from the end of the
/// try before. At once too for another page, for [askNow], when the connection is
/// back, and when another account is in use, whose own rule it is then. It ends
/// with the answer, and asks nothing while no page waits.
final webEmbedServerRuleWaitProvider = Provider<WebEmbedServerRuleWait>((ref) {
  final wait = WebEmbedServerRuleWait._(ref.container);
  ref.onDispose(() {
    wait._end();
    unawaited(wait._changes.close());
  });
  return wait;
});

class WebEmbedServerRuleWait {
  WebEmbedServerRuleWait._(this._container);

  static const _pauses = [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
  ];

  final ProviderContainer _container;
  final Set<Object> _pages = {};
  final List<ProviderSubscription<Object?>> _heard = [];
  Timer? _timer;
  int _tries = 0;

  /// The try under way.
  Object? _asking;

  /// Whether a try ended without the rule since the pages began to wait, or
  /// since another account came into use.
  bool _failed = false;

  /// Whether a page that waits has to say so, rather than that it loads: a try
  /// for the rule ended without it, there is no connection to ask over, or the
  /// rule of the account in use is known. The page is another's then, whose rule
  /// nobody asks for.
  bool get unanswered =>
      _failed ||
      _container.read(webEmbedServerRuleProvider) != null ||
      !_container.read(isOnlineProvider);

  /// Tells that [unanswered] may be another.
  Stream<void> get changes => _changes.stream;
  final _changes = StreamController<void>.broadcast();

  void _setFailed(bool failed) {
    _failed = failed;
    _changes.add(null);
  }

  /// A page waits from now on, until what this gives is called.
  void Function() begin() {
    final page = Object();
    _pages.add(page);
    if (_heard.isEmpty) _hear();
    askNow();
    return () {
      if (_pages.remove(page) && _pages.isEmpty) _end();
    };
  }

  /// Asks without the pause, if a page waits.
  void askNow() => _ask(anew: true);

  void _hear() {
    _heard.addAll([
      _container.listen<String?>(webEmbedServerRuleProvider, (_, rule) {
        _setFailed(false);
        rule == null ? askNow() : _rest();
      }),
      _container.listen<bool>(isOnlineProvider, (_, online) {
        _setFailed(false);
        // A try from before the loss may hang.
        if (online) _ask(anew: true, instead: true, fresh: true);
      }),
      _container.listen<Object?>(
        activeServerProvider,
        (_, _) => _askForAnother(),
      ),
      _container.listen<Object?>(
        openWebUiAuthSessionEpochProvider,
        (_, _) => _askForAnother(),
      ),
    ]);
  }

  void _askForAnother() {
    _setFailed(false);
    _ask(anew: true, instead: true);
  }

  /// With [anew] the pauses begin again. One try at a time: another only
  /// [instead], for one that can't help any more. Its request is shared with
  /// whoever else asks for the configuration, unless it is to be a [fresh] one.
  void _ask({bool anew = false, bool instead = false, bool fresh = false}) {
    if (anew) _tries = 0;
    if (_asking != null && !instead) return;
    _rest();
    if (_pages.isEmpty ||
        _container.read(webEmbedServerRuleProvider) != null ||
        // Asked once it is back.
        !_container.read(isOnlineProvider)) {
      return;
    }
    final asking = _asking = Object();
    // There is nobody to ask yet. Once there is, the page asks anew.
    final early = _container.read(activeServerProvider).isLoading;
    unawaited(
      _container
          .read(backendConfigProvider.notifier)
          .refresh(firstWillDo: !fresh)
          .catchError((Object _) {})
          .whenComplete(() {
            if (!identical(_asking, asking)) return;
            _asking = null;
            if (_container.read(webEmbedServerRuleProvider) != null) return;
            if (!early) _setFailed(true);
            _timer = Timer(_pauses[math.min(_tries++, 3)], _ask);
          }),
    );
  }

  void _rest() {
    _timer?.cancel();
    _timer = null;
    _asking = null;
  }

  void _end() {
    _rest();
    _failed = false;
    _pages.clear();
    for (final heard in _heard) {
      heard.close();
    }
    _heard.clear();
  }
}
