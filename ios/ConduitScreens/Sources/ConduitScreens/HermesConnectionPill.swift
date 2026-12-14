#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// The Hermes connection in use, named at the centre of the drawer's top
  /// bar, as the sliding sidebar's `HermesConnectionHeaderSwitcher` names
  /// it: the glass pill the chat header uses for its model, with a chevron.
  /// A tap opens the saved connections as a menu, each with its summary
  /// and the one in use checked; picking another switches to it.
  final class HermesConnectionPill: UIButton {
    /// The widest it grows (`kConduitAdaptiveToolbarMaxModelSelectorWidth`)
    /// and the narrowest (the Flutter pill's least width).
    static let maxWidth: CGFloat = 320
    static let minWidth: CGFloat = 96

    var onChoose: ((String) -> Void)?

    init() {
      super.init(frame: .zero)
      var configuration: UIButton.Configuration
      if #available(iOS 26, *) {
        configuration = .glass()
      } else {
        configuration = .gray()
      }
      configuration.cornerStyle = .capsule
      // The Flutter pill's insets and chevron
      // (`kConduitModelSelectorChevronExtent`, `_kConduitNativeModelChevronPadding`).
      configuration.contentInsets = NSDirectionalEdgeInsets(
        top: 0, leading: 13, bottom: 0, trailing: 13)
      configuration.image = UIImage(
        systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13))
      configuration.imagePlacement = .trailing
      configuration.imagePadding = 6
      configuration.titleLineBreakMode = .byTruncatingTail
      // The model's title style (17 pt regular), scaled as the bar allows.
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        [weak self] attributes in
        var attributes = attributes
        attributes.font = .preferredFont(forTextStyle: .body, compatibleWith: self?.traitCollection)
        return attributes
      }
      self.configuration = configuration
      // The bar keeps its height: the name stops growing before it clips.
      maximumContentSizeCategory = .accessibilityMedium
      showsMenuAsPrimaryAction = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      setNeedsUpdateConfiguration()
    }

    /// Names `model`'s connection and lists them all in the menu.
    func show(_ model: HermesConnectionsModel, strings: ConduitStrings, colors: ChatListColors) {
      guard let current = model.current else { return }
      configuration?.title = current.name
      configuration?.baseForegroundColor = colors.foreground
      accessibilityLabel = current.name
      accessibilityHint = strings.hermesSwitchConnectionTitle
      menu = UIMenu(
        children: model.connections.map { connection in
          UIAction(
            title: connection.name, subtitle: hermesConnectionSummary(connection, strings),
            state: connection.id == current.id ? .on : .off
          ) { [weak self] _ in self?.onChoose?(connection.id) }
        })
    }

    /// Its width for the name, inside `available`.
    func width(fitting available: CGFloat) -> CGFloat {
      let fit = sizeThatFits(
        CGSize(width: CGFloat.greatestFiniteMagnitude, height: SidebarMetrics.button)
      ).width
      return max(0, min(max(fit, Self.minWidth), available, Self.maxWidth))
    }
  }
#endif
