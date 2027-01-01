import 'search_folding.dart';

/// [text] in lower case with the plain letter in place of an accented one, for an id
/// that takes ASCII only. Also those that are letters of their own to a search.
String plainLetters(String text) =>
    foldForSearch(text)
        .replaceAllMapped(_ownLetters, (match) => _plainOf[match.group(0)]!);

const _plainOf = {'æ': 'ae', 'œ': 'oe', 'ø': 'o', 'ł': 'l', 'đ': 'd', 'ı': 'i'};
final _ownLetters = RegExp('[${_plainOf.keys.join()}]');
