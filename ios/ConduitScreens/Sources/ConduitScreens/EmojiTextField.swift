import Foundation

/// What a field for one emoji holds, as the core's `lastEmojiIn` has it: the
/// shared cases are in `folder_emoji.json`.
enum OneEmoji {
  /// The last emoji in `typed`, a flag, a skin tone or a joined sequence whole.
  static func last(in typed: String) -> String? {
    typed.last(where: isEmoji).map(String.init)
  }

  private static func isEmoji(_ character: Character) -> Bool {
    String(character).range(of: sequence, options: .regularExpression) != nil
  }

  /// The core's `_emojiSequence`, for one glyph.
  private static let sequence =
    #"^(?:\p{Regional_Indicator}{2}"#
    + #"|[#*0-9]\x{FE0F}?\x{20E3}"#
    + #"|\p{Extended_Pictographic}[\x{FE0F}\p{Emoji_Modifier}]?[\x{E0020}-\x{E007F}]*"#
    + #"(?:\x{200D}\p{Extended_Pictographic}[\x{FE0F}\p{Emoji_Modifier}]?)*)$"#
}

#if os(iOS)
  import UIKit

  /// A field for one emoji. It opens the emoji keyboard where the person has
  /// one, another emoji takes the place of the last, and it takes nothing else.
  ///
  /// The app compiles this file too (`ios/Runner`): it does not link the
  /// package in every build.
  final class EmojiTextField: UITextField, UITextFieldDelegate {
    override init(frame: CGRect) {
      super.init(frame: frame)
      delegate = self
      autocorrectionType = .no
      smartInsertDeleteType = .no
    }

    required init?(coder: NSCoder) { nil }

    // Not remembered with the keyboards of other fields.
    override var textInputContextIdentifier: String? { "" }

    override var textInputMode: UITextInputMode? {
      UITextInputMode.activeInputModes.first { $0.primaryLanguage == "emoji" }
        ?? super.textInputMode
    }

    func textField(
      _ textField: UITextField, shouldChangeCharactersIn range: NSRange,
      replacementString string: String
    ) -> Bool {
      guard let emoji = string.isEmpty ? "" : OneEmoji.last(in: string) else { return false }
      text = emoji
      sendActions(for: .editingChanged)
      return false
    }
  }
#endif
