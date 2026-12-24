import 'package:meta/meta.dart';

/// One header in a connection's editor. [saved] is the value the connection
/// was filled with, null for a header added in the form. [typed] is the value
/// given in the form.
typedef EditedHeader = ({String? saved, String? typed});

/// The headers a connection editor holds, and the one rule for them: a saved
/// value belongs to the server it was saved for.
///
/// At another server a saved header asks for a value of its own, and is not
/// sent until it has one. Back at the saved server it has its saved value
/// again, and what was typed for the other one is not sent there.
@immutable
final class EditedHeaders {
  const EditedHeaders([this.rows = const {}]);

  EditedHeaders.saved(Map<String, String> headers)
    : rows = {
        for (final MapEntry(:key, :value) in headers.entries)
          key: (saved: value, typed: null),
      };

  /// By name, in the order the editor lists them.
  final Map<String, EditedHeader> rows;

  /// The headers to send, to [another] server than the saved one or to it.
  Map<String, String> toSend({required bool another}) => {
    for (final MapEntry(:key, value: (:saved, :typed)) in rows.entries)
      if (saved == null)
        key: typed ?? ''
      else if (!another)
        key: saved
      else if (!_blank(typed))
        key: typed!,
  };

  /// The headers that ask for a value: none at the saved server.
  List<String> asking({required bool another}) => [
    if (another)
      for (final MapEntry(:key, value: (:saved, :typed)) in rows.entries)
        if (saved != null && _blank(typed)) key,
  ];

  /// With [name] given [value]. At [another] server that answers for a saved
  /// header; at the saved one it takes the saved value's place.
  EditedHeaders withValue(String name, String value, {required bool another}) {
    final listed = nameOf(name) ?? name;
    final saved = rows[listed]?.saved;
    return EditedHeaders({
      ...rows,
      listed: (saved: another ? saved : null, typed: value),
    });
  }

  EditedHeaders without(String name) =>
      EditedHeaders({...rows}..remove(nameOf(name)));

  /// The listed header [name] names, in any case, or null.
  String? nameOf(String name) => rows.keys
      .where((listed) => listed.toLowerCase() == name.toLowerCase())
      .firstOrNull;

  static bool _blank(String? value) => value == null || value.trim().isEmpty;
}
