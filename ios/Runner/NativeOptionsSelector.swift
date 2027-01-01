import UIKit

struct NativeSheetOption {
    let id: String
    let label: String
    let filterGroup: String?
    let subtitle: String?
    let sfSymbol: String?
    let enabled: Bool
    let destructive: Bool
    let ancestorHasMoreSiblings: [Bool]
    let showBranch: Bool
    let hasMoreSiblings: Bool
    /// The option's colours in light and in dark appearance, for a palette
    /// that previews itself as swatches; empty for any other option.
    let swatches: [UIColor]
    let darkSwatches: [UIColor]
    /// The play button at the row's end, by its accessibility label.
    let sampleLabel: String?

    /// The swatches for the appearance the sheet shows.
    var currentSwatches: [UIColor] {
        NativeSheetTheme.shared.isDark && !darkSwatches.isEmpty ? darkSwatches : swatches
    }

    init?(_ payload: [String: Any]) {
        guard
            let id = payload["id"] as? String,
            let label = payload["label"] as? String,
            !label.isEmpty
        else {
            return nil
        }

        self.id = id
        self.label = label
        filterGroup = payload["filterGroup"] as? String
        subtitle = payload["subtitle"] as? String
        sfSymbol = payload["sfSymbol"] as? String
        enabled = payload["enabled"] as? Bool ?? true
        destructive = payload["destructive"] as? Bool ?? false
        ancestorHasMoreSiblings = (payload["ancestorHasMoreSiblings"] as? [Bool]) ?? []
        showBranch = payload["showBranch"] as? Bool ?? false
        hasMoreSiblings = payload["hasMoreSiblings"] as? Bool ?? false
        swatches = Self.colors(payload["swatches"])
        darkSwatches = Self.colors(payload["darkSwatches"])
        sampleLabel = payload["sampleLabel"] as? String
    }

    private static func colors(_ raw: Any?) -> [UIColor] {
        guard let values = raw as? [NSNumber] else { return [] }
        return values.map { nativeSheetColor($0.int64Value) }
    }
}

extension NativeSheetOption {
    var showsHierarchyGuides: Bool {
        showBranch || !ancestorHasMoreSiblings.isEmpty
    }
}

struct NativeOptionsSelectorConfiguration {
    let title: String
    let subtitle: String?
    let selectedOptionId: String?
    let searchable: Bool
    let options: [NativeSheetOption]
    let filterAllLabel: String?

    init(
        title: String,
        subtitle: String?,
        selectedOptionId: String?,
        searchable: Bool,
        options: [NativeSheetOption],
        filterAllLabel: String? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.selectedOptionId = selectedOptionId
        self.searchable = searchable
        self.options = options
        self.filterAllLabel = filterAllLabel
    }

    init?(_ arguments: Any?) {
        guard let payload = arguments as? [String: Any] else {
            return nil
        }

        let parsedOptions = (payload["options"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetOption.init)
        guard !parsedOptions.isEmpty else {
            return nil
        }

        title = (payload["title"] as? String) ?? nativeLocalized("native.select", "Select")
        subtitle = payload["subtitle"] as? String
        selectedOptionId = payload["selectedOptionId"] as? String
        searchable = payload["searchable"] as? Bool ?? true
        options = parsedOptions
        filterAllLabel = payload["filterAllLabel"] as? String
    }
}

/// What the play buttons of the list show.
struct NativeOptionSamples {
    var playingOptionId: String?
    var enabled = false
    var stopLabel = ""
    var notice: String?
}

final class NativeOptionsSelectorTableViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let configuration: NativeOptionsSelectorConfiguration
    private let onSelect: (String) -> Void
    private let onClose: () -> Void
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let filterButton = UIButton(type: .system)
    private var selectedFilter: String?
    private var query = ""
    private let noticeCard = NativeSheetNoticeCard()
    private var samples = NativeOptionSamples()

    /// The row that opened the list, where its options play samples.
    var samplesItemId: String?
    /// A tap on an option's play button. The list stays, and nothing is chosen.
    var onSample: ((String) -> Void)?
    /// The list came on screen or is leaving it, by any way.
    var onSamplesShown: ((Bool) -> Void)?
    private var filteredOptions: [NativeSheetOption]

    init(
        configuration: NativeOptionsSelectorConfiguration,
        onSelect: @escaping (String) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.configuration = configuration
        self.onSelect = onSelect
        self.onClose = onClose
        filteredOptions = configuration.options
        super.init(nibName: nil, bundle: nil)
    }

    static func makeForTesting(
        _ payload: [String: Any], filterGroup: String?,
        onSelect: @escaping (String) -> Void = { _ in }
    ) -> UIViewController? {
        guard let configuration = NativeOptionsSelectorConfiguration(payload) else { return nil }
        let controller = NativeOptionsSelectorTableViewController(
            configuration: configuration, onSelect: onSelect, onClose: {}
        )
        controller.selectedFilter = filterGroup
        controller.loadViewIfNeeded()
        controller.applyFilters()
        return controller
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = configuration.title
        navigationItem.rightBarButtonItem = closeButton()
        view.backgroundColor = NativeSheetTheme.shared.background
        tableView.dataSource = self
        tableView.delegate = self
        tableView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        tableView.register(
            NativeSheetOptionTableViewCell.self,
            forCellReuseIdentifier: "optionCell"
        )
        NativeSheetSettingsStyle.apply(to: tableView)

        if configuration.filterAllLabel != nil {
            configureFilterButton()
        }
        if configuration.searchable {
            let searchController = UISearchController(searchResultsController: nil)
            searchController.searchResultsUpdater = self
            // UIKit's own word follows the phone's language, not the app's.
            searchController.searchBar.placeholder = nativeLocalized("native.search", "Search")
            searchController.obscuresBackgroundDuringPresentation = false
            navigationItem.searchController = searchController
            navigationItem.hidesSearchBarWhenScrolling = false
        }
        configureNoticeCard()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        onSamplesShown?(true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        onSamplesShown?(false)
    }

    /// Changes the rows on screen in place: a reload would move the list and
    /// take VoiceOver's place in it away.
    func updateSamples(_ next: NativeOptionSamples) {
        let notice = next.notice
        let isNew = notice != nil && notice != samples.notice
        samples = next
        for indexPath in tableView.indexPathsForVisibleRows ?? []
        where filteredOptions.indices.contains(indexPath.row) {
            guard let cell = tableView.cellForRow(at: indexPath) as? NativeSheetOptionTableViewCell
            else { continue }
            configureSample(of: cell, option: filteredOptions[indexPath.row])
        }
        noticeCard.show(notice)
        if isNew {
            UIAccessibility.post(notification: .announcement, argument: notice)
        }
    }

    private func configureSample(
        of cell: NativeSheetOptionTableViewCell, option: NativeSheetOption
    ) {
        let playing = samples.playingOptionId == option.id
        cell.configureSample(
            label: playing ? samples.stopLabel : option.sampleLabel,
            offered: option.sampleLabel != nil,
            playing: playing,
            enabled: samples.enabled,
            isSelected: option.id == configuration.selectedOptionId,
            onChoose: { [weak self] in self?.choose(option) ?? false },
            onTap: { [weak self] in
                NativeSheetHaptics.selection()
                self?.onSample?(option.id)
            }
        )
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateBottomInset()
    }

    /// Room for what lies over the list's lower edge, so its last row can be
    /// scrolled clear of it.
    private func updateBottomInset() {
        var inset: CGFloat = filterButton.superview == nil ? 0 : 52
        if !noticeCard.isHidden {
            let covered = tableView.frame.maxY - noticeCard.frame.minY + 8
            inset = max(inset, covered - tableView.safeAreaInsets.bottom)
        }
        guard abs(tableView.contentInset.bottom - inset) > 0.5 else { return }
        tableView.contentInset.bottom = inset
    }

    /// Over the list's lower edge, so it is seen wherever the list is.
    private func configureNoticeCard() {
        noticeCard.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(noticeCard)
        let bottom = filterButton.superview == nil
            ? view.keyboardLayoutGuide.topAnchor
            : filterButton.topAnchor
        NSLayoutConstraint.activate([
            noticeCard.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20
            ),
            noticeCard.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20
            ),
            noticeCard.bottomAnchor.constraint(equalTo: bottom, constant: -8),
        ])
    }

    func tableView(
        _ tableView: UITableView,
        titleForFooterInSection section: Int
    ) -> String? {
        configuration.subtitle
    }

    func tableView(
        _ tableView: UITableView,
        willDisplayFooterView view: UIView,
        forSection section: Int
    ) {
        NativeSheetSettingsStyle.applyHeaderFooterStyle(view)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        filteredOptions.count
    }

    func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let option = filteredOptions[indexPath.row]
        let cell = tableView.dequeueReusableCell(
            withIdentifier: "optionCell",
            for: indexPath
        ) as! NativeSheetOptionTableViewCell
        cell.configure(
            option: option,
            isSelected: option.id == configuration.selectedOptionId
        )
        cell.accessoryType = option.id == configuration.selectedOptionId ? .checkmark : .none
        configureSample(of: cell, option: option)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        choose(filteredOptions[indexPath.row])
    }

    @discardableResult
    private func choose(_ option: NativeSheetOption) -> Bool {
        guard option.enabled else { return false }
        NativeSheetHaptics.selection()
        onSelect(option.id)
        return true
    }

    private func configureFilterButton() {
        var style: UIButton.Configuration
        if #available(iOS 26.0, *) {
            style = .glass()
        } else {
            style = .tinted()
        }
        style.cornerStyle = .capsule
        style.image = UIImage(systemName: "chevron.down")
        style.imagePlacement = .trailing
        style.imagePadding = 6
        style.buttonSize = .small
        filterButton.configuration = style
        filterButton.showsMenuAsPrimaryAction = true
        filterButton.accessibilityIdentifier = "options-filter"
        filterButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(filterButton)
        let preferredBottom = filterButton.bottomAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8
        )
        preferredBottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            filterButton.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20
            ),
            filterButton.trailingAnchor.constraint(
                lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20
            ),
            filterButton.bottomAnchor.constraint(
                lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -8
            ),
            preferredBottom,
        ])
        updateFilterMenu()
    }

    private func updateFilterMenu() {
        guard let allLabel = configuration.filterAllLabel else { return }
        let groups = Set(configuration.options.compactMap(\.filterGroup))
            .filter { !$0.isEmpty }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        filterButton.configuration?.title = selectedFilter ?? allLabel
        filterButton.menu = UIMenu(children: ([nil] + groups.map(Optional.some)).map { group in
            UIAction(
                title: group ?? allLabel,
                state: group == selectedFilter ? .on : .off
            ) { [weak self] _ in
                guard let self else { return }
                NativeSheetHaptics.selection()
                self.selectedFilter = group
                self.updateFilterMenu()
                self.applyFilters()
            }
        })
    }

    /// Empty groups bypass language filtering; unknown groups survive only when selected.
    /// Text search still applies to every retained option.
    private func applyFilters() {
        filteredOptions = configuration.options.filter { option in
            let matchesGroup = selectedFilter == nil
                || option.filterGroup == ""
                || option.filterGroup == selectedFilter
                || (option.filterGroup == nil && option.id == configuration.selectedOptionId)
            let matchesQuery = query.isEmpty
                || option.label.lowercased().contains(query)
                || option.id.lowercased().contains(query)
                || (option.subtitle?.lowercased().contains(query) ?? false)
            return matchesGroup && matchesQuery
        }
        tableView.reloadData()
        tableView.showNoResults(!query.isEmpty && filteredOptions.isEmpty)
    }

    private func closeButton() -> UIBarButtonItem {
        systemCloseBarButton(
            action: UIAction { [weak self] _ in self?.onClose() }
        )
    }
}

extension NativeOptionsSelectorTableViewController: UISearchResultsUpdating {
    func updateSearchResults(for searchController: UISearchController) {
        query = searchController.searchBar.text?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        applyFilters()
    }
}

/// The text of a row that has a control beside it. As the row's own element it
/// chooses the row for Switch Control and Voice Control too, which send no tap.
private final class NativeOptionTextStack: UIStackView {
    var onActivate: (() -> Bool)?

    override func accessibilityActivate() -> Bool {
        onActivate?() ?? super.accessibilityActivate()
    }
}

/// A line of text over the list, for as long as it has something to say, with a button
/// where something can be done about it.
final class NativeSheetNoticeCard: UIView {
    private let label = UILabel()
    private let button = UIButton(type: .system)
    private lazy var row = UIStackView(arrangedSubviews: [label, button])
    private var onAction: (() -> Void)?
    private var isProblem = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isUserInteractionEnabled = false
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        // Apart from the rows it lies over, which can have its colour.
        layer.borderWidth = 1
        layer.shadowOpacity = 0.15
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 2)
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.accessibilityIdentifier = "options-notice"
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        button.isHidden = true
        button.addAction(UIAction { [weak self] _ in self?.onAction?() }, for: .primaryActionTriggered)
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
        for side in [button.heightAnchor, button.widthAnchor] {
            let atLeast = side.constraint(greaterThanOrEqualToConstant: 44)
            // Hidden, the row gives it no room.
            atLeast.priority = .required - 1
            atLeast.isActive = true
        }
        arrange()
        applyTheme()
    }

    /// Takes the theme's colours, again when it changes while the line stands here.
    func applyTheme() {
        let theme = NativeSheetTheme.shared
        backgroundColor = theme.elevatedSurface
        layer.borderColor = theme.border.cgColor
        label.textColor = isProblem ? theme.destructive : theme.foreground
        button.tintColor = theme.accent
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        arrange()
    }

    /// Large text has the button below it.
    private func arrange() {
        let isLarge = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        row.axis = isLarge ? .vertical : .horizontal
        row.alignment = isLarge ? .leading : .center
    }

    required init?(coder: NSCoder) {
        nil
    }

    func show(
        _ text: String?, isProblem: Bool = true,
        action: String? = nil, onAction: (() -> Void)? = nil
    ) {
        label.text = text
        button.setTitle(action, for: .normal)
        button.isHidden = action == nil
        self.onAction = onAction
        // With nothing to press, a touch goes to the row below it.
        isUserInteractionEnabled = action != nil
        self.isProblem = isProblem
        applyTheme()
        isHidden = text == nil
        superview?.setNeedsUpdateConstraints()
        superview?.setNeedsLayout()
    }
}

private final class NativeSheetOptionTableViewCell: UITableViewCell {

    override func layoutSubviews() {
        super.layoutSubviews()
        NativeSheetSettingsStyle.alignSeparator(of: self, toLeadingOf: textStack)
    }
    private let hierarchyGuideView = NativeFolderHierarchyGuideView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let textStack = NativeOptionTextStack()
    private var hierarchyWidthConstraint: NSLayoutConstraint?
    private var iconWidthConstraint: NSLayoutConstraint?
    private var textTrailingConstraint: NSLayoutConstraint?
    private let sampleButton = UIButton(type: .system)
    private var onSample: (() -> Void)?
    private var sampleRowHeight: NSLayoutConstraint?
    private static let sampleButtonSide: CGFloat = 44

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        configureViews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func configure(option: NativeSheetOption, isSelected: Bool) {
        let isDestructive = option.destructive
        let tintColor: UIColor = isDestructive ? NativeSheetTheme.shared.destructive : NativeSheetTheme.shared.secondaryForeground
        let textColor: UIColor = isDestructive ? NativeSheetTheme.shared.destructive : NativeSheetTheme.shared.foreground

        titleLabel.text = option.label
        titleLabel.textColor = textColor
        titleLabel.numberOfLines = 2

        subtitleLabel.text = option.subtitle
        subtitleLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        subtitleLabel.numberOfLines = 2
        subtitleLabel.isHidden = option.subtitle == nil || option.subtitle?.isEmpty == true

        // A palette's disc fills about as much of the column as a symbol.
        let swatch = nativePaletteSwatchImage(option.currentSwatches, discDiameter: 20)
        if let swatch {
            iconView.image = swatch
        } else if let sfSymbol = option.sfSymbol, !sfSymbol.isEmpty {
            iconView.image = UIImage(systemName: sfSymbol)
        } else {
            iconView.image = nil
        }
        // A swatch wider than the column takes its own width; a symbol keeps
        // the symbol column.
        iconWidthConstraint?.constant = swatch.map { max($0.size.width, NativeSheetSettingsStyle.iconSize) }
            ?? NativeSheetSettingsStyle.iconSize
        iconView.contentMode = swatch == nil ? .scaleAspectFit : .center
        iconView.tintColor = tintColor

        hierarchyGuideView.configure(
            ancestorHasMoreSiblings: option.ancestorHasMoreSiblings,
            showBranch: option.showBranch,
            hasMoreSiblings: option.hasMoreSiblings
        )
        let hierarchyWidth = option.showsHierarchyGuides
            ? NativeFolderHierarchyGuideView.requiredWidth(
                ancestorCount: option.ancestorHasMoreSiblings.count,
                showBranch: option.showBranch
            )
            : 0
        hierarchyWidthConstraint?.constant = hierarchyWidth
        hierarchyGuideView.isHidden = hierarchyWidth == 0

        accessoryType = isSelected ? .checkmark : .none
        selectionStyle = option.enabled ? .default : .none
        isUserInteractionEnabled = option.enabled
        contentView.alpha = option.enabled ? 1.0 : 0.55
        NativeSheetSettingsStyle.applyCellStyle(self)
    }

    /// The play button at the row's end. It and the row are two elements for
    /// VoiceOver, each with its own name.
    func configureSample(
        label: String?,
        offered: Bool,
        playing: Bool,
        enabled: Bool,
        isSelected: Bool,
        onChoose: @escaping () -> Bool,
        onTap: @escaping () -> Void
    ) {
        onSample = onTap
        textStack.onActivate = offered ? onChoose : nil
        sampleRowHeight?.isActive = offered
        sampleButton.isHidden = !offered
        sampleButton.isEnabled = enabled
        sampleButton.accessibilityLabel = label
        sampleButton.configuration?.image = UIImage(
            systemName: playing ? "stop.fill" : "play.fill"
        )
        textTrailingConstraint?.constant = offered ? -Self.sampleButtonSide : 0
        textStack.isAccessibilityElement = offered
        textStack.accessibilityLabel = [titleLabel.text, subtitleLabel.text]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        textStack.accessibilityTraits = isSelected ? [.button, .selected] : .button
        accessibilityElements = offered ? [textStack, sampleButton] : nil
    }

    private func configureViews() {
        backgroundColor = NativeSheetTheme.shared.surface

        hierarchyGuideView.translatesAutoresizingMaskIntoConstraints = false
        iconView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        textStack.translatesAutoresizingMaskIntoConstraints = false

        iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
            pointSize: NativeSheetSettingsStyle.iconSize,
            weight: .regular
        )
        iconView.contentMode = .scaleAspectFit
        titleLabel.font = .preferredFont(forTextStyle: .body)
        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        titleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.adjustsFontForContentSizeCategory = true

        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.alignment = .fill
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)

        contentView.addSubview(hierarchyGuideView)
        contentView.addSubview(iconView)
        contentView.addSubview(textStack)

        sampleButton.configuration = .plain()
        sampleButton.configuration?.baseForegroundColor = NativeSheetTheme.shared.icon
        sampleButton.isHidden = true
        sampleButton.accessibilityIdentifier = "option-sample"
        sampleButton.translatesAutoresizingMaskIntoConstraints = false
        sampleButton.addAction(UIAction { [weak self] _ in self?.onSample?() }, for: .touchUpInside)
        contentView.addSubview(sampleButton)

        hierarchyWidthConstraint = hierarchyGuideView.widthAnchor.constraint(equalToConstant: 0)
        hierarchyWidthConstraint?.isActive = true
        iconWidthConstraint = iconView.widthAnchor.constraint(
            equalToConstant: NativeSheetSettingsStyle.iconSize
        )
        iconWidthConstraint?.isActive = true

        textTrailingConstraint = textStack.trailingAnchor.constraint(
            equalTo: contentView.layoutMarginsGuide.trailingAnchor
        )
        textTrailingConstraint?.isActive = true
        // As high as a one-line value row, so the button lies inside its row.
        // Not required: the table sets a height of its own while it measures.
        sampleRowHeight = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 52)
        sampleRowHeight?.priority = .defaultHigh

        NSLayoutConstraint.activate([
            sampleButton.trailingAnchor.constraint(
                equalTo: contentView.layoutMarginsGuide.trailingAnchor
            ),
            sampleButton.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            sampleButton.widthAnchor.constraint(equalToConstant: Self.sampleButtonSide),
            sampleButton.heightAnchor.constraint(equalToConstant: Self.sampleButtonSide),

            hierarchyGuideView.leadingAnchor.constraint(
                equalTo: contentView.layoutMarginsGuide.leadingAnchor
            ),
            hierarchyGuideView.topAnchor.constraint(equalTo: contentView.topAnchor),
            hierarchyGuideView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            iconView.leadingAnchor.constraint(equalTo: hierarchyGuideView.trailingAnchor),
            iconView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            iconView.heightAnchor.constraint(equalToConstant: NativeSheetSettingsStyle.iconSize),

            textStack.leadingAnchor.constraint(
                equalTo: iconView.trailingAnchor,
                constant: NativeSheetSettingsStyle.iconSpacing
            ),
            textStack.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor),
            textStack.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor),
        ])
    }
}

private final class NativeFolderHierarchyGuideView: UIView {
    private var ancestorHasMoreSiblings: [Bool] = []
    private var showBranch = false
    private var hasMoreSiblings = false

    static let segmentWidth: CGFloat = 15

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        nil
    }

    static func requiredWidth(ancestorCount: Int, showBranch: Bool) -> CGFloat {
        CGFloat(ancestorCount + (showBranch ? 1 : 0)) * segmentWidth
    }

    func configure(
        ancestorHasMoreSiblings: [Bool],
        showBranch: Bool,
        hasMoreSiblings: Bool
    ) {
        self.ancestorHasMoreSiblings = ancestorHasMoreSiblings
        self.showBranch = showBranch
        self.hasMoreSiblings = hasMoreSiblings
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard showBranch || ancestorHasMoreSiblings.contains(true) else { return }
        guard let context = UIGraphicsGetCurrentContext() else { return }

        context.setStrokeColor(
            NativeSheetTheme.shared.secondaryForeground.withAlphaComponent(0.28).cgColor
        )
        context.setLineWidth(1.25)
        context.setLineCap(.square)
        context.setLineJoin(.miter)

        let centerY = rect.height / 2
        let seg = Self.segmentWidth

        for (index, hasMore) in ancestorHasMoreSiblings.enumerated() {
            guard index > 0, hasMore else { continue }
            let x = (CGFloat(index) * seg) + (seg / 2)
            context.move(to: CGPoint(x: x, y: 0))
            context.addLine(to: CGPoint(x: x, y: rect.height))
            context.strokePath()
        }

        guard showBranch else { return }
        let branchX = (CGFloat(ancestorHasMoreSiblings.count) * seg) + (seg / 2)

        context.move(to: CGPoint(x: branchX, y: 0))
        context.addLine(to: CGPoint(x: branchX, y: centerY))
        context.addLine(to: CGPoint(x: rect.maxX, y: centerY))
        context.strokePath()

        if hasMoreSiblings {
            context.move(to: CGPoint(x: branchX, y: centerY))
            context.addLine(to: CGPoint(x: branchX, y: rect.height))
            context.strokePath()
        }
    }
}
