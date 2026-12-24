import 'dart:convert';

/// Payload key of an `updateChat` op that records a local edit of the chat's
/// own generation `params`.
const String kUpdateChatParamsEditKey = 'paramsEdit';

/// Payload key of an `updateChat` op that records an explicit local choice of
/// the chat's active branch.
const String kUpdateChatBranchEditKey = 'branchEdit';

/// Every flag an `updateChat` payload may carry.
const Set<String> kUpdateChatEditFlagKeys = <String>{
  kUpdateChatParamsEditKey,
  kUpdateChatBranchEditKey,
  'folderEdit',
  'titleEdit',
  'modelsEdit',
  'pinEdit',
  'archiveEdit',
};

/// Unversioned updates were queued before field-level intent was recorded.
class ChatUpdateEdits {
  const ChatUpdateEdits._(this.flags, this.legacy);
  static const none = ChatUpdateEdits._({}, false);

  factory ChatUpdateEdits.decode(String payload) {
    final map = jsonDecode(payload) as Map<String, dynamic>;
    validate(map);
    return ChatUpdateEdits._(
      map.keys.toSet()..remove('v'),
      !map.containsKey('v'),
    );
  }

  static void validate(Map<String, dynamic> payload) {
    for (final entry in payload.entries) {
      if (entry.key == 'v'
          ? entry.value is int && entry.value == 2
          : kUpdateChatEditFlagKeys.contains(entry.key) &&
                entry.value == true) {
        continue;
      }
      throw ArgumentError('Invalid updateChat version or edit flag');
    }
  }

  final Set<String> flags;
  final bool legacy;
  bool get folder => legacy || flags.contains('folderEdit');
  bool get title => legacy || flags.contains('titleEdit');
  bool get pin => legacy || flags.contains('pinEdit');
  bool get archive => legacy || flags.contains('archiveEdit');
  bool get models => flags.contains('modelsEdit');
  bool get params => flags.contains(kUpdateChatParamsEditKey);
  bool get branch => flags.contains(kUpdateChatBranchEditKey);

  /// The edits by name, for a new update: an unversioned one named none.
  Map<String, bool> get named => {
    if (folder) 'folderEdit': true,
    if (title) 'titleEdit': true,
    if (pin) 'pinEdit': true,
    if (archive) 'archiveEdit': true,
    if (models) 'modelsEdit': true,
    if (params) kUpdateChatParamsEditKey: true,
    if (branch) kUpdateChatBranchEditKey: true,
  };

  factory ChatUpdateEdits.union(Iterable<String> payloads) {
    final flags = <String>{};
    var legacy = false;
    for (final payload in payloads) {
      final edits = ChatUpdateEdits.decode(payload);
      flags.addAll(edits.flags);
      legacy |= edits.legacy;
    }
    return ChatUpdateEdits._(flags, legacy);
  }
}
