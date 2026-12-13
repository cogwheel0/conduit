import 'package:characters/characters.dart';

/// The most characters of a model's name the composer's placeholder shows.
/// A longer name ends in an ellipsis; the header's model pill shows it
/// whole.
const int kChatComposerPlaceholderMaxNameLength = 24;

String? composerPlaceholderName(String? modelName) {
  final name = modelName?.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (name == null || name.isEmpty) return null;
  final characters = name.characters;
  const maxLength = kChatComposerPlaceholderMaxNameLength;
  return characters.length <= maxLength
      ? name
      : '${characters.take(maxLength - 1).toString().trimRight()}\u2026';
}
