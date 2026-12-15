#if os(iOS)
  import UIKit

  /// The composer's notices (a draft that could not be saved, with Retry; a
  /// permission refused, with Open Settings) pass in the capsule over the
  /// message box, as Flutter's page shows them in a snack bar: nothing is
  /// presented, so the message box keeps the keyboard and the caret, and
  /// typing goes on. VoiceOver hears the words once without its focus
  /// moving, and the action is a button in the capsule while it shows.
  extension ChatPageContentController {
    /// How long a notice passes, as Flutter's snack bar; one with an action
    /// longer, to reach it.
    private static let passes: TimeInterval = 4
    private static let passesWithAction: TimeInterval = 8

    /// The capsule's words with the action beside them.
    func wireNoticeBar() {
      noticeAction.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
          for: .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .semibold))
        return attributes
      }
      noticeAction.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 0)
      noticeAction.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      noticeAction.setContentHuggingPriority(.required, for: .horizontal)
      noticeAction.setContentCompressionResistancePriority(.required, for: .horizontal)
      noticeAction.isHidden = true
      noticeAction.addAction(UIAction { [weak self] _ in self?.noticeActed() }, for: .primaryActionTriggered)
      let row = UIStackView(arrangedSubviews: [notice, noticeAction])
      row.alignment = .center
      row.spacing = 4
      row.translatesAutoresizingMaskIntoConstraints = false
      noticeBar.contentView.addSubview(row)
      NSLayoutConstraint.activate([
        row.topAnchor.constraint(equalTo: noticeBar.contentView.topAnchor, constant: 6),
        row.bottomAnchor.constraint(equalTo: noticeBar.contentView.bottomAnchor, constant: -6),
        row.leadingAnchor.constraint(equalTo: noticeBar.contentView.leadingAnchor, constant: 12),
        row.trailingAnchor.constraint(equalTo: noticeBar.contentView.trailingAnchor, constant: -12),
      ])
    }

    /// The action shows with its notice, never over dictation's state.
    func showNoticeAction(dictating: Bool) {
      let action = dictating ? nil : notices.passing?.action
      noticeAction.configuration?.title = action
      if noticeAction.isHidden != (action == nil) { noticeAction.isHidden = action == nil }
    }

    /// A newer notice from the composer: shown in the capsule, heard once
    /// (not again for the same words, as a failure on every keystroke
    /// would), and gone when its time is up.
    func sayPassing() {
      noticeTimer?.invalidate()
      noticeTimer = nil
      showStatus()
      guard let passing = notices.passing else {
        noticeHeard = nil
        return
      }
      if passing.text != noticeHeard {
        noticeHeard = passing.text
        UIAccessibility.post(notification: .announcement, argument: passing.text)
      }
      schedulePassing(passing.revision, after: passing.action == nil ? Self.passes : Self.passesWithAction)
    }

    private func schedulePassing(_ revision: Int?, after delay: TimeInterval) {
      let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated { self?.passingEnded(revision) }
      }
      RunLoop.main.add(timer, forMode: .common)
      noticeTimer = timer
    }

    /// Its time is up, unless VoiceOver is on it: it stays while it is.
    private func passingEnded(_ revision: Int?) {
      if noticeAction.accessibilityElementIsFocused() || notice.accessibilityElementIsFocused() {
        schedulePassing(revision, after: 2)
        return
      }
      noticeTimer = nil
      notices.dismiss(revision: revision)
      if notices.passing == nil { noticeHeard = nil }
      showStatus()
    }

    /// The action pressed: handed to the app once, and the notice goes. The
    /// message box keeps the keyboard.
    private func noticeActed() {
      guard let revision = notices.act() else { return }
      noticeTimer?.invalidate()
      noticeTimer = nil
      noticeHeard = nil
      handOff?(.composerNoticeAction(revision))
      showStatus()
    }
  }
#endif
