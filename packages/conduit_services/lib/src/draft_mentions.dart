import 'dart:convert';

import 'package:conduit_core/features/chat/composer/composer_draft_store.dart'
    show draftWithMessages;
import 'package:collection/collection.dart' show mergeSort;
import 'package:conduit_protocol/conduit_protocol.dart';

/// What was picked in the words of a windows' draft (`@`, `$`): people, channels
/// and skills. The words are stored as they are shown, and these beside them, as
/// one of the draft's items: a version of the app that doesn't know it leaves it
/// where it is.
///
/// One counts only while its name stands at its place in the words. Else it is
/// text: a message never names whom or what nobody picked.
abstract final class DraftMentions {
  static const _kind = 'mentions';

  /// Whether the stored item [payload] is this.
  static bool isOne(String payload) => _read(payload) != null;

  /// [stored] without it: what the draft holds beside its words.
  static List<String> without(Iterable<String> stored) => [
    for (final payload in stored)
      if (!isOne(payload)) payload,
  ];

  /// Those of [stored] that are in [text].
  static List<ComposerMentionDto> of(Iterable<String> stored, String text) =>
      standing(text, [for (final payload in stored) ...?_read(payload)]);

  /// The item for [mentions] in [text]; null where none is in it.
  static String? encode(String text, Iterable<ComposerMentionDto> mentions) {
    final there = standing(text, mentions);
    if (there.isEmpty) return null;
    return jsonEncode({
      'kind': _kind,
      _kind: [for (final mention in there) mention.toJson()],
    });
  }

  /// Those of [messages], as they would go out, where these stand behind [text]
  /// ([draftWithMessages]).
  static List<ComposerMentionDto> behind(
    String text,
    Iterable<String> messages,
  ) {
    final all = draftWithMessages('', messages);
    if (all.isEmpty) return const [];
    final from = text.trim().isEmpty ? 0 : text.length + 2;
    return [
      for (final mention in (jsonDecode(all) as Map)['mentions'] as List? ?? [])
        if (_mention(mention) case final mention?)
          mention.copyWith(
            start: mention.start + from,
            end: mention.end + from,
          ),
    ];
  }

  /// Those of [mentions] whose name stands at its place in [text], in that order;
  /// of two that overlap the first. The Mac's `DraftWords` has the same rule
  /// (`draft_mentions.json`).
  static List<ComposerMentionDto> standing(
    String text,
    Iterable<ComposerMentionDto> mentions,
  ) {
    final inOrder = [...mentions];
    mergeSort(
      inOrder,
      compare: (one, other) => one.start != other.start
          ? one.start.compareTo(other.start)
          : one.end.compareTo(other.end),
    );
    var from = 0;
    return [
      for (final mention in inOrder)
        if (mention.start >= from &&
            mention.end <= text.length &&
            mention.start < mention.end &&
            mention.label.isNotEmpty &&
            text.substring(mention.start, mention.end) == _shown(mention))
          mention.copyWith(end: from = mention.end),
    ];
  }

  static String _shown(ComposerMentionDto mention) =>
      '${mention.kind == MentionKind.skill ? r'$' : '@'}${mention.label}';

  static List<ComposerMentionDto>? _read(String payload) {
    try {
      return switch (jsonDecode(payload)) {
        {'kind': _kind, _kind: final List<dynamic> mentions} => [
          for (final mention in mentions) ?_mention(mention),
        ],
        {'kind': _kind} => const [],
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  static ComposerMentionDto? _mention(Object? json) {
    try {
      return ComposerMentionDto.fromJson((json as Map).cast());
    } on Object {
      return null;
    }
  }
}
