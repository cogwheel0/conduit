import 'package:conduit_core/features/web_embed/web_embed_media_account.dart'
    show webEmbedCameFromOpenWebUiChat;
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider, activeServerProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What the inline embeds below have to do with the active Open WebUI account.
/// Without a scope, nothing: a page stays exactly as written.
class WebEmbedServerScope extends InheritedWidget {
  const WebEmbedServerScope({
    super.key,
    required this.playsMedia,
    required this.underRule,
    this.server,
    required super.child,
  });

  /// Whether they came from its server ([webEmbedCameFromOpenWebUiChat]), so
  /// the media they name on it may play in the app's own players.
  final bool playsMedia;

  /// Whether they stand in one of its chats, whoever answered there: they are
  /// under the rule its admin set ([ruleOf]).
  final bool underRule;

  /// The server that chat is on.
  final String? server;

  /// The rule for a page at [context], empty for none; null while it isn't
  /// known, or is another account's by now.
  static String? ruleOf(BuildContext context, WidgetRef ref) {
    final scope = of(context);
    if (scope == null || !scope.underRule) return '';
    final rule = ref.watch(webEmbedServerRuleProvider);
    final server = scope.server;
    return server != null &&
            ref.watch(activeServerProvider).value?.id == server &&
            ref.watch(primaryAccountKindProvider) ==
                PrimaryAccountKind.openWebUi
        ? rule
        : null;
  }

  static WebEmbedServerScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<WebEmbedServerScope>();

  /// [child] under the scope [context] is in, for a route opened from there.
  static Widget carry(BuildContext context, Widget child) {
    final scope = context.getInheritedWidgetOfExactType<WebEmbedServerScope>();
    return scope == null
        ? child
        : WebEmbedServerScope(
            playsMedia: scope.playsMedia,
            underRule: scope.underRule,
            server: scope.server,
            child: child,
          );
  }

  @override
  bool updateShouldNotify(WebEmbedServerScope oldWidget) =>
      oldWidget.playsMedia != playsMedia ||
      oldWidget.underRule != underRule ||
      oldWidget.server != server;
}

/// The [WebEmbedServerScope] of [message], an answer in the open chat.
class AnswerEmbedScope extends ConsumerStatefulWidget {
  const AnswerEmbedScope({
    super.key,
    required this.message,
    required this.child,
  });

  final Object? message;
  final Widget child;

  @override
  ConsumerState<AnswerEmbedScope> createState() => _AnswerEmbedScopeState();
}

class _AnswerEmbedScopeState extends ConsumerState<AnswerEmbedScope> {
  /// The server in use as the answer came on screen. A row can outlast its
  /// account for a moment, and is not under the next one's rule.
  String? _server;

  @override
  Widget build(BuildContext context) {
    final message = widget.message;
    _server ??= ref.watch(
      activeServerProvider.select((server) => server.value?.id),
    );
    final (playsMedia, underRule) = ref.watch(
      activeConversationProvider.select(
        (chat) => (
          webEmbedCameFromOpenWebUiChat(
            chat,
            message: message is ChatMessage ? message : null,
          ),
          webEmbedCameFromOpenWebUiChat(chat),
        ),
      ),
    );
    return WebEmbedServerScope(
      playsMedia: playsMedia,
      underRule: underRule,
      server: _server,
      child: widget.child,
    );
  }
}
