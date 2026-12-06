import 'dart:math' as math;

import 'package:collection/collection.dart' show ListEquality;
import 'package:conduit_markdown/conduit_markdown.dart' show CitationParser;

import '../models/chat_message.dart';
import 'source_reference_helper.dart';

/// Citation numbers across one conversation. From Open WebUI 0.13.5 a
/// source keeps its number for the whole chat, so an answer can cite `[n]`
/// for a source only an earlier turn carries; Open WebUI's web client then
/// finds it by walking back up the answer's branch (`getCarriedSources` in
/// `src/lib/utils/citations.ts`), and lists it after the answer's own.
///
/// Built from each message's id, parent and sources alone, so a host can
/// keep one while an answer's words stream in. A branch is numbered when an
/// answer on it is first asked about; the few numbered last are kept
/// ([_keptChains]), so a long chat holds no copy per turn.
final class ConversationCitations {
  ConversationCitations(Iterable<ChatMessage> messages) {
    for (final message in messages) {
      _turns[message.id] = (
        parentId: _parentOf(message),
        sources: message.sources,
      );
      _numbered =
          _numbered || message.sources.any((s) => s.citationNumber != null);
    }
  }

  final Map<String, ({String? parentId, List<ChatSourceReference> sources})>
  _turns = {};

  /// Whether any source carries a number the server saved. A server before
  /// 0.13.5 saved none, and its numbers start again with each answer.
  bool _numbered = false;

  /// Branches numbered lately, the latest last.
  final Map<String, _Chain> _chains = {};

  static const _keptChains = 16;

  final Map<String, _Cited> _cited = {};

  /// The sources of earlier turns that [content] (by default [message]'s)
  /// cites and [sources] (by default [message]'s) does not number, each with
  /// the number it is cited by; empty when there are none.
  List<ChatSourceReference> carriedSources(
    ChatMessage message, {
    String? content,
    List<ChatSourceReference>? sources,
  }) {
    final own = sources ?? message.sources;
    final parentId = _parentOf(message);
    if (parentId == null ||
        !(_numbered || own.any((s) => s.citationNumber != null))) {
      return const <ChatSourceReference>[];
    }
    final held = _chainAfter(parentId).held;
    if (held.isEmpty) return const <ChatSourceReference>[];
    final owned = SourceReferenceHelper.citationNumbers(own).toSet();
    if (held.keys.every(owned.contains)) return const <ChatSourceReference>[];
    final cited = CitationParser.citedNumbers(content ?? message.content)
      ..removeAll(owned);
    if (cited.isEmpty) return const <ChatSourceReference>[];
    return [
      for (final MapEntry(key: number, value: sources) in held.entries)
        if (cited.contains(number)) ...sources,
    ];
  }

  /// [sources] (by default [message]'s) followed by [carriedSources]: what
  /// the answer's `[n]` markers and its Sources list draw from. [sources]
  /// itself when nothing is carried, and the same list again while what is
  /// carried stays the same.
  List<ChatSourceReference> citedSources(
    ChatMessage message, {
    String? content,
    List<ChatSourceReference>? sources,
  }) {
    final own = sources ?? message.sources;
    final carried = carriedSources(message, content: content, sources: own);
    if (carried.isEmpty) return own;
    const same = ListEquality<ChatSourceReference>();
    final last = _cited[message.id];
    if (last != null &&
        same.equals(last.own, own) &&
        same.equals(last.carried, carried)) {
      return last.all;
    }
    final all = List<ChatSourceReference>.unmodifiable([...own, ...carried]);
    _cited[message.id] = _Cited(own, carried, all);
    return all;
  }

  /// The numbering after message [id] and the turns before it, from the
  /// nearest branch numbered lately.
  _Chain _chainAfter(String id) {
    final hit = _chains.remove(id);
    if (hit != null) return _chains[id] = hit;
    final path = <String>[];
    final seen = <String>{};
    var base = _Chain.empty;
    String? at = id;
    while (at != null) {
      final known = _chains[at];
      if (known != null) {
        base = known;
        break;
      }
      final turn = _turns[at];
      if (turn == null || !seen.add(at)) break;
      path.add(at);
      at = turn.parentId;
    }
    final chain = base.then([
      for (final turn in path.reversed) _turns[turn]!.sources,
    ]);
    _chains[id] = chain;
    if (_chains.length > _keptChains) _chains.remove(_chains.keys.first);
    return chain;
  }

  static String? _parentOf(ChatMessage message) =>
      message.metadata?['parentId']?.toString();
}

/// Open WebUI's numbering of a branch so far, as its server numbers the
/// sources it shows the model (`get_citation_ids`) and its web client
/// numbers earlier turns: a saved number wins; a document without one keeps
/// the number it had, else takes the next.
final class _Chain {
  const _Chain(this.numbers, this.held);

  static const empty = _Chain(
    <String, int>{},
    <int, List<ChatSourceReference>>{},
  );

  /// Each document's number, by its id.
  final Map<String, int> numbers;

  /// The sources of the latest turn holding each number, numbered, in the
  /// order the branch first held the numbers.
  final Map<int, List<ChatSourceReference>> held;

  /// This numbering after [turns], oldest first: one pass, with one copy of
  /// the maps.
  _Chain then(List<List<ChatSourceReference>> turns) {
    if (turns.every((sources) => sources.isEmpty)) return this;
    final numbers = Map<String, int>.of(this.numbers);
    final held = Map<int, List<ChatSourceReference>>.of(this.held);
    for (final sources in turns) {
      if (sources.isEmpty) continue;
      final found = <int, List<ChatSourceReference>>{};
      for (final source in sources) {
        // Open WebUI's name for a document without an id.
        final id = source.id ?? 'N/A';
        final saved = source.citationNumber;
        if (saved != null) {
          numbers[id] = saved;
        } else if (!numbers.containsKey(id)) {
          // As the server does: one past the highest number held now.
          numbers[id] = numbers.values.fold(0, math.max) + 1;
        }
        final number = numbers[id]!;
        (found[number] ??= <ChatSourceReference>[]).add(
          saved == number ? source : source.copyWith(citationNumber: number),
        );
      }
      // When several turns hold a number, the latest is the copy the model
      // saw last; it keeps the place the branch first gave the number.
      held.addAll(found);
    }
    return _Chain(numbers, held);
  }
}

final class _Cited {
  const _Cited(this.own, this.carried, this.all);

  final List<ChatSourceReference> own;
  final List<ChatSourceReference> carried;
  final List<ChatSourceReference> all;
}
