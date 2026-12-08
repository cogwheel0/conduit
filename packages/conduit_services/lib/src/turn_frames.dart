import 'package:collection/collection.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

/// What one session that asked for [ConduitFeatures.turnDeltaAppend] holds
/// of each answer, and its `turn.delta` and `turn.blocks` rewritten to carry
/// only what is new against it ([TurnDelta.append], [TurnBlocks.change]).
///
/// Applied as each event is delivered, after the bus's filter and the
/// transport's gate: the gate holds whole frames and keeps the newest, so
/// what a session holds is only known here.
final class TurnFrameCursor {
  final Map<String, String> _text = <String, String>{};
  final Map<String, List<Object?>> _blocks = <String, List<Object?>>{};

  /// Forgets every answer: the next frame of each is a reset. On each
  /// `events.subscribe`, so a catch-up, or a client that lost its place and
  /// subscribes again, starts from a reset.
  void clear() {
    _text.clear();
    _blocks.clear();
  }

  void _forget(Object? messageId) {
    _text.remove(messageId);
    _blocks.remove(messageId);
  }

  /// [envelope] as this session is sent it.
  EventEnvelope rewrite(EventEnvelope envelope) {
    final payload = envelope.payload;
    final id = payload['messageId'];
    if (id is! String) return envelope;
    switch (envelope.event) {
      case ConduitEvents.turnDelta:
        if (payload['text'] case final String text) {
          return envelope.copyWith(
            payload: <String, dynamic>{
              ...payload,
              'text': '',
              'append': _append(id, text),
            },
          );
        }
      case ConduitEvents.turnBlocks:
        if (payload['blocks'] case final List<Object?> blocks) {
          return envelope.copyWith(
            payload: <String, dynamic>{
              ...payload,
              'blocks': const <Object?>[],
              'change': _change(id, blocks),
            },
          );
        }
      // The client drops what it holds of these answers too: a new turn
      // under the same id (a regeneration, a continuation) starts afresh.
      case ConduitEvents.turnStarted:
        _forget(id);
        for (final companion in payload['companionIds'] as List? ?? const []) {
          _forget(companion);
        }
      case ConduitEvents.turnCompleted || ConduitEvents.turnFailed:
        _forget(id);
    }
    return envelope;
  }

  Map<String, Object?> _append(String id, String whole) {
    final text = _wholePairs(whole);
    final held = _text[id];
    _text[id] = text;
    return held == null ? _textAppend(0, text) : _continue(held, text);
  }

  Map<String, Object?> _change(String id, List<Object?> whole) {
    final blocks = [for (final block in whole) _heldBlock(block)];
    final held = _blocks[id];
    _blocks[id] = blocks;
    if (held == null) {
      return <String, Object?>{'from': 0, 'blocks': blocks};
    }
    var from = 0;
    while (from < held.length &&
        from < blocks.length &&
        _same(held[from], blocks[from])) {
      from++;
    }
    if (from < held.length && from < blocks.length) {
      if (_grown(held[from], blocks[from]) case final grow?) {
        return <String, Object?>{
          'from': from,
          'grow': grow,
          'blocks': blocks.sublist(from + 1),
        };
      }
    }
    return <String, Object?>{'from': from, 'blocks': blocks.sublist(from)};
  }

  static bool _same(Object? a, Object? b) =>
      identical(a, b) || const DeepCollectionEquality().equals(a, b);

  /// [now] as [held] continued: both `text` blocks, alike but for their
  /// markdown, which keeps a beginning.
  static Map<String, Object?>? _grown(Object? held, Object? now) {
    if (held is! Map || now is! Map) return null;
    if (held['kind'] != 'text' || now['kind'] != 'text') return null;
    final before = held['markdown'];
    final after = now['markdown'];
    if (before is! String || after is! String) return null;
    if (held.length != now.length) return null;
    for (final key in now.keys) {
      if (key != 'markdown' && !_same(held[key], now[key])) return null;
    }
    final grow = _continue(before, after);
    return grow['offset'] == 0 && !grow.containsKey('held') ? null : grow;
  }

  /// [now] after [held]: what follows it, or, when [now] does not start
  /// with all of it (a parser closing an open code fence on every frame, a
  /// rewritten tail), what follows the longest beginning they share, with
  /// what the client holds to check against. Nothing shared is a reset.
  static Map<String, Object?> _continue(String held, String now) {
    if (now.startsWith(held)) {
      return _textAppend(held.length, now.substring(held.length));
    }
    final shortest = held.length < now.length ? held.length : now.length;
    var shared = 0;
    while (shared < shortest &&
        held.codeUnitAt(shared) == now.codeUnitAt(shared)) {
      shared++;
    }
    // Two texts can share a high surrogate and differ in its pair.
    if (shared > 0 && _isHighSurrogate(now.codeUnitAt(shared - 1))) shared--;
    if (shared == 0) return _textAppend(0, now);
    return <String, Object?>{
      ..._textAppend(shared, now.substring(shared)),
      'held': held.length,
    };
  }

  /// A `text` block as the client is let hold it ([_wholePairs]).
  static Object? _heldBlock(Object? block) {
    if (block is! Map || block['kind'] != 'text') return block;
    final markdown = block['markdown'];
    if (markdown is! String) return block;
    final kept = _wholePairs(markdown);
    return identical(kept, markdown)
        ? block
        : <String, Object?>{...block.cast<String, Object?>(), 'markdown': kept};
  }

  /// [text] without a high surrogate it ends with, which goes with its pair
  /// in the next frame: a lone surrogate does not survive the JSON and UTF-8
  /// on the way to the client, so no cut falls inside a pair.
  static String _wholePairs(String text) {
    if (text.isEmpty) return text;
    return _isHighSurrogate(text.codeUnitAt(text.length - 1))
        ? text.substring(0, text.length - 1)
        : text;
  }

  static bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

  static Map<String, Object?> _textAppend(int offset, String text) =>
      <String, Object?>{'offset': offset, 'text': text};
}
