import 'package:conduit_core/utils/plain_letters.dart';

/// Helpers for the slash-command identity of a workspace prompt.
///
/// Open WebUI stores a prompt command as a bare token (no leading slash) and
/// validates it against `^[a-zA-Z0-9-_]+$`. In the editor we present the token
/// with a normalized leading slash so it reads the way a user types it in chat
/// (`/summarize`), but every value submitted to the server is stripped back to
/// the bare token. Keep display and submission concerns funnelled through this
/// class so the two never drift.
abstract final class WorkspacePromptCommand {
  static final RegExp _valid = RegExp(r'^[a-zA-Z0-9_-]+$');
  static final RegExp _leadingSlashes = RegExp(r'^/+');
  static final RegExp _whitespace = RegExp(r'\s+');
  static final RegExp _letterOrDigit = RegExp('[a-z0-9]');
  static final RegExp _illegal = RegExp(r'[^a-zA-Z0-9_-]');

  /// The bare token submitted to the server: trimmed, with any leading slashes
  /// removed. Interior characters are left untouched so validation can reject
  /// an illegal command rather than silently mangling it.
  static String strip(String raw) =>
      raw.trim().replaceFirst(_leadingSlashes, '').trim();

  /// The normalized display form shown in the editor: always exactly one
  /// leading slash in front of the bare token.
  static String display(String raw) => '/${strip(raw)}';

  /// Whether [raw] (after stripping) is a legal command token. An empty token
  /// is invalid — a prompt must have a command.
  static bool isValid(String raw) {
    final token = strip(raw);
    return token.isNotEmpty && _valid.hasMatch(token);
  }

  /// Derives a safe command token from a display [name], mirroring Open WebUI's
  /// `slugify`: fold accents, collapse whitespace to hyphens, drop anything
  /// outside `[a-zA-Z0-9-_]`, and lowercase. Used to auto-fill the command in
  /// create mode until the user edits it manually.
  ///
  /// Empty where no letter or digit is left, as for a name in another script:
  /// hyphens alone would be the command of every such prompt.
  static String slugify(String name) {
    final slug = plainLetters(name.trim())
        .replaceAll(_whitespace, '-')
        .replaceAll(_illegal, '');
    return _letterOrDigit.hasMatch(slug) ? slug : '';
  }
}
