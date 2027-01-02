import 'dart:convert';

import 'package:meta/meta.dart';

import '../../../auth/openwebui_web_sign_in.dart'
    show WebViewHost, webViewHostOf;
import '../../../models/chat_message.dart';
import '../../../models/conversation.dart';
import '../../../network/external_link.dart';
import '../services/hermes_run_transport.dart' show kHermesTransport;
import '../services/hermes_session_provenance.dart'
    show isHermesSessionConversation, kHermesSessionConversationIdPrefix;
import '../services/hermes_tool_details.dart';

/// Where a [HermesShown] is, which says what a press on it may do.
enum HermesShownPlace {
  /// A web page: opens as a link in the answer does.
  web,

  /// A file, or a server of its own, on the computer Hermes runs on: nothing
  /// of it may be opened on this device by the same name.
  hermesComputer,

  /// Nothing that may be opened.
  other,
}

/// What a Hermes agent asked its own desktop app to show beside the chat
/// (its `desktop_preview` tool). Hermes tells the model that it is open,
/// whichever app the chat is in.
@immutable
final class HermesShown {
  const HermesShown({
    required this.target,
    required this.label,
    required this.place,
  });

  /// The address or the path, whole: what is shown is what opens.
  final String target;

  /// The model's words for it, on one line: plain text, never markdown, and
  /// never before or in place of [target]. Empty when it gave none, or some that
  /// could pass for an address.
  final String label;

  /// As for a Hermes on another computer ([hermesShownPlace]).
  final HermesShownPlace place;

  @override
  bool operator ==(Object other) =>
      other is HermesShown &&
      other.target == target &&
      other.label == label &&
      other.place == place;

  @override
  int get hashCode => Object.hash(target, label, place);

  @override
  String toString() => 'HermesShown(${place.name})';
}

/// Whether a Hermes agent gave the answer [message] of [chat], or of the one
/// named [chatId] where only its id is at hand, so that what its
/// tools are said to have done is so. By the chat, or by the mark this app sets
/// and never takes from a server. Not by the model, nor by a tool's name: an Open
/// WebUI answer, shared, imported or written by a function there, can carry both.
bool isAnswerOfHermes(
  Conversation? chat,
  ChatMessage message, {
  String? chatId,
}) =>
    isHermesSessionConversation(chat) ||
    (chatId?.startsWith(kHermesSessionConversationIdPrefix) ?? false) ||
    message.metadata?['transport'] == kHermesTransport;

/// The most an answer shows, the last ones: what it ends on is what it speaks of.
const int kMaxHermesShown = 5;

/// What the tools of an answer asked to show, each target where it was asked for
/// last. Only for one of Hermes's ([isAnswerOfHermes]). Read from the calls, which Hermes
/// stores: its `preview.open` event is gone once the chat is opened again.
List<HermesShown> hermesShown(Iterable<ChatStatusUpdate> statuses) {
  final shown = <String, HermesShown>{};
  for (final status in statuses) {
    if (!_calls.contains(status.action) || status.done != true) continue;
    final arguments = _arguments(status);
    if (arguments == null || arguments['action'] != 'open') continue;
    // It says so whenever it did; a call skipped after Stop is stored with
    // words alone.
    final result = _detail(status, HermesToolDetail.result);
    if (result?['success'] != true) continue;
    // The result has the address as Hermes completed it: `https://` before a
    // bare domain.
    final asked = result?['url'] ?? arguments['url'];
    if (asked is! String || asked.trim().isEmpty) continue;
    final target = _shownTarget(asked.trim());
    shown.remove(target);
    shown[target] = HermesShown(
      target: target,
      label: _label(arguments['label']),
      place: hermesShownPlace(target),
    );
  }
  return List.unmodifiable(
    shown.values.skip(
      shown.length > kMaxHermesShown ? shown.length - kMaxHermesShown : 0,
    ),
  );
}

/// Where [target] is, as a browser would read it. [hermesIsHere] says that
/// Hermes runs on this device, so that its `localhost` is this one. What can't be
/// judged is [HermesShownPlace.other]. Its cases are in the core's
/// `test/fixtures/hermes_shown_places.json`.
HermesShownPlace hermesShownPlace(String target, {bool hermesIsHere = false}) {
  if (target.contains(_redacted) || _unseen.hasMatch(target)) {
    return HermesShownPlace.other;
  }
  final scheme = _scheme.firstMatch(target)?[1]?.toLowerCase();
  if (scheme == null || scheme == 'file') {
    return target.contains(_mark)
        ? HermesShownPlace.other
        : HermesShownPlace.hermesComputer;
  }
  final uri = parseAllowedExternalLink(target);
  if (uri == null ||
      !uri.isScheme('http') && !uri.isScheme('https') ||
      uri.port > 65535 ||
      _named.hasMatch(target) ||
      target.contains(r'\') ||
      target.contains(_mark)) {
    return HermesShownPlace.other;
  }
  if (_hostsFiles.contains(uri.host.toLowerCase())) {
    return hermesIsHere
        ? HermesShownPlace.web
        : HermesShownPlace.hermesComputer;
  }
  return switch (webViewHostOf(uri)) {
    WebViewHost.thisDevice when !hermesIsHere =>
      HermesShownPlace.hermesComputer,
    WebViewHost.thisDevice || WebViewHost.elsewhere => HermesShownPlace.web,
    WebViewHost.unreadable => HermesShownPlace.other,
  };
}

const _tool = 'desktop_preview';

/// The tool under its own name, and as it is stored where Hermes keeps it out
/// of the model's list and lets it be called through another.
const _calls = {'hermes_tool_$_tool', 'hermes_tool_tool_call'};

const _redacted = '[REDACTED]';

/// A computer's own names in its hosts file, which no browser knows itself.
const _hostsFiles = {'localhost.localdomain', 'ip6-localhost', 'ip6-loopback'};

/// A scheme of two letters or more: `C:\` begins a path.
final RegExp _scheme = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]+):');

/// A name before the host, which reads as the host. Dart's [Uri] leaves an empty
/// one out.
final RegExp _named = RegExp(r'^[^:]+:/*[^/?#]*@');

/// Stands for what shows as nothing, as a blank or in another order.
const _mark = '\uFFFD';

/// Everything but the space that shows as nothing or as a blank, or turns the
/// reading direction round.
final RegExp _unseen = RegExp(
  r'[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}\u034F\u115F\u1160\u17B4\u17B5'
  r'\u180B-\u180F\u2800\u3164\uFE00-\uFE0F\uFFA0\u{E0100}-\u{E01EF}]'
  r'|(?! )\p{Zs}',
  unicode: true,
);

/// [asked] as it is shown, and as it opens. A space in an address is spelled as
/// a browser sends it: a row of them could push the rest out of sight.
String _shownTarget(String asked) {
  final seen = asked.replaceAll(_unseen, _mark);
  return _scheme.hasMatch(seen) ? seen.replaceAll(' ', '%20') : seen;
}

String _label(Object? label) {
  if (label is! String) return '';
  final line = label.replaceAll(RegExp(r'\s+'), ' ').trim();
  return line.length > 200 ||
          _unseen.hasMatch(line) ||
          _addressLike.hasMatch(line) ||
          !_says.hasMatch(line)
      ? ''
      : line;
}

/// A letter or a digit: marks alone say nothing.
final RegExp _says = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// What an address has and a name does without, in any width: a slash, a colon,
/// an `@`, or a dot inside a word.
final RegExp _addressLike = RegExp(
  r'[/\\:@\u2044\u2215\u29F8\u2236\uA789\uFF0F\uFF1A\uFF20\uFF3C\uFE55\uFE6B]'
  r'|[\p{L}\p{N}][.\u2024\u3002\uFF0E\uFF61][\p{L}\p{N}]',
  unicode: true,
);

/// What [_tool] was called with in [status], null for a call of another. Hermes
/// takes a wrapped one in each of these shapes.
Map<Object?, Object?>? _arguments(ChatStatusUpdate status) {
  final arguments = _detail(status, HermesToolDetail.arguments);
  if (status.action == 'hermes_tool_$_tool') return arguments;
  var calls = arguments?['calls'] ?? arguments;
  if (calls is String) {
    try {
      calls = jsonDecode(calls);
    } on FormatException {
      return null;
    }
  }
  final call = calls is List && calls.length == 1 ? calls.single : calls;
  if (call is! Map || call['name'] != _tool) return null;
  return _object(call['arguments']);
}

Map<Object?, Object?>? _detail(
  ChatStatusUpdate status,
  HermesToolDetail detail,
) => _object(
  status.items
      .where((item) => HermesToolDetail.of(item) == detail)
      .firstOrNull
      ?.snippet,
);

Map<Object?, Object?>? _object(Object? value) {
  if (value is Map) return value;
  if (value is! String) return null;
  try {
    final decoded = jsonDecode(value);
    return decoded is Map ? decoded : null;
  } on FormatException {
    return null;
  }
}
