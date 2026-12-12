import ConduitProtocol
import ConduitStrings
import Foundation

/// Compare Models' setup, as Flutter's `ComparisonSetupSheet` has it: two
/// slots, each any of the server's own models the picker lists, the first
/// starting on the chat's model and the second empty. Nothing is kept
/// between uses. One model may fill both slots: its answers are told apart
/// by their place.
public struct ComparisonSetup: Equatable, Sendable {
  /// The attach panel's row (`ComposerOverflowActionIds.compareModels`).
  public static let panelAction = "compareModels"

  public let candidates: [ModelSummary]
  /// Every model the list named, for a refusal to name them by.
  public let listed: [ModelSummary]
  public private(set) var slots: [String?]

  public init(_ list: ModelList) {
    // The picker's own models in its order: its layout leaves out the ones
    // the server hides.
    let laid = list.featuredIds + list.moreSections.flatMap(\.ids)
    let byId = Dictionary(list.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var seen = Set<String>()
    let candidates = (laid.isEmpty ? list.models.map(\.id) : laid).compactMap { id -> ModelSummary? in
      guard seen.insert(id).inserted, let model = byId[id], Self.comparable(model) else { return nil }
      return model
    }
    self.candidates = candidates
    listed = list.models
    slots = [list.selectedId.flatMap { id in candidates.contains { $0.id == id } ? id : nil }, nil]
  }

  /// The server's own models, as Flutter's `comparisonCandidateModels`
  /// has them: not a coding agent, not Hermes' entry, whose id prefix (the
  /// core's `kHermesModelIdPrefix`) the core strips from a server's list,
  /// and not a Direct connection's (Apple's are). The list does not say
  /// which models the core minted, so a Direct model is one with both
  /// marks the core mints it with, its `direct:` id (`kDirectModelIdPrefix`)
  /// and a connection named: a server's model that copies both is left out
  /// too.
  static func comparable(_ model: ModelSummary) -> Bool {
    let direct = model.connection != nil && model.id.hasPrefix("direct:")
    return !direct && model.agent == nil && !model.id.hasPrefix("hermes:agent:")
  }

  public mutating func pick(_ id: String, slot: Int) {
    guard slots.indices.contains(slot), candidates.contains(where: { $0.id == id }) else { return }
    slots[slot] = id
  }

  /// The models to compare, in slot order, once every slot holds one.
  public var models: [String]? {
    slots.contains(nil) ? nil : slots.compactMap { $0 }
  }

  public func name(_ id: String?) -> String? {
    candidates.first { $0.id == id }?.name
  }
}

/// Why the core refused a comparison, in the phone's words
/// (`comparisonAdmissionMessage`), its models named as the picker names
/// them.
public enum ComparisonRefusal {
  /// The refused `models` as the comparison `sent` them: the host joins
  /// them with commas, which an id may hold, and every model a refusal
  /// names is one that was sent.
  public static func ids(_ models: [String], sent: [String]) -> [String] {
    let known = sent.map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
      .sorted { $0.count > $1.count }
    var ids: [String] = []
    var at = 0
    while at < models.count {
      let match = known.first { $0.count > 1 && Array(models[at...].prefix($0.count)) == $0 }
      ids.append(match?.joined(separator: ",") ?? models[at])
      at += match?.count ?? 1
    }
    return ids
  }

  /// The core's `ComparisonAdmissionFailure`s, as the host sends them.
  static let reasons: Set<String> = [
    "unavailable", "wrongModelCount", "modelUnavailable", "visionUnsupported", "terminalConflict",
    "interpreterUnsupported", "settingsConflict",
  ]

  public static func words(
    _ reason: String, models ids: [String], source: String?, listed: [ModelSummary], strings: ConduitStrings
  ) -> String {
    var names: [String] = []
    for id in ids {
      let name = listed.first { $0.id == id }?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let shown = name.isEmpty ? id : name
      if !names.contains(shown) { names.append(shown) }
    }
    if names.isEmpty { names = [strings.chatComparisonUnnamedModel] }
    let listed =
      names.count == 1
      ? names[0] : strings.chatCompareModelPair(first: names.dropLast().joined(separator: ", "), second: names.last!)
    let count = names.count
    switch reason {
    case "modelUnavailable": return strings.chatCompareErrorModelUnavailable(models: listed, count: count)
    case "visionUnsupported": return strings.chatCompareErrorVision(models: listed, count: count)
    case "terminalConflict": return strings.chatCompareErrorTerminal(models: listed, count: count)
    case "interpreterUnsupported": return strings.chatCompareErrorInterpreter(models: listed, count: count)
    case "settingsConflict":
      return source == "chatOverride"
        ? strings.chatCompareErrorEffortOverride(models: listed, count: count) : strings.chatCompareErrorEffortPicker
    default: return strings.chatCompareErrorUnavailable
    }
  }
}

/// Starting a comparison from the page: the models for the chat it shows,
/// asked once at a time, and a Compare that goes once, only while the page
/// shows the chat and account the sheet opened over.
@MainActor
public final class ChatCompareStart {
  public struct Opened: Equatable, Sendable {
    var conversation: Int
    var accounts: Int
    var number: Int
  }

  public enum Outcome: Equatable, Sendable {
    case ready(ComparisonSetup, Opened)
    case failed
    /// One already loads, or the page shows another chat or account by the
    /// reply.
    case ignored
  }

  private let client: ScreenHostClient
  /// The page's conversation (`TranscriptModel.conversation`).
  private let current: () -> Int
  private var accounts = 0
  private var watching: AnyObject?
  private var loading = false
  private var opened = 0
  /// The sheet whose Compare may still go.
  private var open: Int?
  /// The models the last Compare was set up from, which its refusal names.
  public private(set) var listed: [ModelSummary] = []
  /// The sheet up was opened for an account no longer in use: the page
  /// closes it. A new chat keeps its nil id across the change, so the
  /// page's own watch of its chat does not.
  public var onOwnerGone: (() -> Void)?

  public init(client: ScreenHostClient, current: @escaping () -> Int) {
    self.client = client
    self.current = current
    watching = client.watch { [weak self] event in
      guard let self, case .event(_, .success(.accountsChanged)) = event else { return }
      accounts += 1
      if open != nil {
        open = nil
        onOwnerGone?()
      }
    }
  }

  private func owns(_ sheet: Opened) -> Bool {
    current() == sheet.conversation && accounts == sheet.accounts
  }

  /// The setup for the chat `chatId` (nil: a new one), from its own
  /// `models.list`.
  public func open(chatId: String?) async -> Outcome {
    guard !loading else { return .ignored }
    loading = true
    defer { loading = false }
    opened += 1
    let sheet = Opened(conversation: current(), accounts: accounts, number: opened)
    open = nil
    do {
      let list = try await client.call(Methods.ModelsList.self, ModelListQuery(chatId: chatId))
      guard owns(sheet) else { return .ignored }
      open = sheet.number
      return .ready(ComparisonSetup(list), sheet)
    } catch {
      return owns(sheet) && (error as? RpcError)?.code != .sessionExpired ? .failed : .ignored
    }
  }

  /// The sheet's Compare: true once, while the page still shows what it
  /// opened over.
  public func take(_ sheet: Opened, _ setup: ComparisonSetup) -> Bool {
    guard open == sheet.number, owns(sheet) else { return false }
    open = nil
    listed = setup.listed
    return true
  }
}

#if os(iOS)
  import UIKit

  extension ChatPageContentController {
    /// The attach panel's Compare Models: the models for the chat shown,
    /// then the setup sheet, whose Compare sends the field's text to both.
    func startCompare() {
      guard let start = compareStart, let model else { return }
      guard !ComposerRules.trimmed(composer.text).isEmpty else { return say(strings.chatCompareNeedsMessage) }
      let conversation = model.conversation
      Task { [weak self] in
        let outcome = await start.open(chatId: model.chatId)
        guard let self else { return }
        switch outcome {
        case .ignored: return
        case .failed: say(strings.failedToLoadModels, conversation: conversation)
        case .ready(let setup, let sheet):
          let setupSheet = ChatCompareSetupSheet(setup: setup, strings: strings) { [weak self] setup in
            guard let self, let models = setup.models else { return }
            let words = ComposerRules.trimmed(composer.text)
            guard !words.isEmpty, start.take(sheet, setup) else { return }
            send(words, typed: composer.text, compare: models)
          }
          start.onOwnerGone = { [weak setupSheet] in setupSheet?.dismiss(animated: true) }
          composer.endEditing()
          dress(setupSheet)
          sheets.compare = setupSheet
          chatOpened.add(setupSheet)
          presentOnTop(setupSheet)
        }
      }
    }

    /// A comparison the core refused, said while its chat shows.
    func compareRefused(_ reason: NotSent, sent: [String], _ conversation: Int) {
      guard case .comparison(let why, let models, let source) = reason else { return }
      let ids = ComparisonRefusal.ids(models, sent: sent)
      let listed = compareStart?.listed ?? []
      say(
        ComparisonRefusal.words(why, models: ids, source: source, listed: listed, strings: strings),
        conversation: conversation)
    }
  }

  /// Compare Models' setup: a slot per model, each a menu of the server's
  /// own models, and Compare once both hold one. It closes with the page's
  /// chat (`chatOpened`).
  final class ChatCompareSetupSheet: UINavigationController {
    init(setup: ComparisonSetup, strings: ConduitStrings, compare: @escaping (ComparisonSetup) -> Void) {
      super.init(rootViewController: CompareSlotsList(setup: setup, strings: strings, compare: compare))
      sheetPresentationController?.detents = [.medium(), .large()]
      sheetPresentationController?.prefersGrabberVisible = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
  }

  private final class CompareSlotsList: UITableViewController {
    private var setup: ComparisonSetup
    private let strings: ConduitStrings
    private let compare: (ComparisonSetup) -> Void

    init(setup: ComparisonSetup, strings: ConduitStrings, compare: @escaping (ComparisonSetup) -> Void) {
      self.setup = setup
      self.strings = strings
      self.compare = compare
      super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      title = strings.chatCompareModelsAction
      tableView.register(SlotCell.self, forCellReuseIdentifier: "slot")
      navigationItem.leftBarButtonItem = UIBarButtonItem(
        systemItem: .cancel, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
      let start = UIBarButtonItem(
        title: strings.chatCompareStart,
        primaryAction: UIAction { [weak self] _ in
          guard let self, self.setup.models != nil else { return }
          // Once: a second tap while the sheet goes finds it off.
          self.navigationItem.rightBarButtonItem?.isEnabled = false
          self.dismiss(animated: true)
          self.compare(self.setup)
        })
      start.style = .done
      navigationItem.rightBarButtonItem = start
      start.isEnabled = setup.models != nil
      // A slot's fonts are taken as it is drawn: a new text size draws again.
      NotificationCenter.default.addObserver(
        self, selector: #selector(textSizeChanged), name: UIContentSizeCategory.didChangeNotification, object: nil)
    }

    @objc private func textSizeChanged() { tableView.reloadData() }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { setup.slots.count }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
      strings.chatCompareModelsDescription
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
      let cell = tableView.dequeueReusableCell(withIdentifier: "slot", for: indexPath) as! SlotCell
      let slot = indexPath.row
      let chosen = setup.slots[slot]
      let menu = UIMenu(
        children: setup.candidates.map { model in
          UIAction(title: model.name, state: model.id == chosen ? .on : .off) { [weak self] _ in
            self?.picked(model.id, slot: slot)
          }
        })
      cell.show(
        title: slot == 0 ? strings.chatCompareFirstModel : strings.chatCompareSecondModel,
        value: setup.name(chosen) ?? strings.chatCompareChooseModel, chosen: chosen != nil, menu: menu)
      return cell
    }

    private func picked(_ id: String, slot: Int) {
      setup.pick(id, slot: slot)
      tableView.reloadRows(at: [IndexPath(row: slot, section: 0)], with: .none)
      navigationItem.rightBarButtonItem?.isEnabled = setup.models != nil
    }
  }

  /// A slot: the whole row is a button whose menu picks its model. The
  /// button is the row's one element, so VoiceOver reads the slot and its
  /// model and opens the menu.
  private final class SlotCell: UITableViewCell {
    private let button = UIButton(configuration: .plain())

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
      super.init(style: style, reuseIdentifier: reuseIdentifier)
      selectionStyle = .none
      isAccessibilityElement = false
      button.showsMenuAsPrimaryAction = true
      button.contentHorizontalAlignment = .fill
      button.translatesAutoresizingMaskIntoConstraints = false
      contentView.addSubview(button)
      NSLayoutConstraint.activate([
        button.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
        button.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        button.topAnchor.constraint(equalTo: contentView.topAnchor),
        button.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(title: String, value: String, chosen: Bool, menu: UIMenu) {
      var configuration = UIButton.Configuration.plain()
      configuration.title = title
      configuration.subtitle = value
      configuration.titleAlignment = .leading
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 11, leading: 0, bottom: 11, trailing: 0)
      configuration.titleLineBreakMode = .byWordWrapping
      configuration.subtitleLineBreakMode = .byTruncatingTail
      configuration.baseForegroundColor = .secondaryLabel
      configuration.image = UIImage(systemName: "chevron.up.chevron.down")
      configuration.imagePlacement = .trailing
      configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = UIFont.preferredFont(forTextStyle: .footnote)
        attributes.foregroundColor = UIColor.secondaryLabel
        return attributes
      }
      configuration.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
        var attributes = $0
        attributes.font = UIFont.preferredFont(forTextStyle: .body)
        attributes.foregroundColor = chosen ? UIColor.label : UIColor.secondaryLabel
        return attributes
      }
      button.configuration = configuration
      button.menu = menu
      button.accessibilityLabel = title
      button.accessibilityValue = value
    }
  }
#endif
