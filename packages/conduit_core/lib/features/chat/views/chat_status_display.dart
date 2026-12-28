import 'package:conduit_core/l10n/core_strings.dart';
import 'package:meta/meta.dart';

import '../../../models/chat_message.dart';
import '../../hermes/models/hermes_inline_diff.dart';
import '../../hermes/services/hermes_tool_details.dart';

/// How an answer's status timeline reads, shared by every host: which
/// updates show, the line each one reads, and the queries, links and detail
/// items it carries. The mobile app's status row and any other client's
/// status block draw from these, so a status reads the same everywhere.

/// The updates a status timeline shows.
///
/// Hidden updates never show. Once the turn is over, an update still
/// reporting `done: false` goes too, unless none reported done at all: then
/// the last one stays, so the row does not vanish at settle and the best
/// description of what the turn did survives.
List<ChatStatusUpdate> filterVisibleStatusUpdates(
  List<ChatStatusUpdate> updates, {
  required bool isStreaming,
}) {
  final visible = updates
      .where((u) => u.hidden != true)
      .toList(growable: false);
  if (isStreaming) {
    return visible;
  }
  final settled = visible.where((u) => u.done != false).toList(growable: false);
  if (settled.isEmpty && visible.isNotEmpty) {
    return [visible.last];
  }
  return settled;
}

/// The action of a note about a run Hermes holds until it is back.
const String kHermesRunQueuedAction = 'hermes_run_queued';

/// The lines core words itself (rather than Open WebUI's description or
/// the action's name), as data: a client that words them in its own
/// language reads [resolveStatusPhrase]; [resolveStatusDescription] is the
/// English.
enum ChatStatusPhrase {
  /// "Searching Knowledge for "…"": [ChatStatusUpdate.query] names it.
  knowledgeSearch,

  /// "Searching": the web search's queries are out.
  searching,

  /// "Querying": the knowledge queries are out.
  querying,

  /// "Retrieved N sources" ("No sources found" for none):
  /// [ChatStatusUpdate.count] says how many.
  sourcesRetrieved,

  /// Hermes saved the message during a restart and runs it later: it must
  /// not be sent again.
  hermesSavedMessage,

  /// "Failed write_file": [failedHermesTool] names it. Its error is among the
  /// details ([collectStatusDetailItems]).
  hermesToolFailed,

  /// "Processing": an update with neither a description nor an action.
  processing,
}

/// Which of core's own lines [update] reads, or null when it reads Open
/// WebUI's description or its action's name.
ChatStatusPhrase? resolveStatusPhrase(ChatStatusUpdate update) {
  final description = update.description?.trim();
  final action = update.action?.trim();
  if (action == 'knowledge_search' && update.query?.isNotEmpty == true) {
    return ChatStatusPhrase.knowledgeSearch;
  }
  if (action == 'web_search_queries_generated' && update.queries.isNotEmpty) {
    return ChatStatusPhrase.searching;
  }
  if (action == 'queries_generated' && update.queries.isNotEmpty) {
    return ChatStatusPhrase.querying;
  }
  if (action == 'sources_retrieved' && update.count != null) {
    return ChatStatusPhrase.sourcesRetrieved;
  }
  if (action == kHermesRunQueuedAction &&
      description == CoreStrings.of('en').answerErrorHermesSavedMessage) {
    return ChatStatusPhrase.hermesSavedMessage;
  }
  if (failedHermesTool(update) != null) {
    return ChatStatusPhrase.hermesToolFailed;
  }
  if (description != null && description.isNotEmpty) return null;
  if (action != null && action.isNotEmpty) return null;
  return ChatStatusPhrase.processing;
}

/// The line [update] reads, as Open WebUI's client words it: its action's
/// own phrasing where it has one, otherwise its description with the
/// `{{count}}` and `{{searchQuery}}` placeholders filled in, otherwise the
/// action name.
String resolveStatusDescription(ChatStatusUpdate update) {
  switch (resolveStatusPhrase(update)) {
    case ChatStatusPhrase.knowledgeSearch:
      return 'Searching Knowledge for "${update.query}"';
    case ChatStatusPhrase.searching:
      return 'Searching';
    case ChatStatusPhrase.querying:
      return 'Querying';
    case ChatStatusPhrase.sourcesRetrieved:
      final count = update.count!;
      if (count == 0) return 'No sources found';
      if (count == 1) return 'Retrieved 1 source';
      return 'Retrieved $count sources';
    case ChatStatusPhrase.hermesSavedMessage:
      return CoreStrings.of('en').answerErrorHermesSavedMessage;
    case ChatStatusPhrase.hermesToolFailed:
      return 'Failed ${failedHermesTool(update)}';
    case ChatStatusPhrase.processing:
      return 'Processing';
    case null:
      break;
  }
  final description = update.description?.trim();
  if (description != null && description.isNotEmpty) {
    return _replaceStatusPlaceholders(description, update);
  }
  final words = update.action!.trim().replaceAll('_', ' ');
  return '${words[0].toUpperCase()}${words.substring(1)}';
}

String _replaceStatusPlaceholders(String template, ChatStatusUpdate update) {
  var result = template;

  if (result.contains('{{count}}')) {
    final count = update.count ?? update.urls.length + update.items.length;
    result = result.replaceAll(
      '{{count}}',
      count > 0 ? count.toString() : 'multiple',
    );
  }

  if (result.contains('{{searchQuery}}')) {
    final query = update.query?.trim();
    if (query != null && query.isNotEmpty) {
      result = result.replaceAll('{{searchQuery}}', query);
    }
  }

  return result;
}

/// The search queries [update] names, trimmed, each once: its `queries`,
/// then its single `query`.
List<String> collectStatusQueries(ChatStatusUpdate update) {
  final merged = <String>[];
  for (final query in update.queries) {
    final trimmed = query.trim();
    if (trimmed.isNotEmpty && !merged.contains(trimmed)) {
      merged.add(trimmed);
    }
  }
  final single = update.query?.trim();
  if (single != null && single.isNotEmpty && !merged.contains(single)) {
    merged.add(single);
  }
  return merged;
}

/// The items [update] asks to show as titled text (a snippet under a
/// title), at most four. A failed Hermes tool's error is one of them.
List<ChatStatusItem> collectStatusDetailItems(ChatStatusUpdate update) =>
    _withHermesError(update)
        .where((item) => item.presentation == ChatStatusItemPresentation.detail)
        .where((item) => item.title?.isNotEmpty == true && item.snippet != null)
        // An edit's diff shows as the reply's changed-files card instead.
        .where((item) => !isHermesInlineDiffItem(item))
        .take(4)
        .toList(growable: false);

/// A page a status update links to.
@immutable
final class StatusLink {
  const StatusLink({required this.url, this.title});

  final String url;

  /// The item's title, when the update gave one; hosts show the domain
  /// otherwise ([statusLinkDomain]).
  final String? title;

  @override
  bool operator ==(Object other) =>
      other is StatusLink && other.url == url && other.title == title;

  @override
  int get hashCode => Object.hash(url, title);
}

/// The pages [update] links to: its items' links, with their titles, then
/// any of its bare `urls` not already among them.
List<StatusLink> collectStatusLinks(ChatStatusUpdate update) {
  final links = <StatusLink>[];

  for (final item in update.items) {
    final url = item.link;
    if (url != null && url.isNotEmpty) {
      links.add(StatusLink(url: url, title: item.title));
    }
  }

  for (final url in update.urls) {
    if (url.isNotEmpty && !links.any((l) => l.url == url)) {
      links.add(StatusLink(url: url));
    }
  }

  return links;
}

/// [url]'s host without a leading `www.`; [url] itself when it has none.
String statusLinkDomain(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return url;
  var host = uri.host;
  if (host.startsWith('www.')) host = host.substring(4);
  return host;
}

/// Whether [update] reports a Hermes agent's tool run.
bool isHermesToolStatus(ChatStatusUpdate update) =>
    update.action?.startsWith('hermes_tool_') ?? false;

/// The line of a tool that failed as it is stored: its name, and its error if
/// one was told. What a tool says itself comes after a ` · `.
final RegExp _failedHermesLine = RegExp(
  r'^((?:(?! · ).)+?) failed(?:: (.*))?$',
  dotAll: true,
);

/// The name of the Hermes tool that [update] says failed, null for any other
/// update.
String? failedHermesTool(ChatStatusUpdate update) {
  if (!isHermesToolStatus(update)) return null;
  final line = update.description?.trim() ?? '';
  final name = _failedHermesLine.firstMatch(line)?.group(1);
  if (name != null) return name;
  final told = update.items.any(
    (item) => HermesToolDetail.of(item) == HermesToolDetail.error,
  );
  final called = line.split(' · ').first.trim();
  return told && called.isNotEmpty ? called : null;
}

/// [update]'s items, with the error its line tells where none of them has it:
/// what it gave is then its result.
Iterable<ChatStatusItem> _withHermesError(ChatStatusUpdate update) {
  final error = isHermesToolStatus(update)
      ? _failedHermesLine.firstMatch(update.description?.trim() ?? '')?.group(2)
      : null;
  if (error == null || error.trim().isEmpty) return update.items;
  bool isError(ChatStatusItem item) =>
      HermesToolDetail.of(item) == HermesToolDetail.error;
  final wanted = _plain(error);
  if (update.items.any(
    (item) => isError(item) && _plain(item.snippet ?? '').contains(wanted),
  )) {
    return update.items;
  }
  return [
    for (final item in update.items)
      if (HermesToolDetail.of(item) == HermesToolDetail.arguments) item,
    ChatStatusItem(
      title: HermesToolDetail.error.title,
      snippet: error,
      presentation: ChatStatusItemPresentation.detail,
    ),
    for (final item in update.items)
      if (HermesToolDetail.of(item) != HermesToolDetail.arguments)
        isError(item)
            ? item.copyWith(title: HermesToolDetail.result.title)
            : item,
  ];
}

/// [text] to be looked for within JSON or found there: without its escapes,
/// any space between words being alike, and without the mark of a cut.
String _plain(String text) => text
    .replaceAllMapped(
      RegExp(r'\\(?:u([0-9a-fA-F]{4})|([nrt])|(.))'),
      (escape) => switch ((escape[1], escape[2])) {
        (final String code, _) => String.fromCharCode(
          int.parse(code, radix: 16),
        ),
        (_, String()) => ' ',
        _ => escape[3]!,
      },
    )
    .replaceAll(RegExp(r'\s+'), ' ')
    .replaceFirst(RegExp(r'…$'), '')
    .trim();

/// What a run of Hermes tool updates did, as a status header names it:
/// each tool once, with a count when it ran more than once
/// (`terminal (2), web_search`). An opaque tool goes by the start of its
/// description, or [unnamedTool] without one. Hosts wrap it in their own
/// "Exploring …" / "Explored …".
String hermesToolGroupSummary(
  List<ChatStatusUpdate> updates, {
  required String unnamedTool,
}) {
  final counts = <String, int>{};
  for (final update in updates) {
    final action = update.action!;
    final actionName = action.substring('hermes_tool_'.length);
    final description = update.description?.trim();
    final name = actionName.startsWith('opaque')
        ? description?.split(RegExp(r'\s(?:·|failed)')).first.trim() ??
              unnamedTool
        : actionName;
    counts[name] = (counts[name] ?? 0) + 1;
  }

  return counts.entries
      .map(
        (entry) =>
            entry.value > 1 ? '${entry.key} (${entry.value})' : entry.key,
      )
      .join(', ');
}
