import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/conduit_input_styles.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/src/label_over.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'folder_icon.dart';

/// A folder icon that is none of the listed ones: a field for one emoji.
/// Android opens its usual keyboard, as no app can ask for the emoji one.
class FolderEmojiField extends StatefulWidget {
  const FolderEmojiField({
    super.key,
    required this.icon,
    required this.onChanged,
  });

  /// The icon chosen, as a folder saves it. One chosen elsewhere empties the
  /// field.
  final String? icon;

  /// The icon to save for what is typed; null once the field is empty.
  final ValueChanged<String?> onChanged;

  @override
  State<FolderEmojiField> createState() => _FolderEmojiFieldState();
}

class _FolderEmojiFieldState extends State<FolderEmojiField> {
  final _typed = TextEditingController();

  @override
  void didUpdateWidget(FolderEmojiField old) {
    super.didUpdateWidget(old);
    if (_typed.text.isNotEmpty &&
        folderIconForEmoji(_typed.text) != widget.icon) {
      _typed.clear();
    }
  }

  @override
  void dispose() {
    _typed.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return LabelOver(
      label: l10n.folderIconOther,
      onIOS: false,
      builder: (label) => AdaptiveTextField(
        key: const ValueKey<String>('folder-emoji-field'),
        controller: _typed,
        autocorrect: false,
        enableSuggestions: false,
        inputFormatters: const [OneEmojiFormatter()],
        placeholder: l10n.folderIconOther,
        decoration: context.conduitInputStyles
            .standard(hint: l10n.folderIconOtherHint)
            .copyWith(labelText: label),
        onChanged: (emoji) =>
            widget.onChanged(emoji.isEmpty ? null : folderIconForEmoji(emoji)),
      ),
    );
  }
}

/// Keeps a field at one emoji: another takes its place, deleting any of it
/// empties the field, and anything else isn't taken.
@visibleForTesting
class OneEmojiFormatter extends TextInputFormatter {
  const OneEmojiFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    final old = oldValue.text;
    final text = newValue.text;
    if (text == old) return newValue;
    if (text.isEmpty) return TextEditingValue.empty;
    final selected = oldValue.selection;
    final replaced =
        selected.isValid && selected.textInside(old).length == old.length;
    if (!replaced && old.contains(text)) return TextEditingValue.empty;
    final emoji = lastEmojiIn(replaced ? text : text.replaceFirst(old, ''));
    return emoji == null
        ? oldValue
        : TextEditingValue(
            text: emoji,
            selection: TextSelection.collapsed(offset: emoji.length),
          );
  }
}

const _iconRow = 'folder-icon';
const _emojiRow = 'folder-emoji';
const _default = '__default__';

/// The icon's rows on the iPhone's folder sheet, with the [emoji] typed there.
/// [own]: the icon the folder has, whichever is picked.
List<NativeSheetItemConfig> folderIconSheetItems(
  AppLocalizations l10n,
  String? icon, {
  required String? own,
  String emoji = '',
}) => [
  NativeSheetItemConfig(
    id: _iconRow,
    title: l10n.icon,
    subtitle: l10n.folderIconDescription,
    sfSymbol: 'folder.badge.gearshape',
    kind: NativeSheetItemKind.searchablePicker,
    value: icon ?? _default,
    options: [
      NativeSheetOptionConfig(
        id: _default,
        label: l10n.defaultLabel,
        sfSymbol: 'folder',
      ),
      // An icon chosen on the web stays the folder's choice.
      for (final custom in {
        ?customFolderIconAlias(own),
        ?customFolderIconAlias(icon),
      })
        NativeSheetOptionConfig(
          id: custom,
          label: customFolderIconLabel(custom),
        ),
      for (final option in folderIconOptions)
        NativeSheetOptionConfig(
          id: option.alias,
          label: localizedFolderIconLabel(l10n, option),
          sfSymbol: option.sfSymbol,
        ),
    ],
  ),
  NativeSheetItemConfig(
    id: _emojiRow,
    title: l10n.folderIconOther,
    subtitle: l10n.folderIconOtherDescription,
    sfSymbol: 'face.smiling',
    kind: NativeSheetItemKind.textField,
    keyboard: NativeSheetKeyboard.emoji,
    value: emoji,
  ),
];

/// The same rows as the sheet's [values] have them.
List<NativeSheetItemConfig> folderIconSheetItemsAgain(
  AppLocalizations l10n,
  Map<String, Object?> values, {
  required String? own,
}) => folderIconSheetItems(
  l10n,
  _pickedIn(values),
  own: own,
  emoji: values[_emojiRow] as String? ?? '',
);

String? _pickedIn(Map<String, Object?>? values) {
  final picked = values?[_iconRow] as String?;
  return picked == _default ? null : picked;
}

/// The icon to save from the sheet's [values]: an emoji typed goes before the
/// one picked. Empty for the default.
String folderIconFromSheet(Map<String, Object?>? values) {
  final emoji = lastEmojiIn(values?[_emojiRow] as String? ?? '');
  if (emoji != null) return folderIconForEmoji(emoji);
  return _pickedIn(values) ?? '';
}
