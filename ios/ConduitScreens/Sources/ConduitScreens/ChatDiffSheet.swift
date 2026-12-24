#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit

  /// A Hermes reply's changed files, one diff at a time, in a sheet over the
  /// chat: the file's name and the path it is listed under, its lines in a
  /// list, ‹ › to the other files, Copy and Select Text. The sheet keeps the
  /// files it opened with: a newer version of the answer does not change it.
  ///
  /// Lines wrap rather than scroll sideways. A sheet on a phone is narrow, a
  /// list's lines cannot scroll sideways together, and at the largest text
  /// sizes a sideways scroll shows a few characters at a time. A wrapped
  /// line keeps its number and sign in their own columns, so it still reads
  /// as one line.
  final class ChatDiffSheet: UIViewController, UICollectionViewDelegate {
    /// The sheet for `files`, opened at the one at `index`, in a navigation
    /// controller (its bar and toolbar), with medium and large detents.
    static func presented(
      files: [ChangedFileDto], index: Int, workingDirectory: String?, strings: ConduitStrings
    ) -> UINavigationController {
      let sheet = ChatDiffSheet(files: files, index: index, workingDirectory: workingDirectory, strings: strings)
      let navigation = UINavigationController(rootViewController: sheet)
      navigation.modalPresentationStyle = .pageSheet
      navigation.isToolbarHidden = false
      if let presentation = navigation.sheetPresentationController {
        presentation.detents = [.medium(), .large()]
        presentation.prefersGrabberVisible = true
      }
      return navigation
    }

    private let files: [ChangedFileDto]
    private let workingDirectory: String?
    private let strings: ConduitStrings
    private var index: Int
    private var lines: [ChangedFiles.Line] = []
    /// How many digits the number column holds; none without numbers.
    private var digits = 0
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, Int>!
    private let heading = PageItemCell.label(.headline, .label)
    private let path = PageItemCell.label(.caption1, .secondaryLabel)
    private let titleView = UIStackView()
    private let counts = UILabel()
    private let empty = PageItemCell.label(.subheadline, .secondaryLabel)
    private var previousFile: UIBarButtonItem!
    private var nextFile: UIBarButtonItem!

    private init(files: [ChangedFileDto], index: Int, workingDirectory: String?, strings: ConduitStrings) {
      self.files = files
      self.index = files.indices.contains(index) ? index : 0
      self.workingDirectory = workingDirectory
      self.strings = strings
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .systemBackground
      // Not a list layout: a list's cells are at least 44 points tall, and a
      // diff's lines sit one under the other like text.
      let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(20))
      let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
      collectionView = UICollectionView(
        frame: view.bounds,
        collectionViewLayout: UICollectionViewCompositionalLayout(section: NSCollectionLayoutSection(group: group)))
      collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      collectionView.delegate = self
      let registration = UICollectionView.CellRegistration<DiffLineCell, Int> { [weak self] cell, _, row in
        guard let self, self.lines.indices.contains(row) else { return }
        cell.show(self.lines[row], digits: self.digits, strings: self.strings)
      }
      dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { view, path, row in
        view.dequeueConfiguredReusableCell(using: registration, for: path, item: row)
      }
      view.addSubview(collectionView)
      empty.textAlignment = .center
      empty.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(empty)
      NSLayoutConstraint.activate([
        empty.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        empty.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
        empty.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
      ])
      setUpBars()
      showFile()
    }

    private func setUpBars() {
      for label in [heading, path] {
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingMiddle
        label.textAlignment = .center
      }
      titleView.axis = .vertical
      titleView.alignment = .center
      titleView.addArrangedSubview(heading)
      titleView.addArrangedSubview(path)
      titleView.isAccessibilityElement = true
      titleView.accessibilityTraits = .header
      navigationItem.titleView = titleView
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        title: strings.done, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
      navigationItem.leftBarButtonItem = UIBarButtonItem(
        title: strings.more, image: UIImage(systemName: "ellipsis.circle"), primaryAction: nil,
        menu: UIMenu(children: [
          UIAction(title: strings.copy, image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in self?.copyFile() },
          UIAction(title: strings.nativeChatPageSelectText, image: UIImage(systemName: "selection.pin.in.out")) {
            [weak self] _ in self?.selectText()
          },
        ]))
      counts.adjustsFontForContentSizeCategory = true
      previousFile = UIBarButtonItem(
        image: UIImage(systemName: "chevron.backward"), primaryAction: UIAction { [weak self] _ in self?.step(-1) })
      previousFile.accessibilityLabel = strings.previousLabel
      nextFile = UIBarButtonItem(
        image: UIImage(systemName: "chevron.forward"), primaryAction: UIAction { [weak self] _ in self?.step(1) })
      nextFile.accessibilityLabel = strings.nextLabel
      let middle = [UIBarButtonItem.flexibleSpace(), UIBarButtonItem(customView: counts), .flexibleSpace()]
      toolbarItems = files.count > 1 ? [previousFile] + middle + [nextFile] : middle
    }

    private func step(_ by: Int) {
      guard files.indices.contains(index + by) else { return }
      index += by
      showFile()
      UIAccessibility.post(notification: .screenChanged, argument: titleView)
    }

    private func showFile() {
      let file = files[index]
      let shown = ChangedFiles.lines(file)
      lines = shown.lines
      let widest = lines.compactMap(\.number).max() ?? 0
      digits = shown.numbered ? String(widest).count : 0
      let name = file.path.isEmpty ? strings.hermesDiffUnnamedFile : ChangedFiles.name(file.path)
      let shownPath = ChangedFiles.shownPath(file.path, workingDirectory: workingDirectory)
      heading.text = name
      path.text = shownPath
      path.isHidden = shownPath.isEmpty || shownPath == name
      titleView.accessibilityLabel = path.isHidden ? name : "\(name), \(shownPath)"
      let said = strings.hermesDiffLineCounts(added: file.added, removed: file.removed)
      showCounts()
      counts.accessibilityLabel = said
      empty.text = said
      empty.isHidden = !lines.isEmpty
      previousFile.isEnabled = index > 0
      nextFile.isEnabled = index < files.count - 1
      var snapshot = NSDiffableDataSourceSnapshot<Int, Int>()
      snapshot.appendSections([0])
      snapshot.appendItems(Array(lines.indices))
      // The rows keep their ids from file to file: every cell is drawn again.
      dataSource.applySnapshotUsingReloadData(snapshot)
      collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: false)
    }

    private func showCounts() {
      counts.attributedText = LineCounts.text(added: files[index].added, removed: files[index].removed)
      counts.sizeToFit()
    }

    /// Every line shown is drawn again in the new weight, where it is; the
    /// rest take it as they come.
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      guard isViewLoaded, previous?.legibilityWeight != traitCollection.legibilityWeight else { return }
      showCounts()
      var snapshot = dataSource.snapshot()
      snapshot.reconfigureItems(snapshot.itemIdentifiers)
      dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func copyFile() {
      UIPasteboard.general.string = ChangedFiles.text(files[index])
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// The file's diff as a patch holds it, in a text view to select in.
    private func selectText() {
      let text = NSAttributedString(
        string: ChangedFiles.text(files[index]),
        attributes: [
          .font: UIFont.preferredFont(forTextStyle: .footnote).monospaced(), .foregroundColor: UIColor.label,
        ])
      navigationController?.pushViewController(
        SelectTextController(text: text, done: strings.done, title: strings.nativeChatPageSelectText), animated: true)
    }

    /// A long press on a line copies it.
    func collectionView(
      _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
      point: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard indexPaths.count == 1, let row = indexPaths.first.flatMap(dataSource.itemIdentifier(for:)),
        lines.indices.contains(row), !lines[row].separator
      else { return nil }
      let text = lines[row].text
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [strings] _ in
        UIMenu(children: [
          UIAction(title: strings.copy, image: UIImage(systemName: "doc.on.doc")) { _ in
            UIPasteboard.general.string = text
          }
        ])
      }
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
      false
    }
  }

  /// One diff line: its number, its sign and its text, monospaced, on a
  /// green or red ground when added or removed. VoiceOver says "Added:" or
  /// "Removed:" before the text, so the kind is heard as well as seen.
  private final class DiffLineCell: UICollectionViewCell {
    private let number = UILabel()
    private let sign = UILabel()
    private let text = UILabel()
    private let rule = UIView()
    private var numberWidth: NSLayoutConstraint!
    private var signWidth: NSLayoutConstraint!
    private var digits = 0

    override init(frame: CGRect) {
      super.init(frame: frame)
      for label in [number, sign, text] { label.adjustsFontForContentSizeCategory = true }
      number.textAlignment = .right
      number.textColor = .tertiaryLabel
      sign.textAlignment = .center
      text.numberOfLines = 0
      text.lineBreakMode = .byCharWrapping
      rule.backgroundColor = .separator
      for view in [number, sign] {
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
      }
      let line = UIStackView(arrangedSubviews: [number, sign, text])
      line.spacing = 6
      line.alignment = .firstBaseline
      for view in [line, rule] {
        view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(view)
      }
      numberWidth = number.widthAnchor.constraint(equalToConstant: 0)
      signWidth = sign.widthAnchor.constraint(equalToConstant: 0)
      let margins = contentView.layoutMarginsGuide
      NSLayoutConstraint.activate([
        line.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 1),
        line.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -1),
        line.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
        line.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        numberWidth,
        signWidth,
        rule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
        rule.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        rule.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
        rule.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
      ])
      isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory { sizeNumbers() }
    }

    /// The number column holds the file's widest number, and the sign's
    /// one character, at this text size.
    private func sizeNumbers() {
      func width(_ text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: number.font as Any]).width)
      }
      numberWidth.constant = digits == 0 ? 0 : width(String(repeating: "0", count: digits))
      signWidth.constant = width("+")
    }

    func show(_ line: ChangedFiles.Line, digits: Int, strings: ConduitStrings) {
      let mono = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traitCollection).monospaced()
      number.font = mono
      sign.font = mono
      text.font = line.kind == .note ? mono.styled(.traitItalic) : mono
      self.digits = digits
      sizeNumbers()
      rule.isHidden = !line.separator
      for view in [number, sign, text] { view.isHidden = line.separator || (view === number && digits == 0) }
      number.text = line.number.map(String.init)
      sign.text = line.sign
      text.text = line.text
      var ground: UIColor = .clear
      var ink: UIColor = .secondaryLabel
      switch line.kind {
      case .added:
        ground = .systemGreen.withAlphaComponent(0.14)
        ink = .label
        accessibilityLabel = strings.workspacePromptHistoryDiffAddedLine(line: line.text)
      case .removed:
        ground = .systemRed.withAlphaComponent(0.14)
        ink = .label
        accessibilityLabel = strings.workspacePromptHistoryDiffRemovedLine(line: line.text)
      case .hunk:
        ground = .secondarySystemBackground
        accessibilityLabel = line.text
      case .note:
        ink = .tertiaryLabel
        accessibilityLabel = line.text
      case .context, .unknown:
        accessibilityLabel = line.text
      }
      text.textColor = ink
      sign.textColor = ink
      var background = UIBackgroundConfiguration.clear()
      background.backgroundColor = ground
      backgroundConfiguration = background
      // An empty note only marks where one edit of the file ends.
      isAccessibilityElement = !line.separator
    }
  }
#endif
