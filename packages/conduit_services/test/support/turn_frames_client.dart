import 'package:conduit_protocol/conduit_protocol.dart';

/// What a client holds of each answer from the `turn.*` frames it is sent,
/// whole or (for `turn.delta.append`) only what is new: the test's copy of
/// `TurnFrames` in ios/ConduitProtocol. A frame that does not continue what
/// it holds throws, so a test cannot pass on text it put together wrongly;
/// one it cannot read (a test's synthetic frame) is left alone.
final class TurnFramesClient {
  final Map<String, String> _text = <String, String>{};
  final Map<String, List<Map<String, Object?>>> _blocks =
      <String, List<Map<String, Object?>>>{};

  /// Frames taken that carried only what is new, and how many of those
  /// started again from nothing.
  int appends = 0;
  int resets = 0;

  String? text(String messageId) => _text[messageId];
  List<Map<String, Object?>>? blocks(String messageId) => _blocks[messageId];

  void take(String event, Map<Object?, Object?> payload) {
    final id = payload['messageId'];
    if (id is! String) return;
    switch (event) {
      case ConduitEvents.turnStarted:
        for (final answer in <Object?>[
          id,
          ...?payload['companionIds'] as List?,
        ]) {
          _text.remove(answer);
          _blocks.remove(answer);
        }
      case ConduitEvents.turnDelta:
        final append = payload['append'];
        if (append is! Map) {
          if (payload['text'] case final String text) _text[id] = text;
          return;
        }
        appends++;
        final held = _text[id];
        if (append['offset'] == 0 && append['held'] == null) resets++;
        _text[id] = _continued(held, append, 'text');
      case ConduitEvents.turnBlocks:
        final change = payload['change'];
        if (change is! Map && payload['blocks'] is! List) return;
        final sent = [
          for (final block
              in (change is Map ? change : payload)['blocks'] as List)
            (block as Map).cast<String, Object?>(),
        ];
        if (change is! Map) {
          _blocks[id] = sent;
          return;
        }
        appends++;
        final from = change['from']! as int;
        final grow = change['grow'] as Map?;
        final held = _blocks[id];
        if (from == 0 && grow == null) {
          resets++;
          _blocks[id] = sent;
          return;
        }
        if (held == null || from > held.length) {
          throw StateError(
            'out of step: holds ${held?.length} blocks, sent from $from',
          );
        }
        final kept = held.sublist(0, from);
        if (grow != null) {
          final block = from < held.length ? held[from] : null;
          final markdown = block?['markdown'];
          if (block == null || block['kind'] != 'text' || markdown is! String) {
            throw StateError('out of step: block $from cannot grow');
          }
          kept.add(<String, Object?>{
            ...block,
            'markdown': _continued(markdown, grow, 'block $from'),
          });
        }
        _blocks[id] = [...kept, ...sent];
    }
  }

  /// [held] continued as [append] says: from `offset`, which is what it
  /// holds (or 0), or, with `held`, after cutting what it holds there.
  static String _continued(
    String? held,
    Map<Object?, Object?> append,
    String what,
  ) {
    final offset = append['offset']! as int;
    final cut = append['held'] as int?;
    final text = append['text']! as String;
    if (offset == 0 && cut == null) return text;
    final expected = cut ?? offset;
    if (held == null || held.length != expected || offset > expected) {
      throw StateError(
        'out of step ($what): holds ${held?.length}, sent offset $offset '
        'held $cut',
      );
    }
    return held.substring(0, offset) + text;
  }
}
