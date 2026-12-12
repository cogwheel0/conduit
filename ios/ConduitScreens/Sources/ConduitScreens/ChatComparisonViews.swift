#if os(iOS)
  import ConduitStrings
  import UIKit

  /// Above a Compare Models answer: a segment per column, choosing which
  /// one the row draws, and Stop This Response while the one drawn runs.
  /// While a run's answers are still rows of their own, only that Stop. The
  /// system's control and a plain button: no pills, no card.
  final class ColumnStrip: UIStackView {
    private let control = UISegmentedControl()
    private let stop = UIButton(configuration: .plain())
    private var titles: [String] = []
    private var answers: [String] = []
    private var stopping: String?
    /// What a pick and a Stop do: set on each show, so a reused strip acts
    /// for the row it shows.
    private var select: ((String) -> Void)?
    private var stopTap: ((String) -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      axis = .vertical
      // The control takes the row's width and no more: long names are cut
      // short in their segments rather than push it off the row.
      alignment = .fill
      spacing = 4
      control.addAction(UIAction { [weak self] _ in self?.picked() }, for: .valueChanged)
      var configuration = UIButton.Configuration.plain()
      configuration.image = UIImage(systemName: "stop.fill")
      configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
      configuration.imagePadding = 6
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = UIFont.preferredFont(forTextStyle: .subheadline)
        return attributes
      }
      stop.configuration = configuration
      stop.contentHorizontalAlignment = .leading
      stop.addAction(
        UIAction { [weak self] _ in
          if let id = self?.stopping { self?.stopTap?(id) }
        }, for: .primaryActionTriggered)
      stop.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      addArrangedSubview(control)
      addArrangedSubview(stop)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(
      _ columns: TranscriptColumns, strings: ConduitStrings, select: @escaping (String) -> Void,
      stop: @escaping (String) -> Void
    ) {
      self.select = select
      stopTap = stop
      let words = TranscriptWords(strings)
      let next = columns.columns.map { words.column($0, of: columns.columns) }
      if next != titles {
        control.removeAllSegments()
        for (index, title) in next.enumerated() { control.insertSegment(withTitle: title, at: index, animated: false) }
        titles = next
      }
      answers = columns.columns.map(\.answerId)
      // Made again on each show, as the page redraws every row when the
      // text size changes.
      control.setTitleTextAttributes([.font: UIFont.preferredFont(forTextStyle: .footnote)], for: .normal)
      control.selectedSegmentIndex = answers.indices.contains(columns.shown) ? columns.shown : UISegmentedControl.noSegment
      control.isHidden = answers.count < 2
      control.accessibilityLabel = strings.chatComparisonTabsLabel
      stopping = columns.stop
      self.stop.isHidden = columns.stop == nil
      self.stop.configuration?.title = strings.chatComparisonStopAnswerAction
    }

    private func picked() {
      let index = control.selectedSegmentIndex
      guard answers.indices.contains(index) else { return }
      select?(answers[index])
    }
  }

  /// Merge Responses with more than two answers to read: each starts
  /// chosen, and Merge needs two, as Flutter's sheet has it. It closes with
  /// the page's chat (`chatOpened`), and its Merge acts for the chat it
  /// opened over.
  final class ChatMergeSheet: UINavigationController {
    init(
      candidates: [(id: String, title: String, text: String)], strings: ConduitStrings,
      merge: @escaping ([String]) -> Void
    ) {
      super.init(rootViewController: MergeSourcesList(candidates: candidates, strings: strings, merge: merge))
      sheetPresentationController?.detents = [.medium(), .large()]
      sheetPresentationController?.prefersGrabberVisible = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
  }

  private final class MergeSourcesList: UITableViewController {
    private let candidates: [(id: String, title: String, text: String)]
    private let strings: ConduitStrings
    private let merge: ([String]) -> Void
    private var chosen: Set<String>

    init(candidates: [(id: String, title: String, text: String)], strings: ConduitStrings, merge: @escaping ([String]) -> Void) {
      self.candidates = candidates
      self.strings = strings
      self.merge = merge
      chosen = Set(candidates.map(\.id))
      super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      title = strings.chatMergeResponsesAction
      tableView.register(UITableViewCell.self, forCellReuseIdentifier: "source")
      navigationItem.leftBarButtonItem = UIBarButtonItem(
        systemItem: .cancel, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
      let done = UIBarButtonItem(
        title: strings.chatMergeResponsesAction,
        primaryAction: UIAction { [weak self] _ in
          guard let self else { return }
          let sources = self.candidates.map(\.id).filter(self.chosen.contains)
          self.dismiss(animated: true)
          self.merge(sources)
        })
      done.style = .done
      navigationItem.rightBarButtonItem = done
      updateDone()
    }

    private func updateDone() { navigationItem.rightBarButtonItem?.isEnabled = chosen.count >= 2 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { candidates.count }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
      strings.chatMergeChooseDescription
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
      let cell = tableView.dequeueReusableCell(withIdentifier: "source", for: indexPath)
      let candidate = candidates[indexPath.row]
      var content = UIListContentConfiguration.subtitleCell()
      content.text = candidate.title
      content.secondaryText = Self.preview(candidate.text)
      content.secondaryTextProperties.color = .secondaryLabel
      content.secondaryTextProperties.numberOfLines = 3
      cell.contentConfiguration = content
      let isChosen = chosen.contains(candidate.id)
      cell.accessoryType = isChosen ? .checkmark : .none
      cell.accessibilityTraits = isChosen ? [.button, .selected] : .button
      return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
      tableView.deselectRow(at: indexPath, animated: true)
      let id = candidates[indexPath.row].id
      if chosen.remove(id) == nil { chosen.insert(id) }
      tableView.reloadRows(at: [indexPath], with: .none)
      updateDone()
    }

    /// One paragraph of at most 200 characters, as Flutter's row shows it.
    static func preview(_ text: String) -> String {
      let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      return flat.count <= 200 ? flat : "\(flat.prefix(200))…"
    }
  }
#endif
