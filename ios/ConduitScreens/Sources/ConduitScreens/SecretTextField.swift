#if os(iOS)
  import UIKit

  /// A field for a secret that is not an account's password: an API key, a
  /// token, a header's value, a tool's password. iOS never offers to save it.
  ///
  /// iOS 27 takes any secure field that leaves the window with text in it for
  /// a sign-in's password, whatever its `textContentType`, also one that is no
  /// longer secure by then. So this one leaves empty, and has its text again
  /// should it come back (a screen that covered the page has gone).
  ///
  /// Never the same field as one for plain text (a table's cells): iOS
  /// remembers that it was secure, and takes that text for the password.
  ///
  /// The app compiles this file too (`ios/Runner`): it does not link the
  /// package in every build.
  final class SecretTextField: UITextField {
    private var kept: String?

    /// What it holds, also while it is off the screen and `text` is empty.
    var secret: String { kept ?? super.text ?? "" }

    override var text: String? {
      get { super.text }
      set {
        kept = nil
        super.text = newValue
      }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
      super.willMove(toWindow: newWindow)
      guard newWindow == nil, window != nil else { return }
      // Ends the editing first, which reports the text as typed.
      if isFirstResponder { resignFirstResponder() }
      kept = super.text
      super.text = ""
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window != nil, let kept { text = kept }
    }
  }
#endif
