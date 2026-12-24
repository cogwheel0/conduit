import CryptoKit
import Flutter
import ImageIO
import PhotosUI
import SafariServices
import StoreKit
import UIKit
import UniformTypeIdentifiers
import WebKit

func loadFlutterAssetImage(_ asset: String, bundle: Bundle = .main) -> UIImage? {
    let assetKey = FlutterDartProject.lookupKey(forAsset: asset)
    guard let assetPath = bundle.path(forResource: assetKey, ofType: nil) else {
        return nil
    }
    return UIImage(contentsOfFile: assetPath)
}

func nativeDownsampleImageFile(
    at url: URL,
    maxPixelSize: Int
) -> UIImage? {
    guard maxPixelSize > 0,
          let source = CGImageSourceCreateWithURL(
              url as CFURL,
              [kCGImageSourceShouldCache: false] as CFDictionary
          ) else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(
        source,
        0,
        options as CFDictionary
    ) else { return nil }
    return UIImage(cgImage: image)
}

func nativeAvatarImage(_ image: UIImage, isTemplate: Bool) -> UIImage {
    isTemplate ? image.withRenderingMode(.alwaysTemplate) : image
}

func applyNativeAvatarImage(
    _ image: UIImage,
    isTemplate: Bool,
    to imageView: UIImageView,
    initialsLabel: UILabel
) {
    imageView.image = nativeAvatarImage(image, isTemplate: isTemplate)
    imageView.tintColor = isTemplate ? NativeSheetTheme.shared.foreground : nil
    imageView.contentMode = isTemplate ? .scaleAspectFit : .scaleAspectFill
    imageView.isHidden = false
    initialsLabel.isHidden = true
}

private struct NativeSheetProfile {
    let displayName: String
    let email: String
    let initials: String
    let avatarUrl: String?
    let avatarData: Data?
    let avatarIsTemplate: Bool
    let avatarHeaders: [String: String]
    let bio: String
    let gender: String
    let dateOfBirth: String?
    let savedProfileImageUrl: String?
}

private extension NativeSheetProfile {
    init(payload profilePayload: [String: Any]) {
        self.init(
            displayName: (profilePayload["displayName"] as? String)
                ?? nativeLocalized("native.user", "User"),
            email: (profilePayload["email"] as? String)
                ?? nativeLocalized("native.noEmail", "No email"),
            initials: (profilePayload["initials"] as? String) ?? "U",
            avatarUrl: profilePayload["avatarUrl"] as? String,
            avatarData: (profilePayload["avatarBytes"] as? FlutterStandardTypedData)?.data,
            avatarIsTemplate: (profilePayload["avatarIsTemplate"] as? Bool) ?? false,
            avatarHeaders: (profilePayload["avatarHeaders"] as? [String: String]) ?? [:],
            bio: (profilePayload["bio"] as? String) ?? "",
            gender: (profilePayload["gender"] as? String) ?? "",
            dateOfBirth: profilePayload["dateOfBirth"] as? String,
            savedProfileImageUrl: profilePayload["profileImageUrl"] as? String
        )
    }
}

private struct NativeEditProfileSheetCopy {
    let title: String
    let saveLabel: String
    let cancelLabel: String
    let okLabel: String
    let footerText: String
    let nameLabel: String
    let nameRequiredMessage: String
    let customGenderRequiredMessage: String
    let bioLabel: String
    let bioHint: String
    let genderLabel: String
    let genderPreferNotToSay: String
    let genderMale: String
    let genderFemale: String
    let genderCustom: String
    let customGenderLabel: String
    let customGenderHint: String
    let birthDateLabel: String
    let selectBirthDateLabel: String
    let clearLabel: String
    let uploadFromDeviceLabel: String
    let useInitialsLabel: String
    let removeAvatarLabel: String
    let currentAvatarLabel: String

    init(_ payload: [String: Any]?) {
        let p = payload ?? [:]
        title = (p["title"] as? String) ?? nativeLocalized("native.editProfile", "Edit profile")
        saveLabel = (p["saveLabel"] as? String) ?? nativeLocalized("native.saveProfile", "Save profile")
        cancelLabel = (p["cancelLabel"] as? String) ?? nativeLocalized("native.cancel", "Cancel")
        okLabel = (p["okLabel"] as? String) ?? nativeLocalized("native.ok", "OK")
        footerText = (p["footerText"] as? String) ?? ""
        nameLabel = (p["nameLabel"] as? String) ?? nativeLocalized("native.name", "Name")
        nameRequiredMessage = (p["nameRequiredMessage"] as? String) ?? ""
        customGenderRequiredMessage = (p["customGenderRequiredMessage"] as? String) ?? ""
        bioLabel = (p["bioLabel"] as? String) ?? nativeLocalized("native.bio", "Bio")
        bioHint = (p["bioHint"] as? String) ?? ""
        genderLabel = (p["genderLabel"] as? String) ?? nativeLocalized("native.gender", "Gender")
        genderPreferNotToSay = (p["genderPreferNotToSay"] as? String) ?? nativeLocalized("native.genderPreferNotToSay", "Prefer not to say")
        genderMale = (p["genderMale"] as? String) ?? nativeLocalized("native.genderMale", "Male")
        genderFemale = (p["genderFemale"] as? String) ?? nativeLocalized("native.genderFemale", "Female")
        genderCustom = (p["genderCustom"] as? String) ?? nativeLocalized("native.genderCustom", "Custom")
        customGenderLabel = (p["customGenderLabel"] as? String) ?? nativeLocalized("native.customGender", "Custom gender")
        customGenderHint = (p["customGenderHint"] as? String) ?? ""
        birthDateLabel = (p["birthDateLabel"] as? String) ?? nativeLocalized("native.dateOfBirth", "Date of birth")
        selectBirthDateLabel = (p["selectBirthDateLabel"] as? String) ?? nativeLocalized("native.selectDate", "Select a date")
        clearLabel = (p["clearLabel"] as? String) ?? nativeLocalized("native.clear", "Clear")
        uploadFromDeviceLabel = (p["uploadFromDeviceLabel"] as? String) ?? nativeLocalized("native.upload", "Upload")
        useInitialsLabel = (p["useInitialsLabel"] as? String) ?? nativeLocalized("native.initials", "Initials")
        removeAvatarLabel = (p["removeAvatarLabel"] as? String) ?? nativeLocalized("native.remove", "Remove")
        currentAvatarLabel = (p["currentAvatarLabel"] as? String) ?? nativeLocalized("native.avatar", "Avatar")
    }
}

private struct NativeSheetOption {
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
    }

    private static func colors(_ raw: Any?) -> [UIColor] {
        guard let values = raw as? [NSNumber] else { return [] }
        return values.map { nativeSheetColor($0.int64Value) }
    }
}

private struct NativeSheetItem {
    let id: String
    let title: String
    let subtitle: String?
    let sfSymbol: String
    let iconAsset: String?
    let iconSize: Double?
    let showsDisclosure: Bool?
    let destructive: Bool
    let dismissOnSelect: Bool
    let actionId: String?
    let actionValue: Any?
    let url: URL?
    let kind: String
    let value: Any?
    let placeholder: String?
    let options: [NativeSheetOption]
    let filterAllLabel: String?
    /// Asked before the row acts; its title is the answer that goes ahead.
    let confirmMessage: String?
    let sourceIndex: Int?
    let sourceUrl: String?
    let sourceType: String?
    let snippet: String?
    let faviconUrl: String?
    let queries: [String]
    let links: [NativeSheetLink]
    let pending: Bool
    let sliderMin: Double?
    let sliderMax: Double?
    let sliderDivisions: Int?
    /// A round picture in place of the symbol: these bytes, else the initials
    /// of `avatarName`.
    let avatarName: String?
    let avatarData: Data?
    /// Marks the row in use with a check.
    let checked: Bool
    /// Draws the row in the accent color, as an action.
    let accent: Bool
    /// Draws the row as the sheet's profile summary.
    let usesProfileAvatar: Bool
    /// Shown dimmed, taking no taps.
    let disabled: Bool
    /// The keyboard a text row brings up: url, email, number, decimal;
    /// nil = default.
    let keyboard: String?
    /// A secure row's password role: current, newPassword, or nil for any
    /// other secret.
    let passwordRole: String?
    /// What else the row can do: a long press lists them, and a swipe offers
    /// them where the page is not reordering. Each is sent as its own id.
    let rowActions: [NativeSheetRowAction]
    /// The colour the row's symbol is drawn in, in place of the page's tint.
    let symbolColor: UIColor?

    init?(_ payload: [String: Any]) {
        guard
            let id = payload["id"] as? String,
            !id.isEmpty,
            let title = payload["title"] as? String,
            !title.isEmpty
        else {
            return nil
        }

        self.id = id
        self.title = title
        subtitle = payload["subtitle"] as? String
        sfSymbol = (payload["sfSymbol"] as? String) ?? "circle"
        iconAsset = payload["iconAsset"] as? String
        iconSize = NativeSheetItem.optionalDouble(payload["iconSize"])
        showsDisclosure = payload["showsDisclosure"] as? Bool
        destructive = payload["destructive"] as? Bool ?? false
        dismissOnSelect = payload["dismissOnSelect"] as? Bool ?? false
        actionId = payload["actionId"] as? String
        actionValue = payload["actionValue"]
        if let urlString = payload["url"] as? String {
            url = URL(string: urlString)
        } else {
            url = nil
        }
        kind = (payload["kind"] as? String) ?? "navigation"
        value = payload["value"]
        placeholder = payload["placeholder"] as? String
        options = (payload["options"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetOption.init)
        filterAllLabel = payload["filterAllLabel"] as? String
        confirmMessage = payload["confirmMessage"] as? String
        sourceIndex = NativeSheetItem.optionalInt(payload["sourceIndex"])
        sourceUrl = payload["sourceUrl"] as? String
        sourceType = payload["sourceType"] as? String
        snippet = payload["snippet"] as? String
        faviconUrl = payload["faviconUrl"] as? String
        queries = (payload["queries"] as? [Any] ?? []).compactMap { value in
            guard let raw = value as? String else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        links = (payload["links"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetLink.init)
        pending = payload["pending"] as? Bool ?? false
        sliderMin = NativeSheetItem.optionalDouble(payload["min"])
        sliderMax = NativeSheetItem.optionalDouble(payload["max"])
        if let n = payload["divisions"] as? NSNumber {
            sliderDivisions = n.intValue
        } else {
            sliderDivisions = nil
        }
        avatarName = payload["avatarName"] as? String
        avatarData = (payload["avatarBytes"] as? FlutterStandardTypedData)?.data
            ?? payload["avatarBytes"] as? Data
        checked = payload["checked"] as? Bool ?? false
        accent = payload["accent"] as? Bool ?? false
        usesProfileAvatar = payload["usesProfileAvatar"] as? Bool ?? false
        disabled = payload["disabled"] as? Bool ?? false
        keyboard = payload["keyboard"] as? String
        passwordRole = payload["passwordRole"] as? String
        rowActions = (payload["rowActions"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetRowAction.init)
        symbolColor = (payload["symbolColor"] as? NSNumber)
            .map { nativeSheetColor($0.int64Value) }
    }

    private static func optionalDouble(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber:
            return n.doubleValue
        case let d as Double:
            return d
        case let i as Int:
            return Double(i)
        default:
            return nil
        }
    }

    private static func optionalInt(_ value: Any?) -> Int? {
        switch value {
        case let n as NSNumber:
            return n.intValue
        case let i as Int:
            return i
        default:
            return nil
        }
    }
}

/// One more thing a row can do, sent as its own control id.
private struct NativeSheetRowAction {
    let id: String
    let label: String
    let sfSymbol: String?
    let destructive: Bool
    /// Asked before it acts; the label confirms.
    let confirmMessage: String?
    /// The page it opens, as a row leading to that page does.
    let detailId: String?

    init?(_ payload: [String: Any]) {
        guard let id = payload["id"] as? String, !id.isEmpty,
              let label = payload["label"] as? String, !label.isEmpty
        else { return nil }
        self.id = id
        self.label = label
        sfSymbol = payload["sfSymbol"] as? String
        destructive = payload["destructive"] as? Bool ?? false
        confirmMessage = payload["confirmMessage"] as? String
        detailId = (payload["detailId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The action as a row of its own, for the sheet to act on as it acts on
    /// a tapped row: asking first when it has a question, then sending it,
    /// or pushing the page it names.
    var asItem: NativeSheetItem? {
        if let detailId {
            // Its question, when it has one, is asked before the page opens.
            var page: [String: Any] = [
                "id": detailId,
                "title": label,
                "destructive": destructive,
            ]
            page["confirmMessage"] = confirmMessage
            return NativeSheetItem(page)
        }
        var payload: [String: Any] = [
            "id": id,
            "title": label,
            "destructive": destructive,
            "showsDisclosure": false,
        ]
        payload["confirmMessage"] = confirmMessage
        return NativeSheetItem(payload)
    }
}

private extension NativeSheetItem {
    var sliderNumericValue: Double {
        switch value {
        case let n as NSNumber:
            return n.doubleValue
        case let d as Double:
            return d
        case let i as Int:
            return Double(i)
        default:
            return sliderMin ?? 0
        }
    }

    var selectedOptionId: String? {
        value as? String
    }

    var selectedOptionLabel: String? {
        selectedOption?.label
    }

    var selectedOption: NativeSheetOption? {
        guard let selectedOptionId else { return nil }
        return options.first(where: { $0.id == selectedOptionId })
    }

    var sourceDisplayUrl: String? {
        if let sourceUrl, !sourceUrl.isEmpty {
            return sourceUrl
        }
        return url?.absoluteString
    }

    var sourceDisplayType: String? {
        guard let sourceType, !sourceType.isEmpty else { return nil }
        return sourceType
    }

    var sourceDisplaySnippet: String? {
        if let snippet, !snippet.isEmpty {
            return snippet
        }
        return subtitle
    }
}

private struct NativeSheetLink {
    let title: String?
    let rawUrl: String
    let url: URL?
    let faviconUrl: String?

    init?(_ payload: [String: Any]) {
        guard
            let rawUrl = payload["url"] as? String,
            !rawUrl.isEmpty
        else {
            return nil
        }

        self.rawUrl = rawUrl
        url = URL(string: rawUrl)
        title = payload["title"] as? String
        faviconUrl = payload["faviconUrl"] as? String
    }
}

private enum NativeSheetURLFormatting {
    static func extractDomain(from rawUrl: String?) -> String? {
        guard let rawUrl,
              let url = URL(string: rawUrl),
              var host = url.host,
              !host.isEmpty
        else {
            return nil
        }

        if host.hasPrefix("www.") {
            host.removeFirst(4)
        }
        return host
    }

    static func googleFaviconUrl(rawUrl: String?, size: Int) -> String? {
        guard let domain = extractDomain(from: rawUrl) else { return nil }
        return "https://www.google.com/s2/favicons?sz=\(size)&domain=\(domain)"
    }

    static func displayLabel(for rawUrl: String) -> String {
        extractDomain(from: rawUrl) ?? rawUrl
    }
}

private extension NativeSheetOption {
    var showsHierarchyGuides: Bool {
        showBranch || !ancestorHasMoreSiblings.isEmpty
    }
}

private struct NativeModelSelectorOption {
    let id: String
    let name: String
    let subtitle: String?
    let sfSymbol: String?
    let avatarUrl: String?
    let avatarData: Data?
    let avatarHeaders: [String: String]
    let tags: [String]

    init?(_ payload: [String: Any]) {
        guard
            let id = payload["id"] as? String,
            !id.isEmpty,
            let name = payload["name"] as? String,
            !name.isEmpty
        else {
            return nil
        }

        self.id = id
        self.name = name
        subtitle = payload["subtitle"] as? String
        sfSymbol = payload["sfSymbol"] as? String
        avatarUrl = payload["avatarUrl"] as? String
        avatarData = (payload["avatarBytes"] as? FlutterStandardTypedData)?.data
        avatarHeaders = payload["avatarHeaders"] as? [String: String] ?? [:]
        var seenTags = Set<String>()
        tags = (payload["tags"] as? [String] ?? []).compactMap { rawTag in
            let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty, seenTags.insert(tag.lowercased()).inserted else {
                return nil
            }
            return tag
        }
    }
}

private struct NativeModelSelectorConfiguration {
    let presentationId: String
    let title: String
    let selectedModelId: String?
    let models: [NativeModelSelectorOption]
    let pinnedModelIds: [String]
    let featuredModelIds: [String]
    let allowsPinning: Bool
    let pinTitle: String
    let unpinTitle: String
    let moreModelsTitle: String
    let searchModelsTitle: String
    let reasoningEffortTitle: String
    let reasoningEffortValue: String
    let reasoningEffortOptions: [String]
    let reasoningEffortLabels: [String: String]
    let allowsCustomReasoningEffort: Bool
    let customReasoningEffortTitle: String
    let customReasoningEffortHint: String
    let modelControls: [NativeModelControlOption]
    let modelControlDefaultTitle: String

    init?(_ arguments: Any?) {
        guard let payload = arguments as? [String: Any] else {
            return nil
        }

        guard let rawPresentationId = payload["presentationId"] as? String else {
            return nil
        }
        presentationId = rawPresentationId.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !presentationId.isEmpty else { return nil }

        title = (payload["title"] as? String) ?? nativeLocalized("native.chooseModel", "Choose Model")
        selectedModelId = payload["selectedModelId"] as? String
        models = (payload["models"] as? [[String: Any]] ?? [])
            .compactMap(NativeModelSelectorOption.init)
        var seenPinnedIds = Set<String>()
        pinnedModelIds = (payload["pinnedModelIds"] as? [String] ?? []).compactMap { modelId in
            let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenPinnedIds.insert(trimmed).inserted else {
                return nil
            }
            return trimmed
        }
        featuredModelIds = payload["featuredModelIds"] as? [String] ?? []
        allowsPinning = payload["allowsPinning"] as? Bool ?? false
        pinTitle = (payload["pinTitle"] as? String) ?? nativeLocalized("native.pin", "Pin")
        unpinTitle = (payload["unpinTitle"] as? String) ?? nativeLocalized("native.unpin", "Unpin")
        moreModelsTitle = (payload["moreModelsTitle"] as? String) ?? "More models"
        searchModelsTitle = (payload["searchModelsTitle"] as? String) ?? "Search models"
        reasoningEffortTitle = (payload["reasoningEffortTitle"] as? String) ?? "Effort"
        reasoningEffortValue = (payload["reasoningEffortValue"] as? String) ?? "medium"
        reasoningEffortOptions = payload["reasoningEffortOptions"] as? [String]
            ?? ["low", "medium", "high"]
        reasoningEffortLabels = payload["reasoningEffortLabels"] as? [String: String] ?? [:]
        allowsCustomReasoningEffort = payload["allowsCustomReasoningEffort"] as? Bool ?? true
        customReasoningEffortTitle = (payload["customReasoningEffortTitle"] as? String)
            ?? "Custom effort"
        customReasoningEffortHint = (payload["customReasoningEffortHint"] as? String)
            ?? "Enter effort"
        modelControls = (payload["modelControls"] as? [[String: Any]] ?? [])
            .compactMap(NativeModelControlOption.init)
        modelControlDefaultTitle = (payload["modelControlDefaultTitle"] as? String)
            ?? "Default"
        if models.isEmpty {
            return nil
        }
    }
}

/// One of the selected model's own settings (a coding agent's effort or
/// service tier): a row in the selector that offers its options.
private struct NativeModelControlOption {
    let key: String
    let title: String
    var value: String?
    let options: [String]
    let labels: [String: String]

    init?(_ payload: [String: Any]) {
        guard let key = payload["key"] as? String, !key.isEmpty,
              let options = payload["options"] as? [String], !options.isEmpty
        else { return nil }
        self.key = key
        title = (payload["title"] as? String) ?? key
        value = payload["value"] as? String
        self.options = options
        labels = payload["labels"] as? [String: String] ?? [:]
    }

    func label(for option: String) -> String {
        labels[option] ?? option
    }
}

private func nativeSheetParseDate(_ raw: String?) -> Date? {
    guard let raw, !raw.isEmpty else { return nil }
    let isoFormatter = ISO8601DateFormatter()
    isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let parsed = isoFormatter.date(from: raw) {
        return parsed
    }

    let fallbackPatterns = [
        "yyyy-MM-dd'T'HH:mm:ss.SSS",
        "yyyy-MM-dd'T'HH:mm:ss",
        "yyyy-MM-dd"
    ]
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    for pattern in fallbackPatterns {
        formatter.dateFormat = pattern
        if let parsed = formatter.date(from: raw) {
            return parsed
        }
    }
    return nil
}

private func nativeSheetFormatDate(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private struct NativeOptionsSelectorConfiguration {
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

private struct NativeDatePickerConfiguration {
    let title: String
    let initialDate: Date
    let firstDate: Date
    let lastDate: Date
    let doneLabel: String
    let cancelLabel: String

    init?(_ arguments: Any?) {
        guard
            let payload = arguments as? [String: Any],
            let initialDate = nativeSheetParseDate(payload["initialDate"] as? String),
            let firstDate = nativeSheetParseDate(payload["firstDate"] as? String),
            let lastDate = nativeSheetParseDate(payload["lastDate"] as? String)
        else {
            return nil
        }

        title = (payload["title"] as? String) ?? nativeLocalized("native.selectDateTitle", "Select Date")
        self.initialDate = initialDate
        self.firstDate = firstDate
        self.lastDate = lastDate
        doneLabel = (payload["doneLabel"] as? String) ?? nativeLocalized("native.done", "Done")
        cancelLabel = (payload["cancelLabel"] as? String) ?? nativeLocalized("native.cancel", "Cancel")
    }
}

private struct NativeTextEditorConfiguration {
    let title: String
    let initialValue: String
    let placeholder: String?
    let sendLabel: String
    let valueId: String
    let sendActionId: String
    let closeActionId: String
    let emitChanges: Bool

    init?(_ arguments: Any?) {
        guard let payload = arguments as? [String: Any] else {
            return nil
        }

        title = (payload["title"] as? String) ?? nativeLocalized("native.message", "Message")
        initialValue = (payload["value"] as? String) ?? ""
        placeholder = payload["placeholder"] as? String
        sendLabel = (payload["sendLabel"] as? String) ?? nativeLocalized("native.send", "Send")
        valueId = (payload["valueId"] as? String) ?? "text"
        sendActionId = (payload["sendActionId"] as? String) ?? "send"
        closeActionId = (payload["closeActionId"] as? String) ?? "close"
        emitChanges = (payload["emitChanges"] as? Bool) ?? false
    }
}

private struct NativeResultSheetConfiguration {
    let root: NativeSheetDetail
    let details: [String: NativeSheetDetail]
    let initialValues: [String: Any]

    init?(_ arguments: Any?) {
        guard
            let payload = arguments as? [String: Any],
            let rootPayload = payload["root"] as? [String: Any],
            let root = NativeSheetDetail(rootPayload)
        else {
            return nil
        }

        self.root = root
        var detailsById: [String: NativeSheetDetail] = [root.id: root]
        let relatedDetails = (payload["detailSheets"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetDetail.init)
        for detail in relatedDetails {
            detailsById[detail.id] = detail
        }
        details = detailsById
        initialValues = Self.buildInitialValues(from: Array(detailsById.values))
    }

    private static func buildInitialValues(from details: [NativeSheetDetail]) -> [String: Any] {
        var values: [String: Any] = [:]
        for detail in details {
            for item in detail.allItems {
                guard let value = initialValue(for: item) else { continue }
                values[item.id] = value
            }
        }
        return values
    }

    private static func initialValue(for item: NativeSheetItem) -> Any? {
        switch item.kind {
        case "textField", "secureTextField", "multilineTextField":
            return (item.value as? String) ?? ""
        case "dropdown", "searchablePicker", "segment", "appearanceTiles":
            return item.selectedOptionId ?? item.options.first?.id
        case "toggle":
            return item.value as? Bool ?? false
        case "slider":
            return item.sliderNumericValue
        case "date", "time":
            return item.value as? String
        default:
            return nil
        }
    }
}

/// The question a page asks before its unsaved changes are dropped.
/// A page's month calendar: the system's month grid above the rows, the
/// rows being the chosen day's.
private struct NativeSheetMonthCalendar: Equatable {
    let id: String
    /// The first day of the month to show.
    let month: DateComponents
    let selectedDay: DateComponents
    /// The colours each marked day is marked in, by `yyyy-MM-dd`.
    let marks: [String: [Int64]]
    /// The app's language, which the grid's month and weekday names
    /// follow; nil for the device's.
    let locale: Locale?

    init?(_ payload: Any?) {
        guard let payload = payload as? [String: Any],
              let id = payload["id"] as? String,
              !id.isEmpty,
              let month = (payload["month"] as? String).flatMap(Self.components),
              let day = (payload["selectedDay"] as? String)
                  .flatMap(Self.components)
        else { return nil }
        self.id = id
        self.month = month
        selectedDay = day
        locale = (payload["locale"] as? String)
            .flatMap { $0.isEmpty ? nil : Locale(identifier: $0) }
        var marks: [String: [Int64]] = [:]
        for entry in payload["marks"] as? [[String: Any]] ?? [] {
            guard let day = entry["day"] as? String,
                  Self.components(day) != nil
            else { continue }
            let colors = (entry["colors"] as? [Any] ?? []).compactMap {
                ($0 as? NSNumber)?.int64Value
            }
            if !colors.isEmpty { marks[day] = colors }
        }
        self.marks = marks
    }

    /// The calendar Dart's `yyyy-MM-dd` days are in: Gregorian, whatever
    /// the device's own calendar, so the grid's days are the rows' days.
    static let gregorian: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .autoupdatingCurrent
        calendar.timeZone = .autoupdatingCurrent
        return calendar
    }()

    /// `yyyy-MM-dd` as a Gregorian day.
    static func components(_ text: String) -> DateComponents? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return DateComponents(
            calendar: gregorian,
            year: parts[0],
            month: parts[1],
            day: parts[2]
        )
    }

    /// [components]'s day as `yyyy-MM-dd`.
    static func key(_ components: DateComponents) -> String? {
        guard let year = components.year,
              let month = components.month,
              let day = components.day
        else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}

/// Up to three dots under a day of a month calendar, one per colour.
private final class NativeCalendarDotsView: UIView {
    private static let diameter: CGFloat = 5
    private static let spacing: CGFloat = 2
    private let count: Int

    init(colors: [UIColor]) {
        count = colors.count
        super.init(frame: .zero)
        isAccessibilityElement = false
        for (index, color) in colors.enumerated() {
            let dot = UIView(frame: CGRect(
                x: CGFloat(index) * (Self.diameter + Self.spacing),
                y: 0,
                width: Self.diameter,
                height: Self.diameter
            ))
            dot.backgroundColor = color
            dot.layer.cornerRadius = Self.diameter / 2
            addSubview(dot)
        }
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize {
        CGSize(
            width: CGFloat(count) * Self.diameter
                + CGFloat(max(count - 1, 0)) * Self.spacing,
            height: Self.diameter
        )
    }
}

/// A page's search field, filtering its rows as the person types.
private struct NativeSheetSearch: Equatable {
    let id: String
    let placeholder: String?
    /// The query the page's rows answer.
    let value: String

    init?(_ payload: Any?) {
        guard let payload = payload as? [String: Any],
              let id = payload["id"] as? String,
              !id.isEmpty
        else { return nil }
        self.id = id
        placeholder = payload["placeholder"] as? String
        value = payload["value"] as? String ?? ""
    }
}

private struct NativeSheetDiscardPrompt {
    let title: String
    let message: String
    let discardLabel: String
    let keepLabel: String

    init?(_ payload: [String: Any]) {
        guard let title = payload["discardTitle"] as? String, !title.isEmpty,
              let message = payload["discardMessage"] as? String,
              let discardLabel = payload["discardConfirmLabel"] as? String,
              let keepLabel = payload["discardCancelLabel"] as? String
        else { return nil }
        self.title = title
        self.message = message
        self.discardLabel = discardLabel
        self.keepLabel = keepLabel
    }
}

private struct NativeSheetDetail {
    let id: String
    let title: String
    let subtitle: String?
    let items: [NativeSheetItem]
    var sections: [NativeSheetSection]
    let confirmActionId: String?
    let confirmActionLabel: String?
    /// When set (0...1], sheet uses a single custom detent at this fraction of `maximumDetentValue`.
    let maxHeightFraction: CGFloat?
    /// A bar button that closes the sheet and then sends this action.
    let trailingActionId: String?
    let trailingActionSfSymbol: String?
    /// With it, the bar button pushes this page, as a row leading to it
    /// would.
    let trailingActionDetailId: String?
    /// What the page asks before its unsaved changes are dropped; nil drops
    /// them without asking.
    let discardPrompt: NativeSheetDiscardPrompt?
    /// Working on what Done sent: Done waits, and the rows take no taps.
    let busy: Bool
    /// Read out by VoiceOver as the page is described with it.
    let announcement: String?
    /// Holds changes not yet saved, as Dart counts them, here or on the
    /// pages it leads to: leaving asks the discard question.
    let edited: Bool
    /// A search field above the rows, as a long list's filter.
    let search: NativeSheetSearch?
    /// A month calendar above the rows, the rows being the chosen day's.
    let calendar: NativeSheetMonthCalendar?

    init(
        id: String,
        title: String,
        subtitle: String?,
        items: [NativeSheetItem],
        sections: [NativeSheetSection] = [],
        confirmActionId: String? = nil,
        confirmActionLabel: String? = nil,
        maxHeightFraction: CGFloat? = nil,
        trailingActionId: String? = nil,
        trailingActionSfSymbol: String? = nil,
        trailingActionDetailId: String? = nil,
        discardPrompt: NativeSheetDiscardPrompt? = nil,
        busy: Bool = false,
        announcement: String? = nil,
        edited: Bool = false,
        search: NativeSheetSearch? = nil,
        calendar: NativeSheetMonthCalendar? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.items = items
        self.sections = sections
        self.confirmActionId = confirmActionId
        self.confirmActionLabel = confirmActionLabel
        self.maxHeightFraction = maxHeightFraction
        self.trailingActionId = trailingActionId
        self.trailingActionSfSymbol = trailingActionSfSymbol
        self.trailingActionDetailId = trailingActionDetailId
        self.discardPrompt = discardPrompt
        self.busy = busy
        self.announcement = announcement
        self.edited = edited
        self.search = search
        self.calendar = calendar
    }

    init?(_ payload: [String: Any]) {
        guard
            let id = payload["id"] as? String,
            !id.isEmpty,
            let title = payload["title"] as? String,
            !title.isEmpty
        else {
            return nil
        }

        self.id = id
        self.title = title
        subtitle = payload["subtitle"] as? String
        confirmActionId = payload["confirmActionId"] as? String
        confirmActionLabel = payload["confirmActionLabel"] as? String
        items = (payload["items"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetItem.init)
        sections = (payload["sections"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetSection.init)
        maxHeightFraction = NativeSheetDetail.parseMaxHeightFraction(payload["maxHeightFraction"])
        trailingActionId = payload["trailingActionId"] as? String
        trailingActionSfSymbol = payload["trailingActionSfSymbol"] as? String
        trailingActionDetailId = payload["trailingActionDetailId"] as? String
        discardPrompt = NativeSheetDiscardPrompt(payload)
        busy = payload["busy"] as? Bool ?? false
        announcement = payload["announcement"] as? String
        edited = payload["edited"] as? Bool ?? false
        search = NativeSheetSearch(payload["search"])
        calendar = NativeSheetMonthCalendar(payload["calendar"])
    }

    private static func parseMaxHeightFraction(_ value: Any?) -> CGFloat? {
        let raw: CGFloat?
        switch value {
        case let n as NSNumber:
            raw = CGFloat(truncating: n)
        case let d as Double:
            raw = CGFloat(d)
        case let i as Int:
            raw = CGFloat(i)
        default:
            raw = nil
        }
        guard let raw, raw > 0, raw <= 1 else { return nil }
        return raw
    }

    var allItems: [NativeSheetItem] {
        if sections.isEmpty {
            return items
        }
        return sections.flatMap(\.items)
    }
}

private struct NativeSheetSection {
    let title: String?
    let footer: String?
    var items: [NativeSheetItem]
    let reorderActionId: String?

    init(title: String?, footer: String?, items: [NativeSheetItem], reorderActionId: String? = nil) {
        self.title = title
        self.footer = footer
        self.items = items
        self.reorderActionId = reorderActionId
    }

    init?(_ payload: [String: Any]) {
        items = (payload["items"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetItem.init)
        guard !items.isEmpty else { return nil }
        title = payload["title"] as? String
        footer = payload["footer"] as? String
        reorderActionId = payload["reorderActionId"] as? String
    }
}

private struct NativeSheetConfiguration {
    /// Replaced when Flutter finishes refreshing the account profile after
    /// the sheet opened, so the editors start from the stored values.
    var profile: NativeSheetProfile
    var profileMenuTitle: String
    let editProfileLabel: String
    let editProfileSheet: NativeEditProfileSheetCopy
    let supportTitle: String?
    let supportSubtitle: String?
    let menuItems: [NativeSheetItem]
    let supportItems: [NativeSheetItem]
    /// Replaced by a root patch when a setting the root depends on changes.
    var sections: [NativeSheetSection]
    var details: [String: NativeSheetDetail]

    init?(_ arguments: Any?) {
        guard let payload = arguments as? [String: Any],
              let profilePayload = payload["profile"] as? [String: Any] else {
            return nil
        }

        profile = NativeSheetProfile(payload: profilePayload)
        editProfileLabel = (payload["editProfileLabel"] as? String)
            ?? nativeLocalized("native.editProfile", "Edit Profile")
        profileMenuTitle = (payload["profileMenuTitle"] as? String)
            ?? editProfileLabel
        editProfileSheet = NativeEditProfileSheetCopy(payload["editProfileSheet"] as? [String: Any])
        supportTitle = payload["supportTitle"] as? String
        supportSubtitle = payload["supportSubtitle"] as? String
        menuItems = (payload["menuItems"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetItem.init)
        supportItems = (payload["supportItems"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetItem.init)
        sections = (payload["sections"] as? [[String: Any]] ?? [])
            .compactMap(NativeSheetSection.init)

        let detailPayloads = payload["detailSheets"] as? [[String: Any]] ?? []
        var detailsById: [String: NativeSheetDetail] = [:]
        for payload in detailPayloads {
            guard let detail = NativeSheetDetail(payload) else { continue }
            detailsById[detail.id] = detail
        }
        details = detailsById
    }
}

private extension PlatformNativeProfileSheetConfig {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "profile": profile.asPayload(),
            "editProfileLabel": editProfileLabel,
            "menuItems": menuItems.map { $0.asPayload() },
            "supportItems": supportItems.map { $0.asPayload() },
            "sections": sections.map { $0.asPayload() },
            "detailSheets": detailSheets.map { $0.asPayload() },
        ]
        payload["profileMenuTitle"] = profileMenuTitle
        payload["editProfileSheet"] = editProfileSheet?.asPayload()
        payload["supportTitle"] = supportTitle
        payload["supportSubtitle"] = supportSubtitle
        return payload
    }
}

private extension PlatformNativeProfileSheetUser {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "displayName": displayName,
            "email": email,
            "initials": initials,
            "avatarIsTemplate": avatarIsTemplate,
            "avatarHeaders": avatarHeaders,
        ]
        payload["avatarUrl"] = avatarUrl
        payload["avatarBytes"] = avatarBytes
        payload["bio"] = bio
        payload["gender"] = gender
        payload["dateOfBirth"] = dateOfBirth
        payload["profileImageUrl"] = profileImageUrl
        return payload
    }
}

private extension PlatformNativeEditProfileSheetConfig {
    func asPayload() -> [String: Any] {
        [
            "title": title,
            "saveLabel": saveLabel,
            "cancelLabel": cancelLabel,
            "okLabel": okLabel,
            "footerText": footerText,
            "nameLabel": nameLabel,
            "nameRequiredMessage": nameRequiredMessage,
            "customGenderRequiredMessage": customGenderRequiredMessage,
            "bioLabel": bioLabel,
            "bioHint": bioHint,
            "genderLabel": genderLabel,
            "genderPreferNotToSay": genderPreferNotToSay,
            "genderMale": genderMale,
            "genderFemale": genderFemale,
            "genderCustom": genderCustom,
            "customGenderLabel": customGenderLabel,
            "customGenderHint": customGenderHint,
            "birthDateLabel": birthDateLabel,
            "selectBirthDateLabel": selectBirthDateLabel,
            "clearLabel": clearLabel,
            "uploadFromDeviceLabel": uploadFromDeviceLabel,
            "useInitialsLabel": useInitialsLabel,
            "removeAvatarLabel": removeAvatarLabel,
            "currentAvatarLabel": currentAvatarLabel,
        ]
    }
}

private extension PlatformNativeSheetSection {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "items": items.map { $0.asPayload() },
        ]
        payload["title"] = title
        payload["footer"] = footer
        payload["reorderActionId"] = reorderActionId
        return payload
    }
}

private extension PlatformNativeSheetDetail {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "id": id,
            "title": title,
            "items": items.map { $0.asPayload() },
            "sections": sections.map { $0.asPayload() },
        ]
        payload["subtitle"] = subtitle
        payload["confirmActionId"] = confirmActionId
        payload["confirmActionLabel"] = confirmActionLabel
        payload["maxHeightFraction"] = maxHeightFraction
        payload["trailingActionId"] = trailingActionId
        payload["trailingActionSfSymbol"] = trailingActionSfSymbol
        payload["trailingActionDetailId"] = trailingActionDetailId
        payload["discardTitle"] = discardTitle
        payload["discardMessage"] = discardMessage
        payload["discardConfirmLabel"] = discardConfirmLabel
        payload["discardCancelLabel"] = discardCancelLabel
        payload["busy"] = busy
        payload["announcement"] = announcement
        payload["edited"] = edited
        if let search {
            var entry: [String: Any] = ["id": search.id, "value": search.value]
            entry["placeholder"] = search.placeholder
            payload["search"] = entry
        }
        if let calendar {
            payload["calendar"] = [
                "id": calendar.id,
                "month": calendar.month,
                "selectedDay": calendar.selectedDay,
                "marks": calendar.marks.map { mark -> [String: Any] in
                    ["day": mark.day, "colors": mark.colors]
                },
                "locale": calendar.locale ?? "",
            ] as [String: Any]
        }
        return payload
    }
}

private extension PlatformNativeSheetItem {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "id": id,
            "title": title,
            "sfSymbol": sfSymbol,
            "destructive": destructive,
            "dismissOnSelect": dismissOnSelect,
            "kind": kind.payloadName,
            "options": options.map { $0.asPayload() },
            "queries": queries,
            "links": links.map { $0.asPayload() },
            "pending": pending,
        ]
        payload["subtitle"] = subtitle
        payload["iconAsset"] = iconAsset
        payload["iconSize"] = iconSize
        payload["showsDisclosure"] = showsDisclosure
        payload["actionId"] = actionId
        payload["actionValue"] = actionValue
        payload["url"] = url
        payload["value"] = value
        payload["placeholder"] = placeholder
        if let sourceIndex { payload["sourceIndex"] = Int(sourceIndex) }
        payload["sourceUrl"] = sourceUrl
        payload["sourceType"] = sourceType
        payload["snippet"] = snippet
        payload["faviconUrl"] = faviconUrl
        payload["min"] = min
        payload["max"] = max
        if let divisions { payload["divisions"] = Int(divisions) }
        payload["avatarName"] = avatarName
        payload["avatarBytes"] = avatarBytes
        payload["checked"] = checked
        payload["accent"] = accent
        payload["usesProfileAvatar"] = usesProfileAvatar
        payload["filterAllLabel"] = filterAllLabel
        payload["confirmMessage"] = confirmMessage
        payload["disabled"] = disabled
        payload["keyboard"] = keyboard
        payload["passwordRole"] = passwordRole
        payload["symbolColor"] = symbolColor
        payload["rowActions"] = rowActions?.map { action -> [String: Any] in
            var entry: [String: Any] = [
                "id": action.id,
                "label": action.label,
                "destructive": action.destructive,
            ]
            entry["sfSymbol"] = action.sfSymbol
            entry["confirmMessage"] = action.confirmMessage
            entry["detailId"] = action.detailId
            return entry
        }
        return payload
    }
}

private extension PlatformNativeSheetItemKind {
    var payloadName: String {
        switch self {
        case .navigation: "navigation"
        case .textField: "textField"
        case .multilineTextField: "multilineTextField"
        case .secureTextField: "secureTextField"
        case .dropdown: "dropdown"
        case .searchablePicker: "searchablePicker"
        case .toggle: "toggle"
        case .segment: "segment"
        case .slider: "slider"
        case .info: "info"
        case .readOnlyText: "readOnlyText"
        case .source: "source"
        case .statusUpdate: "statusUpdate"
        case .appearanceTiles: "appearanceTiles"
        case .date: "date"
        case .time: "time"
        case .diffLine: "diffLine"
        case .code: "code"
        }
    }
}

private extension PlatformNativeSheetOption {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "id": id,
            "label": label,
            "enabled": enabled,
            "destructive": destructive,
            "ancestorHasMoreSiblings": ancestorHasMoreSiblings,
            "showBranch": showBranch,
            "hasMoreSiblings": hasMoreSiblings,
        ]
        payload["subtitle"] = subtitle
        payload["sfSymbol"] = sfSymbol
        payload["filterGroup"] = filterGroup
        payload["swatches"] = swatchesArgb?.map { NSNumber(value: $0) }
        payload["darkSwatches"] = darkSwatchesArgb?.map { NSNumber(value: $0) }
        return payload
    }
}

private extension PlatformNativeSheetLink {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = ["url": url]
        payload["title"] = title
        payload["faviconUrl"] = faviconUrl
        return payload
    }
}

private extension PlatformNativeSheetModelOption {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "id": id,
            "name": name,
            "avatarHeaders": avatarHeaders,
        ]
        payload["subtitle"] = subtitle
        payload["sfSymbol"] = sfSymbol
        payload["avatarUrl"] = avatarUrl
        payload["avatarBytes"] = avatarBytes
        payload["tags"] = tags
        return payload
    }
}

private extension PlatformNativeSheetModelControl {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "key": key,
            "title": title,
            "options": options,
            "labels": labels,
        ]
        payload["value"] = value
        return payload
    }
}

private extension PlatformNativeSheetModelSelectorRequest {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "presentationId": presentationId,
            "title": title,
            "models": models.map { $0.asPayload() },
            "pinnedModelIds": pinnedModelIds,
            "featuredModelIds": featuredModelIds,
            "allowsPinning": allowsPinning,
            "moreModelsTitle": moreModelsTitle,
            "searchModelsTitle": searchModelsTitle,
            "reasoningEffortTitle": reasoningEffortTitle,
            "reasoningEffortValue": reasoningEffortValue,
            "reasoningEffortOptions": reasoningEffortOptions,
            "reasoningEffortLabels": reasoningEffortLabels,
            "allowsCustomReasoningEffort": allowsCustomReasoningEffort,
            "customReasoningEffortTitle": customReasoningEffortTitle,
            "customReasoningEffortHint": customReasoningEffortHint,
            "modelControls": modelControls.map { $0.asPayload() },
            "modelControlDefaultTitle": modelControlDefaultTitle,
        ]
        payload["selectedModelId"] = selectedModelId
        payload["pinTitle"] = pinTitle
        payload["unpinTitle"] = unpinTitle
        return payload
    }
}

private extension PlatformNativeSheetOptionsSelectorRequest {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "title": title,
            "searchable": searchable,
            "options": options.map { $0.asPayload() },
        ]
        payload["subtitle"] = subtitle
        payload["selectedOptionId"] = selectedOptionId
        payload["filterAllLabel"] = filterAllLabel
        return payload
    }
}

private extension PlatformNativeSheetDatePickerRequest {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "title": title,
            "initialDate": initialDateIso8601,
            "firstDate": firstDateIso8601,
            "lastDate": lastDateIso8601,
        ]
        payload["doneLabel"] = doneLabel
        payload["cancelLabel"] = cancelLabel
        return payload
    }
}

private extension PlatformNativeSheetTextEditorRequest {
    func asPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "title": title,
            "value": value,
            "valueId": valueId,
            "sendActionId": sendActionId,
            "closeActionId": closeActionId,
            "emitChanges": emitChanges,
        ]
        payload["placeholder"] = placeholder
        payload["sendLabel"] = sendLabel
        return payload
    }
}

private extension PlatformNativeSheetResultRequest {
    func asPayload() -> [String: Any] {
        [
            "root": root.asPayload(),
            "detailSheets": detailSheets.map { $0.asPayload() },
        ]
    }
}

private final class NativeSheetPresentationDelegate:
    NSObject,
    UIAdaptivePresentationControllerDelegate
{
    private let onWillDismiss: () -> Void
    private let onDismiss: () -> Void
    private let shouldDismiss: () -> Bool
    private let onAttemptToDismiss: () -> Void

    init(
        onWillDismiss: @escaping () -> Void = {},
        shouldDismiss: @escaping () -> Bool = { true },
        onAttemptToDismiss: @escaping () -> Void = {},
        onDismiss: @escaping () -> Void
    ) {
        self.onWillDismiss = onWillDismiss
        self.shouldDismiss = shouldDismiss
        self.onAttemptToDismiss = onAttemptToDismiss
        self.onDismiss = onDismiss
    }

    func presentationControllerShouldDismiss(
        _ presentationController: UIPresentationController
    ) -> Bool {
        shouldDismiss()
    }

    func presentationControllerDidAttemptToDismiss(
        _ presentationController: UIPresentationController
    ) {
        onAttemptToDismiss()
    }

    func presentationControllerWillDismiss(
        _ presentationController: UIPresentationController
    ) {
        onWillDismiss()
    }

    func presentationControllerDidDismiss(
        _ presentationController: UIPresentationController
    ) {
        onDismiss()
    }
}

/// Applies a model-selector hydration update before its synchronous Pigeon
/// call returns while keeping all UIKit and presentation-state access on main.
func applyNativeSheetModelUpdateSynchronouslyOnMain(
    presentationId: String,
    activePresentationId: @escaping () -> String?,
    update: @escaping () -> Void
) {
    let applyUpdate = {
        guard activePresentationId() == presentationId else { return }
        update()
    }
    if Thread.isMainThread {
        applyUpdate()
    } else {
        DispatchQueue.main.sync(execute: applyUpdate)
    }
}

/// Detail id a patch uses to replace the rows of the Settings root itself.
let nativeSheetProfileMenuDetailId = "profile-menu"

/// Whether a row that closes the sheet waits for it to finish leaving before
/// telling Flutter. Rows that open a Flutter page send at once, so the page is
/// already underneath as the sheet slides away. Account actions wait.
func nativeSheetSelectionWaitsForDismiss(actionId: String) -> Bool {
    // Switching, adding or signing out of an account can ask a question in
    // a sheet of its own, which cannot present over this one.
    actionId == "account-switch" || actionId == "account-add"
        || actionId == "account-sign-out" || actionId == "account-sign-out-of"
        || actionId == "account-direct-edit"
        || actionId == "account-librechat-use"
        || actionId == "account-librechat-sign-out"
        // Signing in again to a push target switches to its account, which
        // can ask first.
        || actionId == "push-target-sign-in"
}

final class NativeSheetBridge: ConduitBridge, NativeSheetHostApi {
    static let shared = NativeSheetBridge()
    static let profileChannelName = "app.cogwheel.conduit/native_sheet"

    private enum ActiveSheetMode {
        case profileMenu
        case resultSheet
    }

    private typealias PendingStringResult = (Result<String?, Error>) -> Void
    private typealias PendingActionResult = (Result<PlatformNativeSheetActionResult?, Error>) -> Void

    private var flutterApi: NativeSheetFlutterApi?
    private var activeController: UIViewController?
    private var presentationDelegate: NativeSheetPresentationDelegate?
    private var configuration: NativeSheetConfiguration?
    private var detailPayloads: [String: NativeSheetDetail] = [:]
    private weak var activeDetailTableController: NativeDetailTableViewController?
    private weak var activeProfileMenuController: NativeProfileMenuTableViewController?
    private var profileChannel: FlutterMethodChannel?
    private var activeSheetMode: ActiveSheetMode = .profileMenu
    /// Counts the times Settings was presented.
    private var settingsPresentations = 0
    private var pendingModelSelectorResult: PendingStringResult?
    private var pendingOptionsSelectorResult: PendingStringResult?
    private var pendingDatePickerResult: PendingStringResult?
    private var pendingTextEditorResult: PendingActionResult?
    private var pendingResultSheetResult: PendingActionResult?
    private var resultSheetValues: [String: Any] = [:]
    /// True while the result sheet is itself a confirmation (ThemedDialogs.confirm),
    /// so its destructive action must not ask a second time.
    private var resultSheetIsConfirmation = false
    private weak var activeTextEditorController: NativeTextEditorViewController?
    private weak var activeModelSelectorController: NativeModelSelectorTableViewController?
    private var activeModelSelectorPresentationId: String?

    private var host: ConduitBridgeHost?

    private init() {}

    func attach(to host: ConduitBridgeHost) {
        self.host = host
        let messenger = host.messenger
        flutterApi = NativeSheetFlutterApi(binaryMessenger: messenger)
        NativeSheetHostApiSetup.setUp(
            binaryMessenger: messenger,
            api: self
        )
        profileChannel?.setMethodCallHandler(nil)
        let channel = FlutterMethodChannel(
            name: NativeSheetBridge.profileChannelName,
            binaryMessenger: messenger
        )
        channel.setMethodCallHandler { [weak self] call, result in
            guard call.method == "updateProfile" else {
                result(FlutterMethodNotImplemented)
                return
            }
            guard let payload = call.arguments as? [String: Any] else {
                result(false)
                return
            }
            DispatchQueue.main.async {
                result(self?.updateProfile(payload) ?? false)
            }
        }
        profileChannel = channel
    }

    /// Hands the open Settings sheet the account profile Flutter just read,
    /// so its rows and editors stop showing the copy it opened with.
    private func updateProfile(_ payload: [String: Any]) -> Bool {
        guard activeSheetMode == .profileMenu,
              var configuration,
              let controller = activeProfileMenuController
        else { return false }
        configuration.profile = NativeSheetProfile(payload: payload)
        self.configuration = configuration
        controller.applyUpdatedConfiguration(configuration)
        return true
    }

    /// Replaces the rows of the open Settings root, for a setting it depends
    /// on (Advanced, the language) that changed while it was up.
    private func applyProfileMenuPatch(
        title: String?,
        sections: [NativeSheetSection],
        relatedDetails: [NativeSheetDetail]
    ) -> Bool {
        guard activeSheetMode == .profileMenu,
              var configuration,
              let controller = activeProfileMenuController,
              !sections.isEmpty
        else { return false }
        configuration.sections = sections
        if let title, !title.isEmpty {
            configuration.profileMenuTitle = title
        }
        for detail in relatedDetails {
            configuration.details[detail.id] = detail
            detailPayloads[detail.id] = detail
        }
        self.configuration = configuration
        controller.applyUpdatedConfiguration(configuration)
        return true
    }

    func setTheme(theme: PlatformNativeSheetTheme) throws {
        let applyTheme = { [weak self] in
            NativeSheetTheme.shared.update(theme)
            if let activeController = self?.activeController {
                NativeSheetTheme.shared.apply(to: activeController)
            }
        }
        if Thread.isMainThread {
            applyTheme()
        } else {
            DispatchQueue.main.sync(execute: applyTheme)
        }
    }

    /// Presents Settings once; an already-open profile menu also counts as
    /// success, without adding another navigation stack.
    func presentProfileMenu(
        config: PlatformNativeProfileSheetConfig,
        completion: @escaping (Result<Bool, Error>) -> Void
    ) {
        whenModalChainIdle { [weak self] in
            guard let self else { return }
            if self.activeProfileMenuController != nil {
                completion(.success(true))
                return
            }
            guard let configuration = NativeSheetConfiguration(config.asPayload())
            else {
                completion(.failure(PigeonError(
                    code: "INVALID_ARGS",
                    message: "Missing native profile sheet configuration",
                    details: nil
                )))
                return
            }
            self.activeSheetMode = .profileMenu
            self.configuration = configuration
            self.detailPayloads = configuration.details
            completion(.success(self.presentProfileMenu(configuration)))
        }
    }

    func dismiss() throws -> Bool {
        if Thread.isMainThread {
            dismissActive()
        } else {
            DispatchQueue.main.sync { dismissActive() }
        }
        return true
    }

    func requestAppStoreReview() throws -> Bool {
        let request = {
            MainActor.assumeIsolated {
                guard let scene = self.host?.activeWindowScene else {
                    return false
                }

                AppStore.requestReview(in: scene)
                return true
            }
        }

        if Thread.isMainThread {
            return request()
        }
        return DispatchQueue.main.sync(execute: request)
    }

    func presentModelSelector(
        request: PlatformNativeSheetModelSelectorRequest,
        completion: @escaping (Result<String?, Error>) -> Void
    ) {
        whenModalChainIdle { [weak self] in
            guard let self else { return }
            guard let configuration = NativeModelSelectorConfiguration(request.asPayload())
            else {
                completion(.failure(PigeonError(
                    code: "INVALID_ARGS",
                    message: "Missing native model selector configuration",
                    details: nil
                )))
                return
            }
            self.presentModelSelector(configuration, result: completion)
        }
    }

    func updateModelSelectorModels(
        presentationId: String,
        models: [PlatformNativeSheetModelOption]
    ) throws {
        let normalizedPresentationId = presentationId.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !normalizedPresentationId.isEmpty else { return }
        let hydratedModels = models.compactMap {
            NativeModelSelectorOption($0.asPayload())
        }
        guard !hydratedModels.isEmpty else { return }
        applyNativeSheetModelUpdateSynchronouslyOnMain(
            presentationId: normalizedPresentationId,
            activePresentationId: { self.activeModelSelectorPresentationId },
            update: {
                self.activeModelSelectorController?.updateModels(hydratedModels)
            }
        )
    }

    func updateModelSelectorReasoningEffort(
        presentationId: String,
        value: String,
        options: [String],
        allowsCustom: Bool
    ) throws {
        let normalizedPresentationId = presentationId.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !normalizedPresentationId.isEmpty else { return }
        applyNativeSheetModelUpdateSynchronouslyOnMain(
            presentationId: normalizedPresentationId,
            activePresentationId: { self.activeModelSelectorPresentationId },
            update: {
                self.activeModelSelectorController?.updateReasoningEffort(
                    value: value,
                    options: options,
                    allowsCustom: allowsCustom
                )
            }
        )
    }

    func updateModelSelectorModelControls(
        presentationId: String,
        controls: [PlatformNativeSheetModelControl]
    ) throws {
        let normalizedPresentationId = presentationId.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !normalizedPresentationId.isEmpty else { return }
        let options = controls.compactMap { NativeModelControlOption($0.asPayload()) }
        applyNativeSheetModelUpdateSynchronouslyOnMain(
            presentationId: normalizedPresentationId,
            activePresentationId: { self.activeModelSelectorPresentationId },
            update: {
                self.activeModelSelectorController?.updateModelControls(options)
            }
        )
    }

    func presentOptionsSelector(
        request: PlatformNativeSheetOptionsSelectorRequest,
        completion: @escaping (Result<String?, Error>) -> Void
    ) {
        whenModalChainIdle { [weak self] in
            guard let self else { return }
            guard let configuration = NativeOptionsSelectorConfiguration(request.asPayload())
            else {
                completion(.failure(PigeonError(
                    code: "INVALID_ARGS",
                    message: "Missing native options selector configuration",
                    details: nil
                )))
                return
            }
            self.presentOptionsSelector(configuration, result: completion)
        }
    }

    func presentDatePicker(
        request: PlatformNativeSheetDatePickerRequest,
        completion: @escaping (Result<String?, Error>) -> Void
    ) {
        whenModalChainIdle { [weak self] in
            guard let self else { return }
            guard let configuration = NativeDatePickerConfiguration(request.asPayload())
            else {
                completion(.failure(PigeonError(
                    code: "INVALID_ARGS",
                    message: "Missing native date picker configuration",
                    details: nil
                )))
                return
            }
            self.presentDatePicker(configuration, result: completion)
        }
    }

    func presentTextEditor(
        request: PlatformNativeSheetTextEditorRequest,
        completion: @escaping (Result<PlatformNativeSheetActionResult?, Error>) -> Void
    ) {
        whenModalChainIdle { [weak self] in
            guard let self else { return }
            guard let configuration = NativeTextEditorConfiguration(request.asPayload())
            else {
                completion(.failure(PigeonError(
                    code: "INVALID_ARGS",
                    message: "Missing native text editor configuration",
                    details: nil
                )))
                return
            }
            self.presentTextEditor(configuration, result: completion)
        }
    }

    func presentResultSheet(
        request: PlatformNativeSheetResultRequest,
        completion: @escaping (Result<PlatformNativeSheetActionResult?, Error>) -> Void
    ) {
        whenModalChainIdle { [weak self] in
            guard let self else { return }
            guard let configuration = NativeResultSheetConfiguration(request.asPayload())
            else {
                completion(.failure(PigeonError(
                    code: "INVALID_ARGS",
                    message: "Missing native result sheet configuration",
                    details: nil
                )))
                return
            }
            self.presentResultSheet(configuration, result: completion)
        }
    }

    func applyDetailPatch(
        request: PlatformNativeSheetApplyDetailPatchRequest
    ) throws -> Bool {
        let apply = {
            let detailId = request.detailId
            let items = request.items
                .map { $0.asPayload() }
                .compactMap(NativeSheetItem.init)
            let sections = request.sections
                .map { $0.asPayload() }
                .compactMap(NativeSheetSection.init)
            let relatedDetails = (request.detailSheets ?? [])
                .map { $0.asPayload() }
                .compactMap(NativeSheetDetail.init)
            if detailId == nativeSheetProfileMenuDetailId {
                return self.applyProfileMenuPatch(
                    title: request.title,
                    sections: sections,
                    relatedDetails: relatedDetails
                )
            }
            guard let existing = self.detailPayloads[detailId] else {
                return false
            }
            for detail in relatedDetails {
                self.detailPayloads[detail.id] = detail
            }
            // A page sent whole replaces everything it was, its bar actions
            // and discard question too; a patch of rows keeps them.
            let whole = request.whole.flatMap { NativeSheetDetail($0.asPayload()) }
            let patched = whole ?? NativeSheetDetail(
                id: existing.id,
                title: request.title ?? existing.title,
                subtitle: request.clearSubtitle
                    ? nil
                    : request.subtitle ?? existing.subtitle,
                items: items,
                sections: sections,
                confirmActionId: existing.confirmActionId,
                confirmActionLabel: existing.confirmActionLabel,
                maxHeightFraction: existing.maxHeightFraction,
                trailingActionId: existing.trailingActionId,
                trailingActionSfSymbol: existing.trailingActionSfSymbol,
                trailingActionDetailId: existing.trailingActionDetailId,
                discardPrompt: existing.discardPrompt,
                busy: existing.busy,
                // Kept, so the same announcement sent again is not read out
                // twice.
                announcement: existing.announcement,
                edited: existing.edited,
                search: existing.search,
                calendar: existing.calendar
            )
            self.detailPayloads[detailId] = patched
            // The page on top, and the same page further down the sheet: one
            // covered by a page it opened learns of a change made there (an
            // editor marked edited from its Advanced page), so closing the
            // sheet can ask about it.
            var pages: [NativeDetailTableViewController] = []
            if let active = self.activeDetailTableController,
               active.detailId == detailId {
                pages.append(active)
            }
            let openPages = self.activeSettingsColumns?.allViewControllers
                ?? self.activeNavigationController?.viewControllers ?? []
            for case let page as NativeDetailTableViewController
                in openPages
                where page.detailId == detailId && !pages.contains(where: { $0 === page }) {
                pages.append(page)
            }
            for page in pages {
                page.applyUpdatedDetail(patched)
            }
            return true
        }

        if Thread.isMainThread {
            return apply()
        }
        var applied = false
        DispatchQueue.main.sync { applied = apply() }
        return applied
    }

    func closeDetail(detailId: String) throws -> Bool {
        let close = { () -> Bool in
            if let columns = self.activeSettingsColumns,
               columns.closeRootPage(where: {
                   ($0 as? NativeDetailTableViewController)?.detailId == detailId
               }) {
                return true
            }
            guard let navigation = self.activeNavigationController,
                  let index = navigation.viewControllers.firstIndex(where: {
                      ($0 as? NativeDetailTableViewController)?.detailId == detailId
                  }),
                  index > 0
            else { return false }
            navigation.popToViewController(
                navigation.viewControllers[index - 1],
                animated: true
            )
            return true
        }
        if Thread.isMainThread {
            return close()
        }
        var closed = false
        DispatchQueue.main.sync { closed = close() }
        return closed
    }

    func presentAlert(
        request: PlatformNativeSheetAlertRequest,
        completion: @escaping (Result<String?, Error>) -> Void
    ) {
        // Over whatever is up -- the Settings sheet and its pages stay where
        // they are, as an alert from one of their own rows would.
        whenModalChainIdle { [weak self] in
            guard let presenter = self?.topViewController() else {
                completion(.success(nil))
                return
            }
            let alert = UIAlertController(
                title: request.title,
                message: request.message,
                preferredStyle: .alert
            )
            for action in request.actions {
                let style: UIAlertAction.Style = switch action.style {
                case "cancel": .cancel
                case "destructive": .destructive
                default: .default
                }
                alert.addAction(UIAlertAction(title: action.label, style: style) { _ in
                    completion(.success(action.id))
                })
            }
            presenter.present(alert, animated: true)
        }
    }

    func presentWebSignIn(
        request: PlatformWebSignInRequest,
        completion: @escaping (Result<Bool, Error>) -> Void
    ) {
        // Over the Settings sheet, as a page opened from one of its rows;
        // Dart decides which pages the web view may load, and which it checks.
        whenModalChainIdle { [weak self] in
            guard let self,
                  let presenter = self.topViewController(),
                  let url = URL(string: request.url)
            else {
                completion(.success(false))
                return
            }
            let api = self.flutterApi
            let sessionId = request.sessionId
            func ask<Answer>(
                _ question: @escaping (
                    NativeSheetFlutterApi,
                    @escaping (Result<Answer, PigeonError>) -> Void
                ) -> Void,
                unanswered: Answer,
                _ answer: @escaping (Answer) -> Void
            ) {
                guard let api else { return answer(unanswered) }
                question(api) { result in
                    var value = unanswered
                    if case .success(let told) = result { value = told }
                    DispatchQueue.main.async { [value] in answer(value) }
                }
            }
            let signIn = NativeWebSignInViewController(
                request: request,
                startURL: url,
                allowsNavigation: { target, answer in
                    ask({ api, reply in
                        api.webSignInAllowsNavigation(
                            sessionId: sessionId,
                            url: target,
                            completion: reply
                        )
                    }, unanswered: false, answer)
                },
                checksPage: { target, answer in
                    ask({ api, reply in
                        api.webSignInChecksPage(
                            sessionId: sessionId,
                            url: target,
                            completion: reply
                        )
                    }, unanswered: false, answer)
                },
                onFinish: { signedIn in completion(.success(signedIn)) }
            )
            let navigation = UINavigationController(rootViewController: signIn)
            navigation.modalPresentationStyle = .pageSheet
            NativeSheetTheme.shared.apply(to: navigation)
            navigation.presentationController?.delegate = signIn
            presenter.present(navigation, animated: true)
            // UIKit refuses a presentation it cannot make (the presenter is
            // already presenting, or mid-transition) with only a console
            // warning: answer now, rather than leave the sign-in waiting
            // for a page that never appears.
            if navigation.presentingViewController == nil {
                completion(.success(false))
            }
        }
    }

    /// Runs [work] on main once no sheet above Flutter is still animating
    /// in or out, so a sheet Flutter asks for straight after another closed
    /// (New Folder chosen in Move to Folder) is presented rather than
    /// refused by UIKit.
    private func whenModalChainIdle(_ work: @escaping () -> Void) {
        nativeWhenModalChainIdle(
            from: { [weak self] in self?.host?.presentingViewController },
            work
        )
    }

    private func presentProfileMenu(_ configuration: NativeSheetConfiguration) -> Bool {
        let controller = NativeProfileMenuTableViewController(
            configuration: configuration,
            onSelect: { [weak self] item in self?.handleSelection(item, fromRoot: true) },
            onClose: { [weak self] in self?.closeSettingsAsking() }
        )
        let sheet: UIViewController
        if UIDevice.current.userInterfaceIdiom == .pad {
            sheet = makeSettingsColumns(root: controller)
        } else {
            sheet = NativeSheetNavigationController(rootViewController: controller)
        }
        let presented = present(sheet, initialDetent: .large)
        if presented {
            activeProfileMenuController = controller
            settingsPresentations += 1
        }
        return presented
    }

    private func sendControlChanged(id: String, value: Any?) {
        flutterApi?.onControlChanged(
            event: PlatformNativeSheetControlChangedEvent(id: id, value: value)
        ) { _ in }
    }

    private func sendEditProfileCommitted(_ payload: [String: Any]) {
        guard let name = payload["name"] as? String,
              let profileImageUrl = payload["profileImageUrl"] as? String
        else { return }
        flutterApi?.commitEditProfile(
            event: PlatformNativeEditProfileCommittedEvent(
                name: name,
                profileImageUrl: profileImageUrl,
                bio: payload["bio"] as? String ?? "",
                gender: payload["gender"] as? String,
                dateOfBirth: payload["dateOfBirth"] as? String
            )
        ) { _ in }
    }

    private func actionResult(
        actionId: String,
        values: [String: Any]
    ) -> PlatformNativeSheetActionResult {
        PlatformNativeSheetActionResult(actionId: actionId, values: values)
    }

    private func actionResult(
        from payload: [String: Any]?
    ) -> PlatformNativeSheetActionResult? {
        guard let payload,
              let actionId = payload["actionId"] as? String
        else { return nil }
        return actionResult(
            actionId: actionId,
            values: payload["values"] as? [String: Any] ?? [:]
        )
    }

    private func presentResultSheet(
        _ configuration: NativeResultSheetConfiguration,
        result: @escaping PendingActionResult
    ) {
        if pendingResultSheetResult != nil {
            result(.failure(PigeonError(
                code: "ALREADY_PRESENTING",
                message: "A native result sheet is already open",
                details: nil
            )))
            return
        }

        activeSheetMode = .resultSheet
        self.configuration = nil
        detailPayloads = configuration.details
        resultSheetValues = configuration.initialValues
        resultSheetIsConfirmation = configuration.root.id == "confirmation-dialog"
        pendingResultSheetResult = result

        let navigation = NativeSheetNavigationController(
            rootViewController: makeDetailController(detail: configuration.root)
        )
        if !present(
            navigation,
            initialDetent: .large,
            maxHeightFraction: configuration.root.maxHeightFraction
        ) {
            let pending = pendingResultSheetResult
            pendingResultSheetResult = nil
            resultSheetValues = [:]
            detailPayloads = [:]
            activeSheetMode = .profileMenu
            pending?(.failure(PigeonError(
                code: "PRESENTATION_FAILED",
                message: "Unable to present native result sheet",
                details: nil
            )))
        }
    }

    /// Settings on iPad: the root list beside the page it opened.
    private func makeSettingsColumns(
        root: NativeProfileMenuTableViewController
    ) -> NativeSettingsColumnsController {
        let columns = NativeSettingsColumnsController(root: root)
        columns.makePage = { [weak self] id in
            guard let self, let detail = self.detailPayloads[id] else { return nil }
            return self.makeDetailController(detail: detail)
        }
        columns.defaultRootId = { [weak root, weak self] in
            guard let root, let self else { return nil }
            return root.firstRowId { item in
                self.detailPayloads[item.id] != nil
                    && !item.dismissOnSelect
                    && item.kind != "searchablePicker"
                    && item.url == nil
            }
        }
        columns.onPageLeft = { [weak self] controller in
            if let page = controller as? NativeDetailTableViewController {
                self?.notifyDetailLeft(page)
            }
        }
        columns.onSelectionChanged = { [weak root] id in
            root?.selectedRowId = id
        }
        columns.onColumnsChanged = { [weak root] twoColumns in
            root?.closesFromLeadingEdge = twoColumns
        }
        return columns
    }

    private func makeDetailController(detail: NativeSheetDetail) -> NativeDetailTableViewController {
        NativeDetailTableViewController(
            detail: detail,
            canNavigate: { [weak self] item in
                self?.detailPayloads[item.id] != nil
            },
            onSelect: { [weak self] item in self?.handleCurrentSheetSelection(item) },
            onControlChanged: { [weak self] item, value in
                self?.handleCurrentSheetControlChanged(item, value: value)
            },
            onReorder: { [weak self] actionId, ids in
                self?.sendControlChanged(id: actionId, value: ids)
            },
            onConfirmAction: { [weak self] actionId in
                self?.handleCurrentSheetConfirmAction(actionId)
            },
            onClose: { [weak self] in self?.closeActiveSheet() }
        )
    }

    private func presentDetail(id: String) {
        guard let detail = detailPayloads[id] else { return }
        let controller = makeDetailController(detail: detail)

        if let navigation = activeNavigationController {
            navigation.pushViewController(controller, animated: true)
            return
        }

        let navigation = NativeSheetNavigationController(rootViewController: controller)
        _ = present(navigation, initialDetent: .large)
    }

    private func closeActiveSheet() {
        if activeSheetMode == .resultSheet {
            resolvePendingResultSheetAfterDismiss(nil)
            return
        }
        dismissActive()
    }

    private func handleCurrentSheetSelection(_ item: NativeSheetItem) {
        switch activeSheetMode {
        case .profileMenu:
            handleSelection(item)
        case .resultSheet:
            handleResultSheetSelection(item)
        }
    }

    private func handleCurrentSheetControlChanged(_ item: NativeSheetItem, value: Any?) {
        switch activeSheetMode {
        case .profileMenu:
            sendControlChanged(id: item.id, value: value)
        case .resultSheet:
            if let value {
                resultSheetValues[item.id] = value
            } else {
                resultSheetValues.removeValue(forKey: item.id)
            }
        }
    }

    private func handleCurrentSheetConfirmAction(_ actionId: String) {
        switch activeSheetMode {
        case .profileMenu:
            sendControlChanged(id: actionId, value: true)
        case .resultSheet:
            resolvePendingResultSheetAfterDismiss(
                actionResult(actionId: actionId, values: resultSheetValues)
            )
        }
    }

    private func presentInlineOptionsSelector(
        for item: NativeSheetItem,
        on chosenNavigation: UINavigationController? = nil
    ) {
        guard let navigation = chosenNavigation ?? activeNavigationController else { return }
        // A short list (five palettes) is read at a glance, so only a long
        // one (languages, voices) gets a search field.
        let configuration = NativeOptionsSelectorConfiguration(
            title: item.title,
            subtitle: item.subtitle,
            selectedOptionId: item.selectedOptionId,
            searchable: item.options.count > nativeInlinePickerSearchThreshold,
            options: item.options,
            filterAllLabel: item.filterAllLabel
        )
        let controller = NativeOptionsSelectorTableViewController(
            configuration: configuration,
            onSelect: { [weak self, weak navigation] optionId in
                guard let self else { return }
                self.handleCurrentSheetControlChanged(item, value: optionId)
                navigation?.popViewController(animated: true)
            },
            onClose: { [weak navigation] in
                navigation?.popViewController(animated: true)
            }
        )
        navigation.pushViewController(controller, animated: true)
    }

    private func handleResultSheetSelection(_ item: NativeSheetItem) {
        flushActiveSheetEditing()

        if item.kind == "searchablePicker" {
            presentInlineOptionsSelector(for: item)
            return
        }

        if item.destructive, !resultSheetIsConfirmation {
            presentDestructiveConfirm(for: item)
            return
        }

        if let url = item.url {
            if item.kind == "source",
               let presenter = activeNavigationController?.visibleViewController {
                presenter.present(SFSafariViewController(url: url), animated: true)
                return
            }
            UIApplication.shared.open(url)
            return
        }

        if detailPayloads[item.id] != nil {
            presentDetail(id: item.id)
            return
        }

        resolvePendingResultSheetAfterDismiss(
            actionResult(actionId: item.id, values: resultSheetValues)
        )
    }

    private func resolvePendingResultSheet(
        _ payload: PlatformNativeSheetActionResult?
    ) {
        if let pending = pendingResultSheetResult {
            pendingResultSheetResult = nil
            pending(.success(payload))
        }
    }

    private func resolvePendingResultSheetAfterDismiss(
        _ payload: PlatformNativeSheetActionResult?
    ) {
        guard let pending = pendingResultSheetResult else {
            dismissActive()
            return
        }

        pendingResultSheetResult = nil
        flushActiveSheetEditing()

        let controller = activeController
        let completion = { [weak self] in
            pending(.success(payload))
            self?.activeController = nil
            self?.presentationDelegate = nil
            self?.activeDetailTableController = nil
            self?.detailPayloads = [:]
            self?.resultSheetValues = [:]
            self?.activeSheetMode = .profileMenu
        }

        guard let controller else {
            completion()
            return
        }

        controller.dismiss(animated: true, completion: completion)
    }

    private func presentProfilePhotoEditor() {
        guard let configuration = configuration else { return }
        guard let presenter = activeNavigationController?.visibleViewController else { return }

        let controller = NativeProfilePhotoEditorViewController(
            profile: configuration.profile,
            copy: configuration.editProfileSheet,
            onCommit: { [weak self] payload in
                self?.sendEditProfileCommitted(payload)
            }
        )
        let navigation = NativeSheetNavigationController(rootViewController: controller)
        navigation.modalPresentationStyle = .pageSheet
        applySheetStyle(to: navigation, initialDetent: .large)
        presenter.present(navigation, animated: true)
    }

    private func presentProfileNameEditor() {
        guard let configuration = configuration else { return }
        guard let presenter = activeNavigationController?.visibleViewController else { return }

        let controller = NativeProfileNameEditorViewController(
            profile: configuration.profile,
            copy: configuration.editProfileSheet,
            onCommit: { [weak self] payload in
                self?.sendEditProfileCommitted(payload)
            }
        )
        let navigation = NativeSheetNavigationController(rootViewController: controller)
        navigation.modalPresentationStyle = .pageSheet
        applySheetStyle(to: navigation, initialDetent: .large)
        presenter.present(navigation, animated: true)
    }

    private func presentProfileAboutEditor() {
        guard let configuration = configuration else { return }
        guard let presenter = activeNavigationController?.visibleViewController else { return }

        let controller = NativeProfileAboutEditorViewController(
            profile: configuration.profile,
            copy: configuration.editProfileSheet,
            onCommit: { [weak self] payload in
                self?.sendEditProfileCommitted(payload)
            }
        )
        let navigation = NativeSheetNavigationController(rootViewController: controller)
        navigation.modalPresentationStyle = .pageSheet
        applySheetStyle(to: navigation, initialDetent: .large)
        presenter.present(navigation, animated: true)
    }

    private func presentProfileDetailsEditor() {
        guard let configuration = configuration else { return }
        guard let presenter = activeNavigationController?.visibleViewController else { return }

        let controller = NativeProfileDetailsEditorViewController(
            profile: configuration.profile,
            copy: configuration.editProfileSheet,
            onCommit: { [weak self] payload in
                self?.sendEditProfileCommitted(payload)
            }
        )
        let navigation = NativeSheetNavigationController(rootViewController: controller)
        navigation.modalPresentationStyle = .pageSheet
        applySheetStyle(to: navigation, initialDetent: .large)
        presenter.present(navigation, animated: true)
    }

    private func present(
        _ controller: UIViewController,
        initialDetent: UISheetPresentationController.Detent.Identifier? = nil,
        maxHeightFraction: CGFloat? = nil,
        configureSheet: ((UISheetPresentationController) -> Void)? = nil
    ) -> Bool {
        guard let presenter = topViewController() else { return false }
        activeController = controller
        presentationDelegate = NativeSheetPresentationDelegate(
            onWillDismiss: { [weak self] in
                self?.flushActiveSheetEditing()
            },
            // Swiped away with unsaved changes on any of its pages, the
            // sheet stays and asks first.
            shouldDismiss: { [weak self] in
                (self?.activeController as? NativeSheetCloseGuarding)?
                    .guardingClosePage == nil
            },
            onAttemptToDismiss: { [weak self] in
                guard let navigation = self?.activeController
                    as? NativeSheetCloseGuarding,
                    let guarding = navigation.guardingClosePage
                else { return }
                guarding.page.askBeforeLeaving(always: guarding.always) { [weak self] in
                    navigation.dropUnsavedChanges()
                    self?.dismissActive()
                }
            },
            onDismiss: { [weak self] in
                if let pending = self?.pendingModelSelectorResult {
                    self?.pendingModelSelectorResult = nil
                    pending(.success(nil))
                }
                if let pending = self?.pendingOptionsSelectorResult {
                    self?.pendingOptionsSelectorResult = nil
                    pending(.success(nil))
                }
                if let pending = self?.pendingDatePickerResult {
                    self?.pendingDatePickerResult = nil
                    pending(.success(nil))
                }
                if let pending = self?.pendingTextEditorResult {
                    self?.pendingTextEditorResult = nil
                    pending(.success(self?.actionResult(
                        from: self?.activeTextEditorController?.resultPayload(
                            actionId: self?.activeTextEditorController?.closeActionId ?? "close"
                        )
                    )))
                }
                if let pending = self?.pendingResultSheetResult {
                    self?.pendingResultSheetResult = nil
                    pending(.success(nil))
                }
                self?.activeController = nil
                self?.presentationDelegate = nil
                self?.activeTextEditorController = nil
                self?.activeDetailTableController = nil
                self?.activeProfileMenuController = nil
                self?.activeModelSelectorController = nil
                self?.activeModelSelectorPresentationId = nil
                self?.detailPayloads = [:]
                self?.resultSheetValues = [:]
                let shouldNotifyDismiss = self?.activeSheetMode == .profileMenu
                self?.activeSheetMode = .profileMenu
                if shouldNotifyDismiss == true {
                    self?.flutterApi?.onDismissed { _ in }
                }
            }
        )

        if let columns = controller as? NativeSettingsColumnsController {
            // Two columns need more room than a page sheet: a form sheet as
            // large as the window allows, which UIKit turns into a page
            // sheet itself when the window is narrow (Slide Over).
            columns.modalPresentationStyle = .formSheet
            columns.sizeToFit(presenter.view.bounds.size)
        } else {
            controller.modalPresentationStyle = .pageSheet
        }
        controller.presentationController?.delegate = presentationDelegate
        if !(controller is NativeSettingsColumnsController) {
            applySheetStyle(
                to: controller,
                initialDetent: initialDetent,
                maxHeightFraction: maxHeightFraction
            )
        }
        if let configureSheet, let sheet = controller.sheetPresentationController {
            configureSheet(sheet)
        }
        presenter.present(controller, animated: true)
        // UIKit refuses a presentation it cannot make (the presenter is
        // already presenting, or is mid-transition) with only a console
        // warning. Say so, so the caller's future fails instead of waiting
        // for a sheet that never appears.
        guard controller.presentingViewController != nil else {
            if activeController === controller {
                activeController = nil
                presentationDelegate = nil
            }
            return false
        }
        return true
    }

    private func presentModelSelector(
        _ configuration: NativeModelSelectorConfiguration,
        result: @escaping PendingStringResult
    ) {
        if pendingModelSelectorResult != nil {
            result(.failure(PigeonError(
                code: "ALREADY_PRESENTING",
                message: "A native model selector is already open",
                details: nil
            )))
            return
        }

        activeSheetMode = .resultSheet
        pendingModelSelectorResult = result
        let controller = NativeModelSelectorTableViewController(
            configuration: configuration,
            onSelect: { [weak self] modelId in
                guard let self else { return }
                self.completeModelSelector(with: modelId)
            },
            onTogglePin: { [weak self] modelId in
                guard let self else { return }
                self.flutterApi?.onModelPinToggled(
                    event: PlatformNativeSheetModelPinToggledEvent(modelId: modelId)
                ) { _ in }
            },
            onEffortChanged: { [weak self] value in
                self?.flutterApi?.onReasoningEffortChanged(
                    event: PlatformNativeSheetReasoningEffortChangedEvent(value: value)
                ) { _ in }
            },
            onModelControlChanged: { [weak self] key, value in
                self?.flutterApi?.onModelControlChanged(
                    event: PlatformNativeSheetModelControlChangedEvent(key: key, value: value)
                ) { _ in }
            },
            onClose: { [weak self] in
                guard let self else { return }
                self.completeModelSelector(with: nil)
            }
        )
        activeModelSelectorController = controller
        activeModelSelectorPresentationId = configuration.presentationId
        let navigation = NativeSheetNavigationController(rootViewController: controller)
        // A short list opens in a sheet that ends just under its last row,
        // with no taller size to drag it to: a larger one would only add
        // empty space. A long one opens tall, with search.
        let fittedDetent = UISheetPresentationController.Detent.Identifier(
            "conduit.modelSelectorFitted"
        )
        let configureSheet: ((UISheetPresentationController) -> Void)? =
            controller.listsAllModelsInline
            ? { [weak controller] sheet in
                sheet.detents = [
                    .custom(identifier: fittedDetent) { context in
                        let fitted = controller?.fittedDetentHeight
                            ?? context.maximumDetentValue * 0.5
                        let value = min(fitted, context.maximumDetentValue)
                        controller?.resolvedDetentHeight = value
                        return value
                    },
                ]
                sheet.selectedDetentIdentifier = fittedDetent
                sheet.prefersScrollingExpandsWhenScrolledToEdge = false
            }
            : nil

        if !present(
            navigation,
            initialDetent: .large,
            configureSheet: configureSheet
        ) {
            pendingModelSelectorResult = nil
            activeModelSelectorController = nil
            activeModelSelectorPresentationId = nil
            activeSheetMode = .profileMenu
            result(.failure(PigeonError(
                code: "PRESENTATION_FAILED",
                message: "Unable to present native model selector",
                details: nil
            )))
        }
    }

    private func completeModelSelector(with value: String?) {
        let pending = pendingModelSelectorResult
        pendingModelSelectorResult = nil
        flushActiveSheetEditing()
        activeController?.dismiss(animated: true)
        activeController = nil
        presentationDelegate = nil
        activeDetailTableController = nil
        activeModelSelectorController = nil
        activeModelSelectorPresentationId = nil
        detailPayloads = [:]
        resultSheetValues = [:]
        activeSheetMode = .profileMenu
        pending?(.success(value))
    }

    private func presentOptionsSelector(
        _ configuration: NativeOptionsSelectorConfiguration,
        result: @escaping PendingStringResult
    ) {
        if pendingOptionsSelectorResult != nil {
            result(.failure(PigeonError(
                code: "ALREADY_PRESENTING",
                message: "A native options selector is already open",
                details: nil
            )))
            return
        }

        activeSheetMode = .resultSheet
        pendingOptionsSelectorResult = result
        let controller = NativeOptionsSelectorTableViewController(
            configuration: configuration,
            onSelect: { [weak self] optionId in
                guard let self else { return }
                let pending = self.pendingOptionsSelectorResult
                self.pendingOptionsSelectorResult = nil
                self.activeController?.dismiss(animated: true)
                self.activeController = nil
                self.presentationDelegate = nil
                self.activeDetailTableController = nil
                self.detailPayloads = [:]
                self.resultSheetValues = [:]
                self.activeSheetMode = .profileMenu
                pending?(.success(optionId))
            },
            onClose: { [weak self] in
                guard let self else { return }
                let pending = self.pendingOptionsSelectorResult
                self.pendingOptionsSelectorResult = nil
                self.dismissActive()
                pending?(.success(nil))
            }
        )
        let navigation = NativeSheetNavigationController(rootViewController: controller)
        if !present(navigation, initialDetent: .large) {
            pendingOptionsSelectorResult = nil
            activeSheetMode = .profileMenu
            result(.failure(PigeonError(
                code: "PRESENTATION_FAILED",
                message: "Unable to present native options selector",
                details: nil
            )))
        }
    }

    private func presentDatePicker(
        _ configuration: NativeDatePickerConfiguration,
        result: @escaping PendingStringResult
    ) {
        if pendingDatePickerResult != nil {
            result(.failure(PigeonError(
                code: "ALREADY_PRESENTING",
                message: "A native date picker is already open",
                details: nil
            )))
            return
        }

        activeSheetMode = .resultSheet
        // Held like the other pickers' results, so swiping the sheet away
        // answers nil instead of leaving the call waiting forever.
        pendingDatePickerResult = result
        let controller = NativeDatePickerViewController(
            configuration: configuration,
            onConfirm: { [weak self] date in
                guard let self else { return }
                let pending = self.pendingDatePickerResult
                self.pendingDatePickerResult = nil
                pending?(.success(nativeSheetFormatDate(date)))
                self.dismissActive()
            },
            onClose: { [weak self] in
                self?.dismissActive()
            }
        )
        let navigation = NativeSheetNavigationController(rootViewController: controller)
        if !present(navigation, initialDetent: .large) {
            pendingDatePickerResult = nil
            activeSheetMode = .profileMenu
            result(.failure(PigeonError(
                code: "PRESENTATION_FAILED",
                message: "Unable to present native date picker",
                details: nil
            )))
        }
    }

    private func presentTextEditor(
        _ configuration: NativeTextEditorConfiguration,
        result: @escaping PendingActionResult
    ) {
        if pendingTextEditorResult != nil {
            result(.failure(PigeonError(
                code: "ALREADY_PRESENTING",
                message: "A native text editor sheet is already open",
                details: nil
            )))
            return
        }

        activeSheetMode = .resultSheet
        pendingTextEditorResult = result
        let controller = NativeTextEditorViewController(
            configuration: configuration,
            onChange: { [weak self] value in
                guard configuration.emitChanges else { return }
                self?.sendControlChanged(id: configuration.valueId, value: value)
            },
            onClose: { [weak self] in
                self?.resolvePendingTextEditorAfterDismiss(
                    actionId: configuration.closeActionId
                )
            },
            onSend: { [weak self] in
                self?.resolvePendingTextEditorAfterDismiss(
                    actionId: configuration.sendActionId
                )
            }
        )
        activeTextEditorController = controller
        let navigation = NativeSheetNavigationController(rootViewController: controller)
        if present(navigation, initialDetent: .large) {
            navigation.sheetPresentationController?.detents = [.large()]
            controller.focusEditor()
            return
        }

        pendingTextEditorResult = nil
        activeTextEditorController = nil
        activeSheetMode = .profileMenu
        result(.failure(PigeonError(
            code: "PRESENTATION_FAILED",
            message: "Unable to present native text editor",
            details: nil
        )))
    }

    private func resolvePendingTextEditorAfterDismiss(actionId: String) {
        guard let pending = pendingTextEditorResult else {
            dismissActive()
            return
        }

        pendingTextEditorResult = nil
        flushActiveSheetEditing()
        let payload = actionResult(
            from: activeTextEditorController?.resultPayload(actionId: actionId)
        )
        let controller = activeController
        let completion = { [weak self] in
            pending(.success(payload))
            self?.activeController = nil
            self?.presentationDelegate = nil
            self?.activeTextEditorController = nil
            self?.activeDetailTableController = nil
            self?.detailPayloads = [:]
            self?.resultSheetValues = [:]
            self?.activeSheetMode = .profileMenu
        }

        guard let controller else {
            completion()
            return
        }

        controller.dismiss(animated: true, completion: completion)
    }

    private func applySheetStyle(
        to controller: UIViewController,
        initialDetent: UISheetPresentationController.Detent.Identifier? = nil,
        maxHeightFraction: CGFloat? = nil
    ) {
        guard let sheet = controller.sheetPresentationController else { return }
        if let fraction = maxHeightFraction, fraction > 0, fraction <= 1 {
            let cappedId = UISheetPresentationController.Detent.Identifier("conduit.sheetMaxHeightFraction")
            let cappedDetent = UISheetPresentationController.Detent.custom(identifier: cappedId) { context in
                max(context.maximumDetentValue * fraction, 1)
            }
            sheet.detents = [cappedDetent]
            sheet.selectedDetentIdentifier = cappedId
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        } else {
            sheet.detents = [.medium(), .large()]
            if let initialDetent = initialDetent {
                sheet.selectedDetentIdentifier = initialDetent
            }
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
        }
        sheet.prefersGrabberVisible = true
        sheet.prefersEdgeAttachedInCompactHeight = true
        sheet.widthFollowsPreferredContentSizeWhenEdgeAttached = true
    }

    private func handleSelection(
        _ item: NativeSheetItem,
        confirmed: Bool = false,
        fromRoot: Bool = false
    ) {
        // A root row's picker opens in the root's own column, so the page
        // beside it stays.
        let rootColumns = fromRoot ? activeSettingsColumns : nil
        if item.kind == "searchablePicker" {
            presentInlineOptionsSelector(
                for: item,
                on: rootColumns?.isExpanded == true ? rootColumns?.sidebar : nil
            )
            return
        }

        if item.id == "sign-out" {
            presentSignOutOptions(for: item)
            return
        }

        if !confirmed, let message = item.confirmMessage, !message.isEmpty {
            presentConfirmation(for: item, message: message) { [weak self] in
                self?.handleSelection(item, confirmed: true, fromRoot: fromRoot)
            }
            return
        }

        if item.dismissOnSelect {
            let actionId = (item.actionId?.isEmpty == false ? item.actionId : nil) ?? item.id
            let actionValue = item.actionValue ?? item.value ?? true
            if nativeSheetSelectionWaitsForDismiss(actionId: actionId) {
                dismissActive { [weak self] in
                    self?.sendControlChanged(id: actionId, value: actionValue)
                }
            } else {
                // The Flutter page opens under the sheet as it slides away,
                // instead of appearing only after the sheet has gone.
                dismissActive()
                sendControlChanged(id: actionId, value: actionValue)
            }
            return
        }

        switch item.id {
        case "profile-photo":
            presentProfilePhotoEditor()
            return
        case "profile-name":
            presentProfileNameEditor()
            return
        case "profile-about":
            presentProfileAboutEditor()
            return
        case "profile-details":
            presentProfileDetailsEditor()
            return
        default:
            break
        }

        if item.destructive,
           item.id == "memory-clear-all" || item.id.hasPrefix("memory-delete:") {
            presentDestructiveConfirm(for: item)
            return
        }

        if let url = item.url {
            UIApplication.shared.open(url)
            return
        }

        if detailPayloads[item.id] != nil {
            if let columns = rootColumns {
                // In two columns the page fills the second one; in one, it
                // is pushed as on iPhone, and shown beside the root once
                // there is room.
                if columns.isExpanded {
                    columns.showRootPage(item.id)
                    return
                }
                columns.noteRootPageOpened(item.id)
            }
            presentDetail(id: item.id)
            return
        }

        sendControlChanged(id: item.id, value: item.value ?? true)
    }

    /// Asks [message] before the row acts, the row's title being the answer
    /// that goes ahead, in red when the row is destructive.
    private func presentConfirmation(
        for item: NativeSheetItem,
        message: String,
        onConfirm: @escaping () -> Void
    ) {
        guard let presenter = activeNavigationController?.visibleViewController else {
            onConfirm()
            return
        }
        let alert = UIAlertController(
            title: item.title,
            message: message,
            preferredStyle: .alert
        )
        let cancelTitle = configuration?.editProfileSheet.cancelLabel
            ?? nativeLocalized("native.cancel", "Cancel")
        alert.addAction(UIAlertAction(title: cancelTitle, style: .cancel))
        alert.addAction(UIAlertAction(
            title: item.title,
            style: item.destructive ? .destructive : .default
        ) { _ in onConfirm() })
        presenter.present(alert, animated: true)
    }

    private func presentSignOutOptions(for item: NativeSheetItem) {
        guard let presenter = activeNavigationController?.visibleViewController else {
            return
        }
        let option = item.options.first
        let controller = NativeSignOutOptionsViewController(
            title: item.title,
            message: item.placeholder ?? item.subtitle,
            optionTitle: option?.label
                ?? nativeLocalized("native.keepServerDetails", "Keep server details"),
            optionSubtitle: option?.subtitle,
            cancelTitle: configuration?.editProfileSheet.cancelLabel
                ?? nativeLocalized("native.cancel", "Cancel"),
            confirmTitle: item.title,
            onConfirm: { [weak self] keepServerDetails in
                self?.dismissActive { [weak self] in
                    self?.sendControlChanged(
                        id: item.id,
                        value: keepServerDetails
                    )
                }
            }
        )
        let navigation = NativeSheetNavigationController(
            rootViewController: controller
        )
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [.medium()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        presenter.present(navigation, animated: true)
    }

    private func presentDestructiveConfirm(for item: NativeSheetItem) {
        guard let presenter = activeNavigationController?.visibleViewController else {
            switch activeSheetMode {
            case .profileMenu:
                sendControlChanged(id: item.id, value: true)
            case .resultSheet:
                resolvePendingResultSheetAfterDismiss(
                    actionResult(actionId: item.id, values: resultSheetValues)
                )
            }
            return
        }

        let alert = UIAlertController(
            title: item.title,
            message: item.subtitle,
            preferredStyle: .alert
        )
        let cancelTitle = configuration?.editProfileSheet.cancelLabel ?? nativeLocalized("native.cancel", "Cancel")
        alert.addAction(UIAlertAction(title: cancelTitle, style: .cancel))
        alert.addAction(UIAlertAction(title: item.title, style: .destructive) { [weak self] _ in
            guard let self else { return }
            switch self.activeSheetMode {
            case .profileMenu:
                self.sendControlChanged(id: item.id, value: true)
            case .resultSheet:
                self.resolvePendingResultSheetAfterDismiss(
                    self.actionResult(
                        actionId: item.id,
                        values: self.resultSheetValues
                    )
                )
            }
        })
        presenter.present(alert, animated: true)
    }

    private func flushActiveSheetEditing() {
        activeController?.view.endEditing(true)
        activeNavigationController?.view.endEditing(true)
    }

    /// Settings's own Close: beside a page holding unsaved changes (two
    /// columns), that page asks first, as a swipe down does.
    private func closeSettingsAsking() {
        guard let sheet = activeController as? NativeSheetCloseGuarding,
              let guarding = sheet.guardingClosePage
        else {
            dismissActive()
            return
        }
        guarding.page.askBeforeLeaving(always: guarding.always) { [weak self] in
            sheet.dropUnsavedChanges()
            self?.dismissActive()
        }
    }

    private func dismissActive(completion: (() -> Void)? = nil) {
        flushActiveSheetEditing()
        let controller = activeController
        // Closed from Dart, or after its discard question, Settings tells
        // Flutter as a swipe does: UIKit reports only a swipe, and the
        // presentation delegate goes below.
        let notifyDismiss = controller != nil && activeSheetMode == .profileMenu
        let presentation = settingsPresentations
        // Told once the sheet has gone, so Dart can present what comes next
        // (a sign-out question) rather than over a sheet still leaving --
        // unless Settings has opened again since.
        controller?.dismiss(animated: true) { [weak self] in
            completion?()
            if notifyDismiss, let self, self.settingsPresentations == presentation {
                self.flutterApi?.onDismissed { _ in }
            }
        }
        if controller == nil {
            completion?()
        }
        activeController = nil
        presentationDelegate = nil
        activeDetailTableController = nil
        activeProfileMenuController = nil
        activeModelSelectorController = nil
        activeModelSelectorPresentationId = nil
        detailPayloads = [:]
        resultSheetValues = [:]
        if let pending = pendingModelSelectorResult {
            pendingModelSelectorResult = nil
            pending(.success(nil))
        }
        if let pending = pendingOptionsSelectorResult {
            pendingOptionsSelectorResult = nil
            pending(.success(nil))
        }
        if let pending = pendingDatePickerResult {
            pendingDatePickerResult = nil
            pending(.success(nil))
        }
        if let pending = pendingTextEditorResult {
            pendingTextEditorResult = nil
            pending(.success(actionResult(
                from: activeTextEditorController?.resultPayload(
                    actionId: activeTextEditorController?.closeActionId ?? "close"
                )
            )))
        }
        if let pending = pendingResultSheetResult {
            pendingResultSheetResult = nil
            pending(.success(nil))
        }
        activeTextEditorController = nil
        activeSheetMode = .profileMenu
    }

    /// The column pages are pushed into: the only one, or the second of
    /// Settings's two columns on iPad.
    private var activeNavigationController: UINavigationController? {
        if let columns = activeSettingsColumns { return columns.pageNavigation }
        return activeController as? UINavigationController
    }

    /// Settings in two columns, on iPad.
    private var activeSettingsColumns: NativeSettingsColumnsController? {
        activeController as? NativeSettingsColumnsController
    }

    private func topViewController() -> UIViewController? {
        topViewController(from: host?.presentingViewController)
    }

    private func topViewController(from root: UIViewController?) -> UIViewController? {
        if let navigation = root as? UINavigationController {
            return topViewController(from: navigation.visibleViewController)
        }
        if let tab = root as? UITabBarController {
            return topViewController(from: tab.selectedViewController)
        }
        if let presented = root?.presentedViewController {
            return topViewController(from: presented)
        }
        return root
    }

    fileprivate func markDetailVisible(_ controller: NativeDetailTableViewController) {
        activeDetailTableController = controller
        guard activeSheetMode == .profileMenu else { return }
        // Carried between Settings's columns, the page was already showing:
        // this is no new visit, which would start its drafts over.
        if activeSettingsColumns?.takeMoved(controller) == true { return }
        flutterApi?.onDetailAppeared(
            event: PlatformNativeSheetDetailAppearedEvent(
                detailId: controller.detailId
            )
        ) { _ in }
    }

    /// Page [controller] is gone: popped, or its sheet closed. Moved between
    /// Settings's two columns, or replaced there (told separately), it is
    /// not.
    fileprivate func markDetailLeft(_ controller: NativeDetailTableViewController) {
        // Settings closing leaves every page, wherever it was.
        if let columns = activeSettingsColumns,
           !columns.isBeingDismissed,
           columns.presentingViewController != nil,
           columns.isRelocating || columns.holds(controller) {
            return
        }
        notifyDetailLeft(controller)
    }

    private func notifyDetailLeft(_ controller: NativeDetailTableViewController) {
        guard activeSheetMode == .profileMenu else { return }
        flutterApi?.onDetailLeft(
            event: PlatformNativeSheetDetailAppearedEvent(
                detailId: controller.detailId
            )
        ) { _ in }
    }
}

// MARK: - Edit profile helpers (Flutter account_settings_page parity)

private func nativeExtractInitials(from name: String) -> String {
    let parts = name
        .components(separatedBy: .whitespacesAndNewlines)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    if parts.isEmpty { return "U" }
    if parts.count == 1 {
        let w = parts[0]
        return String(w.prefix(w.count >= 2 ? 2 : 1)).uppercased()
    }
    let a = parts[0].first!
    let b = parts[1].first!
    return "\(a)\(b)".uppercased()
}

private func nativeAvatarAccentColor(seed: String) -> UIColor {
    let normalized = seed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var hash: UInt32 = 5381
    for byte in normalized.utf8 {
        hash = ((hash << 5) &+ hash) &+ UInt32(byte)
    }
    let hue = CGFloat(hash % 360) / 360.0
    return UIColor(hue: hue, saturation: 0.55, brightness: 0.52, alpha: 1)
}

private func nativeInitialsAvatarUIImage(name: String, diameter: CGFloat = 250) -> UIImage? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let seed = trimmed.isEmpty ? "user" : trimmed
    let initials = nativeExtractInitials(from: trimmed.isEmpty ? "User" : trimmed)
    let fill = nativeAvatarAccentColor(seed: seed)
    let size = CGSize(width: diameter, height: diameter)
    let renderer = UIGraphicsImageRenderer(size: size)
    return renderer.image { ctx in
        let rect = CGRect(origin: .zero, size: size)
        ctx.cgContext.addEllipse(in: rect)
        ctx.cgContext.setFillColor(fill.cgColor)
        ctx.cgContext.fillPath()

        let fontSize = diameter * 0.35
        let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white,
            .paragraphStyle: paragraph,
        ]
        let text = NSString(string: initials)
        let bounds = text.boundingRect(
            with: size,
            options: [.usesLineFragmentOrigin],
            attributes: attrs,
            context: nil
        )
        let drawRect = CGRect(
            x: (diameter - bounds.width) / 2,
            y: (diameter - bounds.height) / 2,
            width: bounds.width,
            height: bounds.height
        )
        text.draw(in: drawRect, withAttributes: attrs)
    }
}

/// [initials] on a neutral grey disc, as iOS draws a contact without a
/// photo and as the sidebar's profile button does: grey in both appearances,
/// never a hue. The greys are dark enough that the white initials reach
/// 4.5:1 across the whole gradient (SidebarMonogramColors in Dart matches).
/// For display only; an avatar saved to the server is drawn by
/// `nativeInitialsAvatarUIImage`, which Open WebUI's own clients match.
func nativeMonogramUIImage(initials: String, diameter: CGFloat) -> UIImage {
    let isDark = NativeSheetTheme.shared.isDark
    let top = isDark
        ? UIColor(red: 0x6A / 255, green: 0x6A / 255, blue: 0x6F / 255, alpha: 1)
        : UIColor(red: 0x73 / 255, green: 0x73 / 255, blue: 0x78 / 255, alpha: 1)
    let bottom = isDark
        ? UIColor(red: 0x4E / 255, green: 0x4E / 255, blue: 0x53 / 255, alpha: 1)
        : UIColor(red: 0x5A / 255, green: 0x5A / 255, blue: 0x5F / 255, alpha: 1)
    let size = CGSize(width: diameter, height: diameter)
    return UIGraphicsImageRenderer(size: size).image { ctx in
        let rect = CGRect(origin: .zero, size: size)
        ctx.cgContext.addEllipse(in: rect)
        ctx.cgContext.clip()
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [top.cgColor, bottom.cgColor] as CFArray,
            locations: [0, 1]
        ) {
            ctx.cgContext.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.midX, y: rect.minY),
                end: CGPoint(x: rect.midX, y: rect.maxY),
                options: []
            )
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: diameter * 0.4, weight: .semibold),
            .foregroundColor: UIColor.white,
            .kern: diameter * 0.01,
        ]
        let text = NSString(string: initials)
        let bounds = text.size(withAttributes: attrs)
        text.draw(
            at: CGPoint(
                x: (diameter - bounds.width) / 2,
                y: (diameter - bounds.height) / 2
            ),
            withAttributes: attrs
        )
    }
}

private func nativeInitialsAvatarDataUrl(name: String, diameter: CGFloat = 250) -> String? {
    guard let image = nativeInitialsAvatarUIImage(name: name, diameter: diameter) else { return nil }
    guard let data = image.pngData() else { return nil }
    return "data:image/png;base64," + data.base64EncodedString()
}

private func nativeFormatBirthDateIso(_ date: Date) -> String {
    let cal = Calendar(identifier: .gregorian)
    let c = cal.dateComponents([.year, .month, .day], from: date)
    guard let y = c.year, let m = c.month, let d = c.day else { return "" }
    return String(format: "%04d-%02d-%02d", y, m, d)
}

private func nativeParseBirthDateIso(_ raw: String) -> Date? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return nil }
    let parts = trimmed.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    var dc = DateComponents()
    dc.year = parts[0]
    dc.month = parts[1]
    dc.day = parts[2]
    return Calendar(identifier: .gregorian).date(from: dc)
}

private func nativeProfileCommitPayload(
    profile: NativeSheetProfile,
    name: String? = nil,
    profileImageUrl: String? = nil,
    bio: String? = nil,
    gender: String? = nil,
    dateOfBirth: String? = nil
) -> [String: Any] {
    [
        "name": name ?? profile.displayName,
        "profileImageUrl": profileImageUrl ?? profile.savedProfileImageUrl ?? "",
        "bio": bio ?? profile.bio,
        "gender": gender ?? profile.gender,
        "dateOfBirth": dateOfBirth ?? profile.dateOfBirth ?? "",
    ]
}

final class NativeAvatarSelectionGeneration {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    func begin() -> UInt64 {
        lock.lock()
        generation &+= 1
        let value = generation
        lock.unlock()
        return value
    }

    func invalidate() {
        lock.lock()
        generation &+= 1
        lock.unlock()
    }

    func isCurrent(_ value: UInt64) -> Bool {
        lock.lock()
        let current = generation == value
        lock.unlock()
        return current
    }
}

private final class NativeProfilePhotoEditorViewController: UIViewController, PHPickerViewControllerDelegate {
    private enum AvatarIntent {
        case unchanged
        case pickedJPEG(Data)
        case initialsGenerated
        case removed
    }

    private let profile: NativeSheetProfile
    private let copy: NativeEditProfileSheetCopy
    private let onCommit: ([String: Any]) -> Void
    private let avatarView: NativeAvatarView
    private let clearButton = UIButton(type: .system)
    private let avatarSelectionGeneration = NativeAvatarSelectionGeneration()
    private var pendingPhotoGeneration: UInt64?
    private var avatarIntent: AvatarIntent = .unchanged {
        didSet { updateSetButton() }
    }

    init(
        profile: NativeSheetProfile,
        copy: NativeEditProfileSheetCopy,
        onCommit: @escaping ([String: Any]) -> Void
    ) {
        self.profile = profile
        self.copy = copy
        self.onCommit = onCommit
        self.avatarView = NativeAvatarView(profile: profile, diameter: 136)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = NativeSheetTheme.shared.background
        navigationItem.title = nativeLocalized("native.editPhoto", "Edit Photo")
        navigationItem.leftBarButtonItem = iconBarButton(
            systemName: "xmark",
            label: nativeLocalized("native.cancel", "Cancel"),
            action: UIAction { [weak self] _ in self?.cancelTapped() }
        )
        navigationItem.rightBarButtonItem = iconBarButton(
            systemName: "checkmark",
            style: .done,
            action: UIAction { [weak self] _ in self?.saveTapped() }
        )
        updateSetButton()

        let avatarWrap = UIView()
        avatarWrap.translatesAutoresizingMaskIntoConstraints = false
        avatarWrap.addSubview(avatarView)
        avatarWrap.addSubview(clearButton)

        var clearConfiguration = UIButton.Configuration.filled()
        clearConfiguration.image = UIImage(systemName: "xmark")
        clearConfiguration.cornerStyle = .capsule
        clearConfiguration.baseBackgroundColor = NativeSheetTheme.shared.surface
        clearConfiguration.baseForegroundColor = NativeSheetTheme.shared.secondaryForeground
        clearButton.configuration = clearConfiguration
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.addAction(UIAction { [weak self] _ in self?.removeAvatarTapped() }, for: .touchUpInside)
        clearButton.accessibilityLabel = copy.removeAvatarLabel

        let photoButton = makeActionButton(title: nativeLocalized("native.photo", "Photo"), symbol: "photo.on.rectangle") { [weak self] in
            self?.presentPhotoPicker()
        }
        let initialsButton = makeActionButton(title: nativeLocalized("native.initials", "Initials"), symbol: "textformat.abc") { [weak self] in
            self?.useInitialsTapped()
        }

        let actionStack = UIStackView(arrangedSubviews: [photoButton, initialsButton])
        actionStack.axis = .horizontal
        actionStack.distribution = .fillEqually
        actionStack.spacing = 12

        let stack = UIStackView(arrangedSubviews: [avatarWrap, actionStack])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 28
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            avatarView.centerXAnchor.constraint(equalTo: avatarWrap.centerXAnchor),
            avatarView.topAnchor.constraint(equalTo: avatarWrap.topAnchor, constant: 24),
            avatarView.bottomAnchor.constraint(equalTo: avatarWrap.bottomAnchor),
            clearButton.widthAnchor.constraint(equalToConstant: 32),
            clearButton.heightAnchor.constraint(equalToConstant: 32),
            clearButton.trailingAnchor.constraint(equalTo: avatarView.trailingAnchor, constant: -4),
            clearButton.topAnchor.constraint(equalTo: avatarView.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
        ])
    }

    private func makeActionButton(
        title: String,
        symbol: String,
        handler: @escaping () -> Void
    ) -> UIButton {
        var configuration = UIButton.Configuration.gray()
        configuration.title = title
        configuration.image = UIImage(systemName: symbol)
        configuration.imagePlacement = .top
        configuration.imagePadding = 6
        configuration.cornerStyle = .medium
        let button = UIButton(configuration: configuration)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.titleLabel?.numberOfLines = 2
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 76).isActive = true
        button.addAction(UIAction { _ in
            NativeSheetHaptics.selection()
            handler()
        }, for: .touchUpInside)
        return button
    }

    private func updateSetButton() {
        navigationItem.rightBarButtonItem?.isEnabled = {
            if case .unchanged = avatarIntent { return false }
            return true
        }()
    }

    @objc private func cancelTapped() {
        invalidatePendingPhotoSelection()
        dismiss(animated: true)
    }

    @objc private func saveTapped() {
        invalidatePendingPhotoSelection()
        let imageUrl: String
        switch avatarIntent {
        case .unchanged:
            return
        case .pickedJPEG(let data):
            imageUrl = "data:image/jpeg;base64," + data.base64EncodedString()
        case .initialsGenerated:
            imageUrl = nativeInitialsAvatarDataUrl(name: profile.displayName) ?? ""
        case .removed:
            imageUrl = "/user.png"
        }
        NativeSheetHaptics.success()
        onCommit(nativeProfileCommitPayload(profile: profile, profileImageUrl: imageUrl))
        dismiss(animated: true)
    }

    private func presentPhotoPicker() {
        pendingPhotoGeneration = avatarSelectionGeneration.begin()
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let selectionGeneration = pendingPhotoGeneration else {
            return
        }
        pendingPhotoGeneration = nil
        guard let provider = results.first?.itemProvider,
              provider.hasItemConformingToTypeIdentifier(
                  UTType.image.identifier
              ) else {
            return
        }
        provider.loadFileRepresentation(
            forTypeIdentifier: UTType.image.identifier
        ) { [weak self] url, _ in
            guard let self,
                  self.avatarSelectionGeneration.isCurrent(
                      selectionGeneration
                  ),
                  let url else { return }
            autoreleasepool {
                guard let thumbnail = nativeDownsampleImageFile(
                    at: url,
                    maxPixelSize: 1024
                ),
                let data = thumbnail.jpegData(
                    compressionQuality: 0.85
                ) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.avatarSelectionGeneration.isCurrent(
                              selectionGeneration
                          ) else { return }
                    self.avatarIntent = .pickedJPEG(data)
                    self.avatarView.setPickedPreview(thumbnail)
                }
            }
        }
    }

    private func useInitialsTapped() {
        invalidatePendingPhotoSelection()
        avatarIntent = .initialsGenerated
        if let image = nativeInitialsAvatarUIImage(name: profile.displayName) {
            avatarView.setPickedPreview(image)
        }
    }

    private func removeAvatarTapped() {
        invalidatePendingPhotoSelection()
        avatarIntent = .removed
        avatarView.showRemovedPlaceholder()
    }

    private func invalidatePendingPhotoSelection() {
        pendingPhotoGeneration = nil
        avatarSelectionGeneration.invalidate()
    }
}

private final class NativeProfileNameEditorViewController: UIViewController {
    private let profile: NativeSheetProfile
    private let copy: NativeEditProfileSheetCopy
    private let onCommit: ([String: Any]) -> Void
    private let textField = UITextField()

    init(
        profile: NativeSheetProfile,
        copy: NativeEditProfileSheetCopy,
        onCommit: @escaping ([String: Any]) -> Void
    ) {
        self.profile = profile
        self.copy = copy
        self.onCommit = onCommit
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = NativeSheetTheme.shared.background
        navigationItem.title = copy.nameLabel
        navigationItem.leftBarButtonItem = iconBarButton(
            systemName: "xmark",
            label: nativeLocalized("native.cancel", "Cancel"),
            action: UIAction { [weak self] _ in self?.cancelTapped() }
        )
        navigationItem.rightBarButtonItem = iconBarButton(
            systemName: "checkmark",
            style: .done,
            action: UIAction { [weak self] _ in self?.saveTapped() }
        )

        let row = inputContainer(caption: copy.nameLabel, field: textField)
        textField.text = profile.displayName
        textField.placeholder = copy.nameLabel
        textField.returnKeyType = .done
        textField.addAction(UIAction { [weak self] _ in self?.saveTapped() }, for: .primaryActionTriggered)

        view.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            row.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
        ])
    }

    @objc private func cancelTapped() {
        dismiss(animated: true)
    }

    @objc private func saveTapped() {
        let name = textField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else {
            presentNativeValidationAlert(message: copy.nameRequiredMessage)
            return
        }
        NativeSheetHaptics.success()
        onCommit(nativeProfileCommitPayload(profile: profile, name: name))
        dismiss(animated: true)
    }
}

private final class NativeProfileAboutEditorViewController: UIViewController {
    private let profile: NativeSheetProfile
    private let copy: NativeEditProfileSheetCopy
    private let onCommit: ([String: Any]) -> Void
    private let textView = UITextView()

    init(
        profile: NativeSheetProfile,
        copy: NativeEditProfileSheetCopy,
        onCommit: @escaping ([String: Any]) -> Void
    ) {
        self.profile = profile
        self.copy = copy
        self.onCommit = onCommit
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = NativeSheetTheme.shared.background
        navigationItem.title = copy.bioLabel
        navigationItem.leftBarButtonItem = iconBarButton(
            systemName: "xmark",
            label: nativeLocalized("native.cancel", "Cancel"),
            action: UIAction { [weak self] _ in self?.cancelTapped() }
        )
        navigationItem.rightBarButtonItem = iconBarButton(
            systemName: "checkmark",
            style: .done,
            action: UIAction { [weak self] _ in self?.saveTapped() }
        )

        let caption = UILabel()
        caption.text = copy.bioLabel
        caption.font = .preferredFont(forTextStyle: .caption1)
        caption.textColor = NativeSheetTheme.shared.secondaryForeground
        caption.adjustsFontForContentSizeCategory = true

        textView.text = profile.bio
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.backgroundColor = NativeSheetTheme.shared.surface
        textView.layer.cornerRadius = 12
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        textView.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true

        let stack = UIStackView(arrangedSubviews: [caption, textView])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
        ])
    }

    @objc private func cancelTapped() {
        dismiss(animated: true)
    }

    @objc private func saveTapped() {
        NativeSheetHaptics.success()
        onCommit(nativeProfileCommitPayload(profile: profile, bio: textView.text ?? ""))
        dismiss(animated: true)
    }
}

private final class NativeProfileDetailsEditorViewController: UIViewController {
    private let profile: NativeSheetProfile
    private let copy: NativeEditProfileSheetCopy
    private let onCommit: ([String: Any]) -> Void
    private let genderButton = UIButton(type: .system)
    private let customGenderField = UITextField()
    private let customGenderContainer = UIStackView()
    private let birthPicker = UIDatePicker()
    private let clearBirthButton = UIButton(type: .system)
    private var selectedGenderKey = ""
    private var birthIso: String

    init(
        profile: NativeSheetProfile,
        copy: NativeEditProfileSheetCopy,
        onCommit: @escaping ([String: Any]) -> Void
    ) {
        self.profile = profile
        self.copy = copy
        self.onCommit = onCommit
        self.birthIso = profile.dateOfBirth?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        super.init(nibName: nil, bundle: nil)
        applyGenderSelectionFromProfile()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = NativeSheetTheme.shared.background
        navigationItem.title = copy.title
        navigationItem.leftBarButtonItem = iconBarButton(
            systemName: "xmark",
            label: nativeLocalized("native.cancel", "Cancel"),
            action: UIAction { [weak self] _ in self?.cancelTapped() }
        )
        navigationItem.rightBarButtonItem = iconBarButton(
            systemName: "checkmark",
            style: .done,
            action: UIAction { [weak self] _ in self?.saveTapped() }
        )

        var genderConfiguration = UIButton.Configuration.bordered()
        genderConfiguration.titleAlignment = .leading
        genderButton.configuration = genderConfiguration
        genderButton.contentHorizontalAlignment = .leading
        genderButton.showsMenuAsPrimaryAction = true
        genderButton.changesSelectionAsPrimaryAction = true
        rebuildGenderMenu()

        customGenderField.borderStyle = .none
        customGenderField.backgroundColor = NativeSheetTheme.shared.input
        customGenderField.layer.cornerRadius = 22
        customGenderField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 16, height: 44))
        customGenderField.leftViewMode = .always
        customGenderField.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        configureBirthPicker()
        clearBirthButton.setTitle(copy.clearLabel, for: .normal)
        clearBirthButton.addAction(UIAction { [weak self] _ in self?.clearBirthTapped() }, for: .touchUpInside)

        let genderStack = labeledStack(caption: copy.genderLabel, arrangedSubviews: [genderButton])
        customGenderContainer.axis = .vertical
        customGenderContainer.spacing = 8
        customGenderContainer.addArrangedSubview(captionLabel(copy.customGenderLabel))
        customGenderContainer.addArrangedSubview(customGenderField)

        let birthRow = UIStackView(arrangedSubviews: [birthPicker, clearBirthButton])
        birthRow.axis = .horizontal
        birthRow.spacing = 12
        birthRow.alignment = .center
        let birthStack = labeledStack(caption: copy.birthDateLabel, arrangedSubviews: [birthRow])

        let stack = UIStackView(arrangedSubviews: [genderStack, customGenderContainer, birthStack])
        stack.axis = .vertical
        stack.spacing = 24
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
        ])
        refreshCustomGenderVisibility()
    }

    private func applyGenderSelectionFromProfile() {
        let gender = profile.gender.trimmingCharacters(in: .whitespacesAndNewlines)
        if gender.isEmpty {
            selectedGenderKey = ""
            customGenderField.text = ""
        } else if gender == "male" || gender == "female" {
            selectedGenderKey = gender
            customGenderField.text = ""
        } else {
            selectedGenderKey = "custom"
            customGenderField.text = gender
        }
    }

    private func rebuildGenderMenu() {
        let options: [(String, String)] = [
            ("", copy.genderPreferNotToSay),
            ("male", copy.genderMale),
            ("female", copy.genderFemale),
            ("custom", copy.genderCustom),
        ]
        genderButton.menu = UIMenu(children: options.map { id, label in
            UIAction(title: label, state: id == selectedGenderKey ? .on : .off) { [weak self] _ in
                self?.selectedGenderKey = id
                self?.refreshGenderTitle()
                self?.refreshCustomGenderVisibility()
            }
        })
        refreshGenderTitle()
    }

    private func refreshGenderTitle() {
        var configuration = genderButton.configuration ?? .bordered()
        configuration.title = genderTitle(for: selectedGenderKey)
        genderButton.configuration = configuration
    }

    private func genderTitle(for key: String) -> String {
        switch key {
        case "male": return copy.genderMale
        case "female": return copy.genderFemale
        case "custom": return copy.genderCustom
        default: return copy.genderPreferNotToSay
        }
    }

    private func refreshCustomGenderVisibility() {
        customGenderContainer.isHidden = selectedGenderKey != "custom"
        customGenderField.placeholder = copy.customGenderHint
    }

    private func configureBirthPicker() {
        birthPicker.datePickerMode = .date
        birthPicker.preferredDatePickerStyle = .compact
        birthPicker.maximumDate = Date()
        if let min = Calendar.current.date(from: DateComponents(year: 1900, month: 1, day: 1)) {
            birthPicker.minimumDate = min
        }
        if let parsed = nativeParseBirthDateIso(birthIso) {
            birthPicker.date = parsed
        } else {
            birthPicker.date = Calendar.current.date(from: DateComponents(year: 1990, month: 1, day: 1)) ?? Date()
        }
        birthPicker.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.birthIso = nativeFormatBirthDateIso(self.birthPicker.date)
        }, for: .valueChanged)
    }

    private func clearBirthTapped() {
        NativeSheetHaptics.selection()
        birthIso = ""
        birthPicker.date = Calendar.current.date(from: DateComponents(year: 1990, month: 1, day: 1)) ?? Date()
    }

    private func resolvedGenderPayload() -> String {
        switch selectedGenderKey {
        case "male", "female":
            return selectedGenderKey
        case "custom":
            return customGenderField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        default:
            return ""
        }
    }

    @objc private func cancelTapped() {
        dismiss(animated: true)
    }

    @objc private func saveTapped() {
        if selectedGenderKey == "custom",
           customGenderField.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            presentNativeValidationAlert(message: copy.customGenderRequiredMessage)
            return
        }
        NativeSheetHaptics.success()
        onCommit(nativeProfileCommitPayload(
            profile: profile,
            gender: resolvedGenderPayload(),
            dateOfBirth: birthIso.trimmingCharacters(in: .whitespacesAndNewlines)
        ))
        dismiss(animated: true)
    }
}

private func captionLabel(_ text: String) -> UILabel {
    let label = UILabel()
    label.text = text
    label.font = .preferredFont(forTextStyle: .caption1)
    label.textColor = NativeSheetTheme.shared.secondaryForeground
    label.adjustsFontForContentSizeCategory = true
    return label
}

private func labeledStack(caption: String, arrangedSubviews: [UIView]) -> UIStackView {
    let stack = UIStackView(arrangedSubviews: [captionLabel(caption)] + arrangedSubviews)
    stack.axis = .vertical
    stack.spacing = 8
    return stack
}

private func inputContainer(caption: String, field: UITextField) -> UIStackView {
    field.font = .preferredFont(forTextStyle: .body)
    field.adjustsFontForContentSizeCategory = true
    field.backgroundColor = NativeSheetTheme.shared.surface
    field.borderStyle = .none
    field.layer.cornerRadius = 12
    field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 44))
    field.leftViewMode = .always
    field.rightView = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 44))
    field.rightViewMode = .always
    field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    let stack = labeledStack(caption: caption, arrangedSubviews: [field])
    stack.translatesAutoresizingMaskIntoConstraints = false
    return stack
}

/// A bar button drawn as [systemName] alone, read by VoiceOver as [label],
/// else by what the symbol does ([nativeBarButtonLabel]). Left to itself,
/// VoiceOver reads the symbol's name: a checkmark as "selected".
func iconBarButton(
    systemName: String,
    label: String? = nil,
    style: UIBarButtonItem.Style = .plain,
    action: UIAction
) -> UIBarButtonItem {
    let button = UIBarButtonItem(
        image: UIImage(systemName: systemName),
        primaryAction: action
    )
    button.style = style
    if let label, !label.isEmpty {
        button.accessibilityLabel = label
    } else {
        button.accessibilityLabel = nativeBarButtonLabel(systemName)
    }
    return button
}

/// The system's own Close button, read by VoiceOver as Close in the app's
/// strings. Left to itself, it is read by its symbol's name, "close".
func systemCloseBarButton(action: UIAction) -> UIBarButtonItem {
    let button = UIBarButtonItem(systemItem: .close, primaryAction: action)
    button.accessibilityLabel = nativeBarButtonLabel("xmark")
    return button
}

/// What a bar button drawn as [systemName] alone does, in the device's
/// language: Close, Done or Add.
func nativeBarButtonLabel(_ systemName: String) -> String? {
    switch systemName {
    case "xmark": return nativeLocalized("native.close", "Close")
    case "checkmark": return nativeLocalized("native.done", "Done")
    case "plus": return nativeLocalized("native.add", "Add")
    default: return nil
    }
}

private extension UIViewController {
    func presentNativeValidationAlert(message: String) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: nativeLocalized("native.ok", "OK"), style: .default))
        present(alert, animated: true)
    }
}

private extension UIImage {
    func preparingThumbnailSide(_ maxSide: CGFloat) -> UIImage? {
        let w = size.width
        let h = size.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(maxSide / w, maxSide / h, 1)
        if scale >= 1 { return self }
        let nw = w * scale
        let nh = h * scale
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: nw, height: nh))
        return renderer.image { _ in
            draw(in: CGRect(x: 0, y: 0, width: nw, height: nh))
        }
    }
}

private final class NativeSignOutOptionsViewController: UITableViewController {
    private let message: String?
    private let optionTitle: String
    private let optionSubtitle: String?
    private let cancelTitle: String
    private let confirmTitle: String
    private let onConfirm: (Bool) -> Void
    private var keepServerDetails = false

    init(
        title: String,
        message: String?,
        optionTitle: String,
        optionSubtitle: String?,
        cancelTitle: String,
        confirmTitle: String,
        onConfirm: @escaping (Bool) -> Void
    ) {
        self.message = message
        self.optionTitle = optionTitle
        self.optionSubtitle = optionSubtitle
        self.cancelTitle = cancelTitle
        self.confirmTitle = confirmTitle
        self.onConfirm = onConfirm
        super.init(style: .insetGrouped)
        self.title = title
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = NativeSheetTheme.shared.background
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 72
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: cancelTitle,
            primaryAction: UIAction { [weak self] _ in
                self?.dismiss(animated: true)
            }
        )
        let confirmButton = UIBarButtonItem(
            title: confirmTitle,
            primaryAction: UIAction { [weak self] _ in
                self?.confirm()
            }
        )
        confirmButton.tintColor = NativeSheetTheme.shared.destructive
        confirmButton.accessibilityIdentifier = "sign-out-confirm"
        navigationItem.rightBarButtonItem = confirmButton
        configureHeader()
    }

    private func configureHeader() {
        guard let message, !message.isEmpty else { return }
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = NativeSheetTheme.shared.secondaryForeground
        label.numberOfLines = 0
        label.text = message
        label.translatesAutoresizingMaskIntoConstraints = false

        let container = UIView()
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(
                equalTo: container.layoutMarginsGuide.leadingAnchor
            ),
            label.trailingAnchor.constraint(
                equalTo: container.layoutMarginsGuide.trailingAnchor
            ),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])
        tableView.tableHeaderView = container
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let header = tableView.tableHeaderView else { return }
        let target = CGSize(
            width: tableView.bounds.width,
            height: UIView.layoutFittingCompressedSize.height
        )
        let height = header.systemLayoutSizeFitting(
            target,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        if abs(header.frame.height - height) > 0.5 {
            header.frame.size.height = height
            tableView.tableHeaderView = header
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        1
    }

    override func tableView(
        _ tableView: UITableView,
        numberOfRowsInSection section: Int
    ) -> Int {
        1
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        content.text = optionTitle
        content.secondaryText = optionSubtitle
        content.secondaryTextProperties.numberOfLines = 0
        content.image = UIImage(
            systemName: keepServerDetails
                ? "checkmark.square.fill"
                : "square"
        )
        content.imageProperties.tintColor = keepServerDetails
            ? view.tintColor
            : NativeSheetTheme.shared.secondaryForeground
        cell.contentConfiguration = content
        applyTextAccessibilityLabel(to: cell, from: content)
        cell.selectionStyle = .default
        cell.accessibilityIdentifier = "sign-out-keep-server-details"
        cell.accessibilityTraits = keepServerDetails
            ? [.button, .selected]
            : [.button]
        return cell
    }

    override func tableView(
        _ tableView: UITableView,
        didSelectRowAt indexPath: IndexPath
    ) {
        NativeSheetHaptics.selection()
        keepServerDetails.toggle()
        tableView.reloadRows(at: [indexPath], with: .none)
    }

    private func confirm() {
        NativeSheetHaptics.mediumImpact()
        let selection = keepServerDetails
        dismiss(animated: true) { [onConfirm] in
            onConfirm(selection)
        }
    }
}

// MARK: - Settings in two columns (iPad)

/// Settings on iPad as the system Settings app shows itself: the root list
/// in a column of its own, beside the page it opened. Narrower than two
/// columns allow (Slide Over, a narrow Split View), every page stacks on the
/// root in one column, as on iPhone, and the page shown is kept.
final class NativeSettingsColumnsController: UIViewController, NativeSheetCloseGuarding {
    /// The width below which Settings keeps one column.
    static let minimumTwoColumnWidth: CGFloat = 700

    /// The root list's column; in one column, every page too.
    let sidebar: NativeSheetNavigationController
    /// The pages opened from the root, beside it.
    let pages = NativeSheetNavigationController()
    private let separator = UIView()

    /// Whether the root list and its page show side by side.
    private(set) var isExpanded = false
    /// Set while pages move between the columns, so a page moved is not
    /// taken for one the person left.
    private(set) var isRelocating = false
    /// The root row whose page the second column shows, or showed last.
    private(set) var selectedRootId: String?

    /// The page on top that the last move between the columns carried
    /// over, until it appears where it was moved: that appearance is not a
    /// new visit. Pages under it describe themselves when uncovered, and a
    /// page the move made anew is not this one. Held weakly, so a page gone
    /// meanwhile is never taken for another.
    private weak var movedPage: UIViewController?

    /// What root rows had opened over the list when the columns narrowed:
    /// kept on top of the one column then, it goes back over the list as
    /// the columns return, rather than into the page column. Held weakly.
    private let overListWhenNarrowed = NSHashTable<UIViewController>.weakObjects()

    /// Whether [controller] appears because the last move carried it over;
    /// true once.
    func takeMoved(_ controller: UIViewController) -> Bool {
        guard let moved = movedPage, moved === controller else { return false }
        movedPage = nil
        return true
    }

    /// Builds the page a root row opens.
    var makePage: ((String) -> UIViewController?)?
    /// The root row whose page shows first, when nothing was opened yet.
    var defaultRootId: (() -> String?)?
    /// A page closed for good by the columns themselves, told as a page
    /// popped is.
    var onPageLeft: ((UIViewController) -> Void)?
    /// The root list keeps the row of the page beside it selected; nil in
    /// one column.
    var onSelectionChanged: ((String?) -> Void)?
    /// Two columns came or went.
    var onColumnsChanged: ((Bool) -> Void)?

    init(root: UIViewController) {
        sidebar = NativeSheetNavigationController(rootViewController: root)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    /// The column pages are pushed into.
    var pageNavigation: NativeSheetNavigationController {
        isExpanded ? pages : sidebar
    }

    /// Every page open, in either column, the root list first.
    var allViewControllers: [UIViewController] {
        sidebar.viewControllers + (isExpanded ? pages.viewControllers : [])
    }

    /// Whether [controller] is still open in either column: one moved
    /// between them has not been left.
    func holds(_ controller: UIViewController) -> Bool {
        allViewControllers.contains { $0 === controller }
            || pages.viewControllers.contains { $0 === controller }
    }

    /// Sizes the sheet to the window it opens over: as large as leaves the
    /// window's edges showing, up to what Settings can use.
    func sizeToFit(_ window: CGSize) {
        let size = CGSize(
            width: max(min(window.width - 96, 1180), 320),
            height: max(min(window.height - 96, 1000), 320)
        )
        if preferredContentSize != size { preferredContentSize = size }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = NativeSheetTheme.shared.background
        addChild(sidebar)
        view.addSubview(sidebar.view)
        sidebar.didMove(toParent: self)
        separator.backgroundColor = .separator
        separator.isHidden = true
        separator.isAccessibilityElement = false
        view.addSubview(separator)
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self, let window = self.presentingViewController?.view.bounds.size
            else { return }
            self.sizeToFit(window)
        }
    }

    /// The window's size as it changes. A sheet sized to its window keeps
    /// that size as the window widens, and is told nothing then; this sizes
    /// it again, so a wider window gets two columns.
    private var windowGeometry: NSKeyValueObservation?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard windowGeometry == nil, let scene = view.window?.windowScene else { return }
        windowGeometry = scene.observe(\.effectiveGeometry, options: [.new]) { [weak self] scene, _ in
            DispatchQueue.main.async {
                self?.sizeToFit(scene.coordinateSpace.bounds.size)
            }
        }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let wantsTwoColumns = view.bounds.width >= Self.minimumTwoColumnWidth
        if wantsTwoColumns != isExpanded {
            if wantsTwoColumns { expand() } else { collapse() }
        }
        layoutColumns()
    }

    private var sidebarWidth: CGFloat {
        // Larger text needs a wider list, as the system's sidebars do.
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let width = view.bounds.width * 0.36
        return min(max(width, 300), large ? 440 : 375)
    }

    private func layoutColumns() {
        let bounds = view.bounds
        guard isExpanded else {
            sidebar.view.frame = bounds
            return
        }
        let listWidth = sidebarWidth
        let hairline = 1 / max(traitCollection.displayScale, 1)
        let rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let listX = rightToLeft ? bounds.width - listWidth : 0
        let pageX = rightToLeft ? 0 : listWidth
        sidebar.view.frame = CGRect(x: listX, y: 0, width: listWidth, height: bounds.height)
        pages.view.frame = CGRect(
            x: pageX,
            y: 0,
            width: bounds.width - listWidth,
            height: bounds.height
        )
        separator.frame = CGRect(
            x: rightToLeft ? listX - hairline : listWidth - hairline,
            y: 0,
            width: hairline,
            height: bounds.height
        )
    }

    /// Two columns: the pages above the root move beside it, or the page of
    /// the row chosen last (the first one, at first) opens there.
    private func expand() {
        view.endEditing(true)
        isRelocating = true
        let stack = sidebar.viewControllers
        guard let root = stack.first else {
            finishRelocating()
            return
        }
        let above = Array(stack.dropFirst())
        // Kept over the list as the columns narrowed: back over the list.
        var overList = above.filter { overListWhenNarrowed.contains($0) }
        overListWhenNarrowed.removeAllObjects()
        var opened = above.filter { !overList.contains($0) }
        if let first = opened.first as? NativeDetailTableViewController {
            selectedRootId = first.detailId
        } else {
            // A root row's picker stays over the list, with what is typed
            // into it; the page beside it opens anew.
            overList = opened + overList
            opened = []
        }
        if opened.isEmpty,
           let id = selectedRootId ?? defaultRootId?(),
           let page = makePage?(id) {
            selectedRootId = id
            opened = [page]
        }
        movedPage = opened.last.flatMap { stack.contains($0) ? $0 : nil }
        sidebar.setViewControllers([root] + overList, animated: false)
        pages.setViewControllers(opened, animated: false)
        addChild(pages)
        view.insertSubview(pages.view, belowSubview: separator)
        pages.didMove(toParent: self)
        isExpanded = true
        separator.isHidden = false
        // VoiceOver reads the list, then the page beside it.
        view.accessibilityElements = [sidebar.view as Any, pages.view as Any]
        finishRelocating()
        onColumnsChanged?(true)
        onSelectionChanged?(selectedRootId)
    }

    /// One column: the page shown stacks on the root, as on iPhone.
    private func collapse() {
        view.endEditing(true)
        isRelocating = true
        let opened = pages.viewControllers
        movedPage = opened.last
        pages.willMove(toParent: nil)
        pages.view.removeFromSuperview()
        pages.removeFromParent()
        pages.setViewControllers([], animated: false)
        let root = Array(sidebar.viewControllers.prefix(1))
        // A picker a root row opened over the list stays on top, with what
        // is typed into it.
        let overList = Array(sidebar.viewControllers.dropFirst())
        for controller in overList { overListWhenNarrowed.add(controller) }
        sidebar.setViewControllers(root + opened + overList, animated: false)
        isExpanded = false
        separator.isHidden = true
        view.accessibilityElements = nil
        finishRelocating()
        onColumnsChanged?(false)
        onSelectionChanged?(nil)
    }

    /// Moves are done once UIKit has told the pages they moved.
    private func finishRelocating() {
        DispatchQueue.main.async { [weak self] in
            self?.isRelocating = false
        }
    }

    /// One column: the root row [id] opened its page on top of the list,
    /// which shows beside the list once there is room.
    func noteRootPageOpened(_ id: String) {
        selectedRootId = id
    }

    /// Two columns: root row [id] opens its page beside the list, asking
    /// first when the pages there would lose unsaved changes. Its own row
    /// again goes back to its page's top.
    func showRootPage(_ id: String) {
        let stack = pages.viewControllers
        let again = id == selectedRootId &&
            (stack.first as? NativeDetailTableViewController)?.detailId == id
        // Its own row again keeps its page, with what it holds: only the
        // pages above it go, and only they are asked.
        let leaving = again ? Array(stack.dropFirst()) : stack
        guard let guarding = nativeSheetGuardingPage(in: leaving) else {
            openRootPage(id)
            return
        }
        guarding.page.askBeforeLeaving(always: guarding.always) { [weak self] in
            for controller in leaving {
                (controller as? NativeSheetLeaveGuarding)?.dropUnsavedChanges()
            }
            self?.openRootPage(id)
        }
    }

    /// Opens root row [id]'s page as the columns are now -- the sheet may
    /// have narrowed while it asked -- or goes back to its top when it
    /// shows already.
    private func openRootPage(_ id: String) {
        guard isExpanded else {
            // One column: the page stacks on the list, over nothing else.
            let stack = sidebar.viewControllers
            guard let root = stack.first else { return }
            if id == selectedRootId, stack.count > 1,
               (stack[1] as? NativeDetailTableViewController)?.detailId == id {
                let popped = stack.dropFirst(2)
                for controller in popped.dropLast() { onPageLeft?(controller) }
                sidebar.popToViewController(stack[1], animated: true)
                return
            }
            guard let page = makePage?(id) else { return }
            let covered = stack.dropFirst().dropLast()
            sidebar.setViewControllers([root, page], animated: false)
            selectedRootId = id
            for controller in covered { onPageLeft?(controller) }
            return
        }
        let first = pages.viewControllers.first
        if id == selectedRootId,
           (first as? NativeDetailTableViewController)?.detailId == id {
            popPagesToFirst()
            return
        }
        replacePages(withPageOf: id)
    }

    /// Replaces the second column's pages with root row [id]'s, and returns
    /// whether it did. The page on top says it left as it disappears; those
    /// under it, which UIKit does not tell, are told here.
    @discardableResult
    private func replacePages(withPageOf id: String) -> Bool {
        guard let page = makePage?(id) else { return false }
        let covered = pages.viewControllers.dropLast()
        pages.setViewControllers([page], animated: false)
        selectedRootId = id
        onSelectionChanged?(id)
        for controller in covered { onPageLeft?(controller) }
        return true
    }

    /// Pops the second column to its first page; the pages popped under the
    /// top one are told they left, as the top one tells itself.
    private func popPagesToFirst() {
        let popped = pages.viewControllers.dropFirst()
        for controller in popped.dropLast() { onPageLeft?(controller) }
        pages.popToRootViewController(animated: true)
    }

    /// Two columns: a page closing itself that is the second column's first
    /// gives way to the first root row's page -- a new one, when it was that
    /// page -- with the pages above it. Returns whether it did; otherwise the
    /// page is closed as in one column.
    func closeRootPage(where matches: (UIViewController) -> Bool) -> Bool {
        guard isExpanded,
              let first = pages.viewControllers.first,
              matches(first),
              let id = defaultRootId?() ?? selectedRootId
        else { return false }
        return replacePages(withPageOf: id)
    }

    // MARK: NativeSheetCloseGuarding

    var guardingClosePage: (page: NativeSheetLeaveGuarding, always: Bool)? {
        (isExpanded ? pages.guardingClosePage : nil) ?? sidebar.guardingClosePage
    }

    func dropUnsavedChanges() {
        sidebar.dropUnsavedChanges()
        pages.dropUnsavedChanges()
    }
}

private final class NativeProfileMenuTableViewController: UITableViewController {
    private var configuration: NativeSheetConfiguration
    private let onSelect: (NativeSheetItem) -> Void
    private let onClose: () -> Void

    private var tableSections: [NativeSheetSection] {
        if !configuration.sections.isEmpty {
            return configuration.sections
        }

        var sections: [NativeSheetSection] = []
        let menuItems = configuration.menuItems.filter { !$0.destructive }
        if !menuItems.isEmpty {
            sections.append(NativeSheetSection(title: nil, footer: nil, items: menuItems))
        }

        let destructiveItems = configuration.menuItems.filter(\.destructive)
        if !destructiveItems.isEmpty {
            sections.append(NativeSheetSection(title: nil, footer: nil, items: destructiveItems))
        }

        if !configuration.supportItems.isEmpty {
            sections.append(NativeSheetSection(
                title: configuration.supportTitle,
                footer: configuration.supportSubtitle,
                items: configuration.supportItems
            ))
        }

        return sections
    }

    init(
        configuration: NativeSheetConfiguration,
        onSelect: @escaping (NativeSheetItem) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.configuration = configuration
        self.onSelect = onSelect
        self.onClose = onClose
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) {
        nil
    }

    /// Shows rows rebuilt by Flutter while the sheet is open. A pushed page
    /// stays where it is; the root is current when the user goes back.
    func applyUpdatedConfiguration(_ newConfiguration: NativeSheetConfiguration) {
        configuration = newConfiguration
        title = newConfiguration.profileMenuTitle
        guard isViewLoaded else { return }
        tableView.reloadData()
        applyRowSelection(animated: false)
    }

    /// The row whose page shows beside the list, when Settings has two
    /// columns; it stays selected, as a sidebar's does. Nil in one column.
    var selectedRowId: String? {
        didSet {
            guard selectedRowId != oldValue, isViewLoaded else { return }
            applyRowSelection(animated: false)
        }
    }

    /// Where the list carries Close: at its trailing edge alone, or at its
    /// leading edge beside a page -- the sheet's corner, which stays put
    /// whatever the page column shows.
    var closesFromLeadingEdge = false {
        didSet {
            guard closesFromLeadingEdge != oldValue, isViewLoaded else { return }
            placeCloseButton()
        }
    }

    private func placeCloseButton() {
        navigationItem.leftBarButtonItem = closesFromLeadingEdge ? closeButton() : nil
        navigationItem.rightBarButtonItem = closesFromLeadingEdge ? nil : closeButton()
    }

    /// The id of the first row, from the top, that [matches].
    func firstRowId(where matches: (NativeSheetItem) -> Bool) -> String? {
        for section in tableSections {
            if let item = section.items.first(where: matches) { return item.id }
        }
        return nil
    }

    private func applyRowSelection(animated: Bool) {
        for indexPath in tableView.indexPathsForSelectedRows ?? [] {
            tableView.deselectRow(at: indexPath, animated: animated)
        }
        guard let id = selectedRowId else { return }
        for (section, rows) in tableSections.enumerated() {
            if let row = rows.items.firstIndex(where: { $0.id == id }) {
                tableView.selectRow(
                    at: IndexPath(row: row, section: section),
                    animated: animated,
                    scrollPosition: .none
                )
                return
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyRowSelection(animated: false)
    }

    // A reload -- new rows, or the theme drawn again -- clears a table's
    // selection; the row of the page beside the list takes it back as it
    // shows.
    override func tableView(
        _ tableView: UITableView,
        willDisplay cell: UITableViewCell,
        forRowAt indexPath: IndexPath
    ) {
        guard let id = selectedRowId,
              item(at: indexPath).id == id,
              tableView.indexPathForSelectedRow != indexPath
        else { return }
        tableView.selectRow(at: indexPath, animated: false, scrollPosition: .none)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = configuration.profileMenuTitle
        navigationItem.largeTitleDisplayMode = .never
        placeCloseButton()
        navigationController?.navigationBar.prefersLargeTitles = false
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "profileCell")
        NativeSheetSettingsStyle.apply(to: tableView)
        tableView.tableHeaderView = nil
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        tableSections.count
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        tableSections[section].items.count
    }

    override func tableView(
        _ tableView: UITableView,
        titleForHeaderInSection section: Int
    ) -> String? {
        tableSections[section].title
    }

    override func tableView(
        _ tableView: UITableView,
        titleForFooterInSection section: Int
    ) -> String? {
        tableSections[section].footer
    }

    override func tableView(
        _ tableView: UITableView,
        willDisplayHeaderView view: UIView,
        forSection section: Int
    ) {
        NativeSheetSettingsStyle.applyHeaderFooterStyle(view)
    }

    override func tableView(
        _ tableView: UITableView,
        willDisplayFooterView view: UIView,
        forSection section: Int
    ) {
        NativeSheetSettingsStyle.applyHeaderFooterStyle(view)
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let item = item(at: indexPath)
        if item.usesProfileAvatar {
            let cell = tableView.dequeueReusableCell(withIdentifier: "profileCell", for: indexPath)
            configureProfileSummaryCell(cell, item: item)
            return cell
        }

        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        configureNavigationCell(
            cell,
            item: item,
            showsDisclosure: shouldShowDisclosure(for: item)
        )
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        onSelect(item(at: indexPath))
        // In two columns the row of the page beside the list stays selected
        // -- this one once its page shows, the last one if the tap asked
        // first, opened nothing, or was cancelled.
        if selectedRowId == nil {
            tableView.deselectRow(at: indexPath, animated: true)
        } else {
            applyRowSelection(animated: true)
        }
    }

    private func item(at indexPath: IndexPath) -> NativeSheetItem {
        tableSections[indexPath.section].items[indexPath.row]
    }

    private func shouldShowDisclosure(for item: NativeSheetItem) -> Bool {
        // A row that closes the sheet without opening anything says so.
        item.showsDisclosure
            ?? (item.url != nil || item.dismissOnSelect || configuration.details[item.id] != nil)
    }

    private func configureProfileSummaryCell(_ cell: UITableViewCell, item: NativeSheetItem) {
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
        NativeSheetSettingsStyle.applyCellStyle(cell)

        let avatar = NativeAvatarView(
            profile: configuration.profile,
            diameter: profileAvatarDiameter
        )

        let titleLabel = UILabel()
        titleLabel.text = item.title
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.textColor = NativeSheetTheme.shared.foreground
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 1

        let subtitleLabel = UILabel()
        subtitleLabel.text = item.subtitle
        subtitleLabel.isHidden = item.subtitle?.isEmpty ?? true
        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        subtitleLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.numberOfLines = 1

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2

        let row = UIStackView(arrangedSubviews: [avatar, textStack])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = NativeSheetSettingsStyle.iconSpacing
        row.translatesAutoresizingMaskIntoConstraints = false

        cell.contentView.subviews.forEach { $0.removeFromSuperview() }
        cell.contentView.addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.trailingAnchor),
            row.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 11),
            row.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -11),
        ])
        // The line under the card starts at the name, past the picture, and
        // ends at the trailing margin, as the rows under it do.
        cell.separatorInset = UIEdgeInsets(
            top: 0,
            left: NativeSheetSettingsStyle.horizontalMargin + profileAvatarDiameter
                + NativeSheetSettingsStyle.iconSpacing,
            bottom: 0,
            right: NativeSheetSettingsStyle.horizontalMargin
        )
    }

    private func closeButton() -> UIBarButtonItem {
        systemCloseBarButton(
            action: UIAction { [weak self] _ in self?.onClose() }
        )
    }
}

/// The Settings card's picture.
private let profileAvatarDiameter: CGFloat = 56

/// A row that picks one of a few values, as a Settings form's menu picker
/// does: its symbol and title on one line with the value at the trailing
/// edge, in the secondary tone of every value cell, over the up-and-down
/// chevrons that say it opens a menu. A description, when there is one, runs
/// under the title across the row, so it never squeezes into the space left
/// by the value.
///
/// The value is a pop-up button: its menu ticks the current choice and the
/// button takes the new one's name as it is picked. VoiceOver reads the row
/// as that button, named by the title, with the value and the description.
private final class NativeSheetChoiceMenuTableViewCell: UITableViewCell {
    static let reuseId = "NativeSheetChoiceMenuTableViewCell"

    override func layoutSubviews() {
        super.layoutSubviews()
        NativeSheetSettingsStyle.alignSeparator(of: self, toLeadingOf: textStack)
    }

    private let iconView = UIImageView()
    private let textStack = UIStackView()
    /// Holds the title in the stack, so the title can stop short of the
    /// value while the description under it runs the row's full width.
    private let titleRow = UIView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let valueButton = UIButton(type: .system)
    private var valueChanged: ((String) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        NativeSheetSettingsStyle.applyCellStyle(self)

        iconView.contentMode = .center
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.isAccessibilityElement = false

        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        titleLabel.isAccessibilityElement = false
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // At large text sizes the title keeps its words and the value gives
        // way first, truncating ("Does Not Re…"), rather than the title
        // being squeezed to a letter a line.
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.numberOfLines = 0
        subtitleLabel.isAccessibilityElement = false

        // A pop-up button: UIKit draws its up-and-down chevrons and names it
        // after the ticked choice.
        valueButton.showsMenuAsPrimaryAction = true
        valueButton.changesSelectionAsPrimaryAction = true
        valueButton.translatesAutoresizingMaskIntoConstraints = false
        valueButton.setContentHuggingPriority(.required, for: .horizontal)
        valueButton.setContentCompressionResistancePriority(
            UILayoutPriority(UILayoutPriority.defaultHigh.rawValue - 1),
            for: .horizontal
        )

        contentView.addSubview(iconView)
        contentView.addSubview(textStack)
        // Beside the title, outside the stack: its tap padding reaches above
        // and below the title's line without pushing the description down.
        contentView.addSubview(valueButton)
        textStack.addArrangedSubview(titleRow)
        textStack.addArrangedSubview(subtitleLabel)
        titleRow.addSubview(titleLabel)
        // VoiceOver stops on the row once, on its button: the title names
        // it, the value is its value and the description its hint.
        isAccessibilityElement = false
        accessibilityElements = [valueButton]

        let minimumHeight = contentView.heightAnchor.constraint(
            greaterThanOrEqualToConstant: NativeSheetChoiceMenuTableViewCell.minimumRowHeight
        )
        minimumHeight.priority = .defaultHigh
        let centered = textStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        centered.priority = .defaultHigh
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            iconView.widthAnchor.constraint(equalToConstant: NativeSheetSettingsStyle.iconColumnWidth),
            // The symbol sits on the title's line, not the middle of a row
            // that a description makes taller.
            iconView.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor),
            textStack.leadingAnchor.constraint(
                equalTo: iconView.trailingAnchor,
                constant: NativeSheetSettingsStyle.iconSpacing
            ),
            textStack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            textStack.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 11),
            textStack.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -11),
            centered,
            minimumHeight,
            titleLabel.leadingAnchor.constraint(equalTo: titleRow.leadingAnchor),
            titleLabel.topAnchor.constraint(equalTo: titleRow.topAnchor),
            titleLabel.bottomAnchor.constraint(equalTo: titleRow.bottomAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: titleRow.trailingAnchor),
            titleLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: valueButton.leadingAnchor,
                constant: -8
            ),
            valueButton.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            valueButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            valueButton.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor),
            valueButton.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor),
        ])
    }

    /// The height of a one-line value row in the inset-grouped lists.
    static let minimumRowHeight: CGFloat = 52

    required init?(coder: NSCoder) {
        nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        valueChanged = nil
        valueButton.menu = nil
    }

    func configure(
        item: NativeSheetItem,
        selectedId chosenId: String?,
        onValueChanged: @escaping (String) -> Void
    ) {
        // Re-read the theme on every bind: reused cells otherwise keep the
        // palette that was active when they were first created.
        NativeSheetSettingsStyle.applyCellStyle(self)
        let theme = NativeSheetTheme.shared
        titleLabel.textColor = theme.foreground
        subtitleLabel.textColor = theme.secondaryForeground
        // The symbol at the size, weight and tint of every row's, unless the
        // row has a colour of its own (a calendar's, say).
        iconView.tintColor = item.symbolColor
            ?? NativeSheetSettingsStyle.iconForeground
        iconView.image = nativeSettingsSymbolImage(item.sfSymbol)?.withConfiguration(
            UIImage.SymbolConfiguration(
                pointSize: NativeSheetSettingsStyle.symbolPointSize(for: item.sfSymbol),
                weight: .regular,
                scale: .medium
            )
        )
        titleLabel.text = item.title
        let subtitle = item.subtitle ?? ""
        subtitleLabel.text = subtitle
        subtitleLabel.isHidden = subtitle.isEmpty

        valueChanged = onValueChanged
        let options = item.options
        let selectedId = chosenId
            ?? (item.value as? String).flatMap { id in options.contains { $0.id == id } ? id : nil }
            ?? options.first?.id
        valueButton.configuration = Self.buttonConfiguration(theme: theme)
        valueButton.menu = UIMenu(children: options.map { option in
            UIAction(
                title: option.label,
                // An option this device or server cannot use now stays
                // listed, greyed, so the choice still reads in full.
                attributes: option.enabled ? [] : .disabled,
                state: option.id == selectedId ? .on : .off
            ) { [weak self] _ in
                guard let self else { return }
                NativeSheetHaptics.selection()
                self.updateAccessibility(title: item.title, subtitle: subtitle, value: option.label)
                self.valueChanged?(option.id)
            }
        })
        let selectedLabel = options.first { $0.id == selectedId }?.label ?? ""
        updateAccessibility(title: item.title, subtitle: subtitle, value: selectedLabel)
    }

    private func updateAccessibility(title: String, subtitle: String, value: String) {
        valueButton.accessibilityLabel = title
        valueButton.accessibilityValue = value
        valueButton.accessibilityHint = subtitle.isEmpty ? nil : subtitle
    }

    /// The value in the body size and secondary tone of a value cell, with
    /// the pop-up chevrons UIKit adds after it, and no padding at the
    /// trailing edge, so the value ends on the row's margin as other values
    /// do. The padding above and below makes the target as tall as the row.
    private static func buttonConfiguration(theme: NativeSheetTheme) -> UIButton.Configuration {
        var configuration = UIButton.Configuration.plain()
        configuration.baseForegroundColor = theme.secondaryForeground
        configuration.titleLineBreakMode = .byTruncatingTail
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .body)
            return outgoing
        }
        configuration.indicator = .popup
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 8, bottom: 10, trailing: 0)
        return configuration
    }
}

/// A choice among a few looks, drawn as Display & Brightness draws Light and
/// Dark: a small preview of each, its name under it and a round selection
/// mark under the name, so the row shows what each choice looks like rather
/// than naming it in a segmented control under a separate title.
///
/// Each tile is one button for VoiceOver ("Dark, selected, button"), and the
/// row is a group named by the item's title, so the choice keeps its name
/// although no title is drawn.
private final class NativeSheetAppearanceTilesTableViewCell: UITableViewCell {
    static let reuseId = "NativeSheetAppearanceTilesTableViewCell"

    private let tilesStack = UIStackView()
    private var tiles: [NativeSheetAppearanceTile] = []
    private var valueChanged: ((String) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        NativeSheetSettingsStyle.applyCellStyle(self)
        tilesStack.axis = .horizontal
        tilesStack.alignment = .top
        tilesStack.distribution = .fillEqually
        tilesStack.spacing = 8
        tilesStack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(tilesStack)
        NSLayoutConstraint.activate([
            tilesStack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            tilesStack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            tilesStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
            tilesStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -14),
        ])
        // The tiles' row is a group VoiceOver names on entering it, and the
        // tiles inside read in their visual order.
        tilesStack.accessibilityContainerType = .semanticGroup
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        valueChanged = nil
    }

    func configure(
        item: NativeSheetItem,
        selectedId: String?,
        onValueChanged: @escaping (String) -> Void
    ) {
        // Re-read the theme on every bind: reused cells otherwise keep the
        // palette that was active when they were first created.
        NativeSheetSettingsStyle.applyCellStyle(self)
        valueChanged = onValueChanged
        if tiles.map(\.optionId) != item.options.map(\.id) {
            tiles.forEach { $0.removeFromSuperview() }
            tiles = item.options.map { option in
                let tile = NativeSheetAppearanceTile(optionId: option.id)
                tile.addAction(UIAction { [weak self, weak tile] _ in
                    guard let self, let tile else { return }
                    self.choose(tile)
                }, for: .touchUpInside)
                tilesStack.addArrangedSubview(tile)
                return tile
            }
        }
        let selectedId = selectedId ?? item.options.first?.id
        for (tile, option) in zip(tiles, item.options) {
            tile.configure(option: option, isSelected: option.id == selectedId)
        }
        tilesStack.accessibilityLabel = item.title
    }

    private func choose(_ tile: NativeSheetAppearanceTile) {
        guard !tile.isChosen else { return }
        NativeSheetHaptics.selection()
        for other in tiles {
            other.setChosen(other === tile, animated: true)
        }
        valueChanged?(tile.optionId)
    }
}

/// One choice of [NativeSheetAppearanceTilesTableViewCell]: its preview,
/// name and selection mark.
private final class NativeSheetAppearanceTile: UIControl {
    let optionId: String
    private(set) var isChosen = false
    private let preview = NativeSheetAppearancePreviewView()
    private let titleLabel = UILabel()
    private let markView = UIImageView()
    private let stack = UIStackView()

    /// The size of the preview: a phone screen's proportions, small enough
    /// that three sit side by side on the narrowest phone.
    static let previewSize = CGSize(width: 62, height: 118)

    init(optionId: String) {
        self.optionId = optionId
        super.init(frame: .zero)
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 8
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        stack.addArrangedSubview(preview)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(markView)
        stack.setCustomSpacing(10, after: preview)
        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2
        markView.contentMode = .center
        markView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
            pointSize: 22,
            weight: .regular,
            scale: .medium
        )
        markView.setContentHuggingPriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            preview.widthAnchor.constraint(equalToConstant: Self.previewSize.width),
            preview.heightAnchor.constraint(equalToConstant: Self.previewSize.height),
            titleLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
        ])
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) {
        nil
    }

    func configure(option: NativeSheetOption, isSelected: Bool) {
        titleLabel.text = option.label
        titleLabel.textColor = NativeSheetTheme.shared.foreground
        preview.configure(swatches: option.swatches, darkSwatches: option.darkSwatches)
        isEnabled = option.enabled
        alpha = option.enabled ? 1 : 0.45
        accessibilityLabel = option.label
        setChosen(isSelected, animated: false)
    }

    func setChosen(_ chosen: Bool, animated: Bool) {
        let changed = chosen != isChosen || markView.image == nil
        isChosen = chosen
        accessibilityTraits = chosen ? [.button, .selected] : .button
        guard changed else {
            applyMarkTint()
            return
        }
        let update = {
            // A filled check in the ink for the choice in use, an empty ring
            // for the others, as Display & Brightness marks Light and Dark.
            self.markView.image = UIImage(
                systemName: chosen ? "checkmark.circle.fill" : "circle"
            )
            self.applyMarkTint()
        }
        if animated {
            UIView.transition(
                with: markView,
                duration: 0.2,
                options: [.transitionCrossDissolve, .allowUserInteraction],
                animations: update
            )
        } else {
            update()
        }
    }

    private func applyMarkTint() {
        let theme = NativeSheetTheme.shared
        markView.tintColor = isChosen
            ? theme.foreground
            : theme.secondaryForeground.withAlphaComponent(0.55)
        preview.setNeedsDisplay()
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            UIView.animate(
                withDuration: isHighlighted ? 0.08 : 0.2,
                delay: 0,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.stack.alpha = self.isHighlighted ? 0.55 : 1
            }
        }
    }
}

/// A miniature Conduit screen in one appearance -- header pill, a sent
/// message, reply lines and the composer -- painted from a palette's
/// background, ink, fill and border. Given dark swatches too, the trailing
/// half shows the dark screen, for a look that follows the system.
private final class NativeSheetAppearancePreviewView: UIView {
    private var swatches: [UIColor] = []
    private var darkSwatches: [UIColor] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        nil
    }

    func configure(swatches: [UIColor], darkSwatches: [UIColor]) {
        self.swatches = swatches
        self.darkSwatches = darkSwatches
        setNeedsDisplay()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let bounds = self.bounds
        let radius: CGFloat = 11
        let screen = UIBezierPath(roundedRect: bounds, cornerRadius: radius)
        context.saveGState()
        screen.addClip()
        drawScreen(in: bounds, swatches: swatches)
        if !darkSwatches.isEmpty {
            // The trailing half, as the half-filled circle of a look that
            // follows the system.
            let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
            UIRectClip(CGRect(
                x: isRTL ? bounds.minX : bounds.midX,
                y: bounds.minY,
                width: bounds.width / 2,
                height: bounds.height
            ))
            drawScreen(in: bounds, swatches: darkSwatches)
        }
        context.restoreGState()
        // An edge a little stronger than a separator, so a screen the
        // colour of the card keeps its outline.
        let theme = NativeSheetTheme.shared
        let lineWidth: CGFloat = 0.75
        let edge = UIBezierPath(
            roundedRect: bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2),
            cornerRadius: radius
        )
        edge.lineWidth = lineWidth
        theme.foreground.withAlphaComponent(theme.isDark ? 0.28 : 0.16).setStroke()
        edge.stroke()
    }

    /// [swatches]: background, ink, fill, border.
    private func drawScreen(in bounds: CGRect, swatches: [UIColor]) {
        func color(_ index: Int, _ fallback: UIColor) -> UIColor {
            index < swatches.count ? swatches[index] : fallback
        }
        let background = color(0, .systemBackground)
        let ink = color(1, .label)
        let fill = color(2, .secondarySystemBackground)
        let border = color(3, .separator)
        background.setFill()
        UIRectFill(bounds)

        let inset: CGFloat = 7
        func capsule(_ frame: CGRect) -> UIBezierPath {
            UIBezierPath(roundedRect: frame, cornerRadius: frame.height / 2)
        }
        // The header's model pill.
        fill.setFill()
        capsule(CGRect(x: bounds.midX - 12, y: bounds.minY + 9, width: 24, height: 7)).fill()
        // A sent message.
        UIBezierPath(
            roundedRect: CGRect(x: bounds.maxX - inset - 30, y: bounds.minY + 25, width: 30, height: 12),
            cornerRadius: 6
        ).fill()
        // The reply's lines, in the ink at reading strength.
        ink.withAlphaComponent(0.72).setFill()
        let widths: [CGFloat] = [0.92, 0.84, 0.66, 0.88, 0.48]
        let available = bounds.width - inset * 2
        var y = bounds.minY + 46
        for fraction in widths {
            capsule(CGRect(x: bounds.minX + inset, y: y, width: available * fraction, height: 3.5)).fill()
            y += 7.5
        }
        // The composer.
        let composer = capsule(CGRect(
            x: bounds.minX + 5,
            y: bounds.maxY - 5 - 14,
            width: bounds.width - 10,
            height: 14
        ))
        fill.setFill()
        composer.fill()
        composer.lineWidth = 0.75
        border.setStroke()
        composer.stroke()
    }
}

private final class NativeSheetDropdownTableViewCell: UITableViewCell {
    static let reuseId = "NativeSheetDropdownTableViewCell"

    override func layoutSubviews() {
        super.layoutSubviews()
        NativeSheetSettingsStyle.alignSeparator(of: self, toLeadingOf: textStack)
    }

    private let rootStack = UIStackView()
    private let headerStack = UIStackView()
    private let iconView = UIImageView()
    private let textStack = UIStackView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let button = UIButton(type: .system)
    private var boundOptions: [NativeSheetOption] = []
    private var valueChanged: ((String) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        NativeSheetSettingsStyle.applyCellStyle(self)

        rootStack.axis = .vertical
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        headerStack.axis = .horizontal
        headerStack.alignment = .top
        headerStack.spacing = NativeSheetSettingsStyle.iconSpacing

        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        iconView.tintColor = NativeSheetTheme.shared.icon
        iconView.contentMode = .scaleAspectFit
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.textColor = NativeSheetTheme.shared.foreground
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0

        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        subtitleLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.numberOfLines = 0

        button.titleLabel?.font = .preferredFont(forTextStyle: .body)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.titleLabel?.numberOfLines = 2
        button.tintColor = NativeSheetTheme.shared.icon
        button.contentHorizontalAlignment = .leading
        button.showsMenuAsPrimaryAction = true
        button.changesSelectionAsPrimaryAction = true

        contentView.addSubview(rootStack)
        rootStack.addArrangedSubview(headerStack)
        rootStack.addArrangedSubview(button)
        headerStack.addArrangedSubview(iconView)
        headerStack.addArrangedSubview(textStack)
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            rootStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
            iconView.widthAnchor.constraint(equalToConstant: NativeSheetSettingsStyle.iconColumnWidth),
            iconView.heightAnchor.constraint(equalToConstant: NativeSheetSettingsStyle.iconColumnWidth),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        boundOptions = []
        valueChanged = nil
        button.menu = nil
    }

    func configure(item: NativeSheetItem, onValueChanged: @escaping (String) -> Void) {
        titleLabel.text = item.title
        subtitleLabel.text = item.subtitle
        subtitleLabel.isHidden = item.subtitle?.isEmpty ?? true
        iconView.contentMode = .center
        iconView.image = nativeSettingsSymbolImage(item.sfSymbol)?.withConfiguration(
            UIImage.SymbolConfiguration(
                pointSize: NativeSheetSettingsStyle.symbolPointSize(for: item.sfSymbol),
                weight: .regular,
                scale: .medium
            )
        )

        boundOptions = item.options
        valueChanged = onValueChanged
        let selectedId = (item.value as? String) ?? item.options.first?.id
        setSelectedTitle(Self.optionLabel(selectedId: selectedId, options: item.options))
        button.menu = UIMenu(children: item.options.map { option in
            UIAction(
                title: option.label,
                state: option.id == selectedId ? .on : .off
            ) { [weak self] _ in
                self?.setSelectedTitle(option.label)
                self?.valueChanged?(option.id)
            }
        })
    }

    private func setSelectedTitle(_ title: String) {
        var configuration = UIButton.Configuration.gray()
        configuration.title = title
        configuration.titleLineBreakMode = .byTruncatingTail
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        configuration.baseForegroundColor = NativeSheetTheme.shared.foreground
        configuration.cornerStyle = .medium
        button.configuration = configuration
    }

    private static func optionLabel(
        selectedId: String?,
        options: [NativeSheetOption]
    ) -> String {
        guard let selectedId else { return options.first?.label ?? nativeLocalized("native.select", "Select") }
        return options.first { $0.id == selectedId }?.label
            ?? options.first?.label
            ?? nativeLocalized("native.select", "Select")
    }
}

private final class NativeSheetMultilineTextTableViewCell: UITableViewCell, UITextViewDelegate {
    static let reuseId = "NativeSheetMultilineTextTableViewCell"

    private let stack = UIStackView()
    private let captionLabel = UILabel()
    private let textView = UITextView()
    private var onChange: ((String) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        NativeSheetSettingsStyle.applyCellStyle(self)
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        captionLabel.font = .preferredFont(forTextStyle: .caption1)
        captionLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        captionLabel.adjustsFontForContentSizeCategory = true
        captionLabel.numberOfLines = 0
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.layer.cornerCurve = .continuous
        textView.layer.cornerRadius = 12
        textView.backgroundColor = NativeSheetTheme.shared.input
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        textView.delegate = self
        textView.isScrollEnabled = false
        contentView.addSubview(stack)
        stack.addArrangedSubview(captionLabel)
        stack.addArrangedSubview(textView)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
            textView.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onChange = nil
        textView.text = ""
    }

    func configure(
        item: NativeSheetItem,
        value: String,
        onTextChanged: @escaping (String) -> Void
    ) {
        captionLabel.text = item.title
        textView.text = value
        textView.accessibilityLabel = item.title
        onChange = onTextChanged
    }

    func textViewDidChange(_ textView: UITextView) {
        onChange?(textView.text ?? "")
    }
}

private final class NativeSheetTextFieldTableViewCell: UITableViewCell {
    /// Text, account passwords and other secrets share no field: `SecretTextField` says why.
    static let reuseIds = ["NativeSheetTextCell", "NativeSheetPasswordCell", "NativeSheetSecretCell"]
    static func reuseId(for item: NativeSheetItem) -> String {
        reuseIds[item.kind != "secureTextField" ? 0 : item.passwordRole != nil ? 1 : 2]
    }

    private let stack = UIStackView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let textField: UITextField
    private var onChange: ((String) -> Void)?
    private var onDone: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        textField = reuseIdentifier == Self.reuseIds[2] ? SecretTextField() : UITextField()
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        NativeSheetSettingsStyle.applyCellStyle(self)

        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.textColor = NativeSheetTheme.shared.foreground
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0

        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        subtitleLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.numberOfLines = 0

        textField.font = .preferredFont(forTextStyle: .body)
        textField.adjustsFontForContentSizeCategory = true
        textField.backgroundColor = NativeSheetTheme.shared.input
        textField.layer.cornerRadius = 12
        textField.layer.cornerCurve = .continuous
        textField.clipsToBounds = true
        textField.textColor = NativeSheetTheme.shared.foreground
        textField.tintColor = NativeSheetTheme.shared.accent
        textField.returnKeyType = .done
        textField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 44))
        textField.leftViewMode = .always
        textField.rightView = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 44))
        textField.rightViewMode = .always
        textField.addAction(UIAction { [weak self] _ in
            self?.onChange?(self?.textField.text ?? "")
        }, for: .editingChanged)
        textField.addAction(UIAction { [weak self] _ in
            self?.onChange?(self?.textField.text ?? "")
        }, for: .editingDidEnd)
        textField.addAction(UIAction { [weak self] _ in
            self?.onChange?(self?.textField.text ?? "")
            self?.textField.resignFirstResponder()
            self?.onDone?()
        }, for: .primaryActionTriggered)

        contentView.addSubview(stack)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(subtitleLabel)
        stack.addArrangedSubview(textField)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
            textField.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onChange = nil
        onDone = nil
        textField.text = ""
        textField.placeholder = nil
    }

    /// What a secure field holds, for AutoFill: a one-time code is offered no
    /// saved password. It does not stop iOS from saving one; the field does.
    static func secureContentType(passwordRole: String?) -> UITextContentType {
        switch passwordRole {
        case "current": return .password
        case "newPassword": return .newPassword
        default: return .oneTimeCode
        }
    }

    func configure(
        item: NativeSheetItem,
        value: String,
        onTextChanged: @escaping (String) -> Void,
        onReturn: @escaping () -> Void
    ) {
        titleLabel.text = item.title
        subtitleLabel.text = item.subtitle
        subtitleLabel.isHidden = item.subtitle?.isEmpty ?? true
        textField.text = value
        textField.placeholder = item.placeholder
        textField.isSecureTextEntry = item.kind == "secureTextField"
        textField.textContentType = item.kind == "secureTextField"
            ? Self.secureContentType(passwordRole: item.passwordRole)
            : nil
        textField.autocorrectionType = item.kind == "secureTextField" ? .no : .yes
        textField.autocapitalizationType = item.kind == "secureTextField" ? .none : .sentences
        textField.keyboardType = .default
        switch item.keyboard {
        case "url":
            textField.keyboardType = .URL
            textField.textContentType = .URL
            textField.autocapitalizationType = .none
            textField.autocorrectionType = .no
        case "email":
            textField.keyboardType = .emailAddress
            textField.textContentType = .emailAddress
            textField.autocapitalizationType = .none
            textField.autocorrectionType = .no
        case "number":
            textField.keyboardType = .numberPad
            textField.autocorrectionType = .no
        case "decimal":
            // The number pad has no minus sign or decimal point.
            textField.keyboardType = .numbersAndPunctuation
            textField.autocorrectionType = .no
        default:
            break
        }
        textField.accessibilityLabel = item.title
        onChange = onTextChanged
        onDone = onReturn
    }
}

private final class NativeSheetReadOnlyTextTableViewCell: UITableViewCell {
    static let reuseId = "NativeSheetReadOnlyTextTableViewCell"

    private let stack = UIStackView()
    private let captionLabel = UILabel()
    private let textView = UITextView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        NativeSheetSettingsStyle.applyCellStyle(self)
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        captionLabel.font = .preferredFont(forTextStyle: .caption1)
        captionLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        captionLabel.adjustsFontForContentSizeCategory = true
        captionLabel.numberOfLines = 0
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        contentView.addSubview(stack)
        stack.addArrangedSubview(captionLabel)
        stack.addArrangedSubview(textView)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    func configure(item: NativeSheetItem) {
        captionLabel.text = item.title
        textView.text = (item.value as? String) ?? item.subtitle ?? ""
    }
}

/// A row of source code filling its page: monospaced, edited as is, with a
/// Tab key above the keyboard. Long lines wrap.
private final class NativeSheetCodeTableViewCell: UITableViewCell, UITextViewDelegate {
    static let reuseId = "NativeSheetCodeTableViewCell"

    private let textView = UITextView()
    private var onChange: ((String) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        NativeSheetSettingsStyle.applyCellStyle(self)
        textView.tintColor = NativeSheetTheme.shared.accent
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        // Code is typed as is.
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        // The person's own keyboard: a skill's instructions are prose, in
        // any language, beside code.
        textView.keyboardType = .default
        textView.alwaysBounceVertical = true
        setCode("")
        textView.delegate = self
        textView.inputAccessoryView = makeKeyBar()
        textView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
            textView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4),
            textView.topAnchor.constraint(equalTo: contentView.topAnchor),
            textView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    /// Tab, which the keyboard lacks, and a key putting the keyboard away.
    private func makeKeyBar() -> UIToolbar {
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        let tab = UIBarButtonItem(
            title: nativeLocalized("native.sheet.code.tab", "Tab"),
            primaryAction: UIAction { [weak self] _ in self?.insertTab() }
        )
        tab.accessibilityLabel = nativeLocalized("native.sheet.code.tab", "Tab")
        let done = UIBarButtonItem(
            systemItem: .done,
            primaryAction: UIAction { [weak self] _ in
                self?.textView.resignFirstResponder()
            }
        )
        bar.items = [tab, .flexibleSpace(), done]
        bar.sizeToFit()
        return bar
    }

    private func insertTab() {
        guard textView.isEditable else { return }
        textView.insertText("    ")
    }

    /// Long lines wrap; what a line wraps onto starts two columns in, so it
    /// reads as the same line rather than a new one.
    private func codeAttributes() -> [NSAttributedString.Key: Any] {
        // Scaled here rather than by the text view, so the indent follows a
        // new text size with it.
        let font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: UIFont.monospacedSystemFont(ofSize: 15, weight: .regular),
            compatibleWith: traitCollection
        )
        let paragraph = NSMutableParagraphStyle()
        paragraph.headIndent = ("  " as NSString).size(withAttributes: [.font: font]).width
        return [
            .font: font,
            .foregroundColor: NativeSheetTheme.shared.foreground,
            .paragraphStyle: paragraph,
        ]
    }

    private func setCode(_ value: String) {
        let selection = textView.selectedRange
        let attributes = codeAttributes()
        textView.attributedText = NSAttributedString(string: value, attributes: attributes)
        textView.typingAttributes = attributes
        let length = (value as NSString).length
        if selection.location <= length {
            textView.selectedRange = NSRange(
                location: selection.location,
                length: min(selection.length, length - selection.location)
            )
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // A new text size moves the wrapped lines' indent with it.
        if previousTraitCollection?.preferredContentSizeCategory
            != traitCollection.preferredContentSizeCategory {
            setCode(textView.text ?? "")
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onChange = nil
        setCode("")
    }

    func configure(
        item: NativeSheetItem,
        value: String,
        onTextChanged: @escaping (String) -> Void
    ) {
        if textView.text != value { setCode(value) }
        textView.isEditable = !item.disabled
        textView.accessibilityLabel = item.title
        onChange = onTextChanged
    }

    func textViewDidChange(_ textView: UITextView) {
        onChange?(textView.text ?? "")
    }
}

/// One line of a comparison between two texts: monospaced, a − or + glyph
/// in front, and a tinted band for a line removed or added. VoiceOver reads
/// the row's subtitle, which says what happened to the line.
private final class NativeSheetDiffLineTableViewCell: UITableViewCell {
    static let reuseId = "NativeSheetDiffLineTableViewCell"

    private let band = UIView()
    private let glyphLabel = UILabel()
    private let lineLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        NativeSheetSettingsStyle.applyCellStyle(self)
        let font = UIFontMetrics(forTextStyle: .callout).scaledFont(
            for: .monospacedSystemFont(ofSize: 15, weight: .regular)
        )
        band.translatesAutoresizingMaskIntoConstraints = false
        glyphLabel.translatesAutoresizingMaskIntoConstraints = false
        lineLabel.translatesAutoresizingMaskIntoConstraints = false
        glyphLabel.font = font
        glyphLabel.adjustsFontForContentSizeCategory = true
        glyphLabel.setContentHuggingPriority(.required, for: .horizontal)
        glyphLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        lineLabel.font = font
        lineLabel.adjustsFontForContentSizeCategory = true
        lineLabel.numberOfLines = 0
        lineLabel.lineBreakMode = .byCharWrapping
        contentView.addSubview(band)
        contentView.addSubview(glyphLabel)
        contentView.addSubview(lineLabel)
        NSLayoutConstraint.activate([
            band.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            band.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            band.topAnchor.constraint(equalTo: contentView.topAnchor),
            band.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            glyphLabel.leadingAnchor.constraint(
                equalTo: contentView.layoutMarginsGuide.leadingAnchor
            ),
            glyphLabel.firstBaselineAnchor.constraint(equalTo: lineLabel.firstBaselineAnchor),
            lineLabel.leadingAnchor.constraint(equalTo: glyphLabel.trailingAnchor, constant: 8),
            lineLabel.trailingAnchor.constraint(
                equalTo: contentView.layoutMarginsGuide.trailingAnchor
            ),
            lineLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            lineLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
        ])
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) {
        nil
    }

    func configure(item: NativeSheetItem) {
        // Styled on each use, so a row drawn again after the theme changed
        // takes the new colours with its text.
        NativeSheetSettingsStyle.applyCellStyle(self)
        let change = item.value as? String
        let tint: UIColor? = switch change {
        case "added": .systemGreen
        case "removed": .systemRed
        default: nil
        }
        glyphLabel.text = switch change {
        case "added": "+"
        case "removed": "\u{2212}"
        default: " "
        }
        glyphLabel.textColor = tint ?? NativeSheetTheme.shared.secondaryForeground
        // An empty line keeps its height.
        lineLabel.text = item.title.isEmpty ? " " : item.title
        lineLabel.textColor = change == "context"
            ? NativeSheetTheme.shared.secondaryForeground
            : NativeSheetTheme.shared.foreground
        band.backgroundColor = tint?.withAlphaComponent(0.14) ?? .clear
        accessibilityLabel = item.subtitle ?? item.title
    }
}

/// The value of a date or time row: local wall-clock time as ISO 8601
/// without a zone, so a set time reads the same in Dart and here.
private enum NativeSheetDateValue {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        // Follows the device's zone as it changes, as the picker does, so a
        // set time is not shifted after travel with the app open.
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }()

    static func date(from value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        // Fractional seconds are no part of a wall-clock setting.
        let whole = text.split(separator: ".").first.map(String.init) ?? text
        return formatter.date(from: whole)
    }

    static func string(from date: Date) -> String {
        formatter.string(from: date)
    }
}

private final class NativeSheetSliderTableViewCell: UITableViewCell {
    static let reuseId = "NativeSheetSliderTableViewCell"

    private let stack = UIStackView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let slider = UISlider()
    private let valueLabel = UILabel()
    private var boundItem: NativeSheetItem?
    private var onCommit: ((Double) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        NativeSheetSettingsStyle.applyCellStyle(self)
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        subtitleLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.numberOfLines = 0
        valueLabel.font = .preferredFont(forTextStyle: .body)
        valueLabel.adjustsFontForContentSizeCategory = true
        valueLabel.textAlignment = .natural
        valueLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        slider.addTarget(self, action: #selector(sliderEditingChanged), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderReleased), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        contentView.addSubview(stack)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(subtitleLabel)
        stack.addArrangedSubview(slider)
        stack.addArrangedSubview(valueLabel)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        boundItem = nil
        onCommit = nil
    }

    func configure(item: NativeSheetItem, onValueCommitted: @escaping (Double) -> Void) {
        boundItem = item
        onCommit = onValueCommitted
        titleLabel.text = item.title
        if let subtitle = item.subtitle, !subtitle.isEmpty {
            subtitleLabel.text = subtitle
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.isHidden = true
        }

        let minV = Float(item.sliderMin ?? 0)
        let maxV = Float(item.sliderMax ?? 1)
        slider.minimumValue = minV
        slider.maximumValue = maxV

        var current = item.sliderNumericValue
        if let mn = item.sliderMin, let mx = item.sliderMax {
            current = min(mx, max(mn, current))
        }
        slider.value = Float(current)
        refreshValueLabel(for: item, value: current)
        valueLabel.textAlignment = .right
    }

    private func refreshValueLabel(for item: NativeSheetItem, value: Double) {
        switch item.id {
        case "stt-silence-duration":
            valueLabel.text = String(format: "%.1fs", value / 1000)
        default:
            valueLabel.text = String(format: "%.2f", value)
        }
    }

    @objc private func sliderEditingChanged() {
        guard let item = boundItem else { return }
        let value = Double(slider.value)
        refreshValueLabel(for: item, value: value)
    }

    @objc private func sliderReleased() {
        guard let item = boundItem else { return }
        var v = Double(slider.value)
        if let mn = item.sliderMin, let mx = item.sliderMax, let div = item.sliderDivisions, div > 0 {
            let step = (mx - mn) / Double(div)
            v = mn + (round((v - mn) / step) * step)
            v = min(mx, max(mn, v))
            slider.value = Float(v)
        }
        refreshValueLabel(for: item, value: v)
        onCommit?(v)
    }
}

private func clearArrangedSubviews(from stack: UIStackView) {
    for view in stack.arrangedSubviews {
        stack.removeArrangedSubview(view)
        view.removeFromSuperview()
    }
}

private func nativeChipConfiguration(
    title: String,
    image: UIImage?,
    foregroundColor: UIColor
) -> UIButton.Configuration {
    var configuration = UIButton.Configuration.gray()
    configuration.title = title
    configuration.image = image
    configuration.imagePadding = image == nil ? 0 : 6
    configuration.baseForegroundColor = foregroundColor
    configuration.buttonSize = .small
    configuration.cornerStyle = .capsule
    configuration.titleLineBreakMode = .byTruncatingTail
    configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
        pointSize: 12,
        weight: .medium
    )
    configuration.contentInsets = NSDirectionalEdgeInsets(
        top: 4,
        leading: 8,
        bottom: 4,
        trailing: 8
    )
    return configuration
}

private final class NativeSheetQueryChipButton: UIButton {
    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel?.font = .preferredFont(forTextStyle: .caption1)
        titleLabel?.adjustsFontForContentSizeCategory = true
        titleLabel?.numberOfLines = 1
        titleLabel?.lineBreakMode = .byTruncatingTail
        contentHorizontalAlignment = .leading
        isUserInteractionEnabled = false
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func configure(title: String) {
        configuration = nativeChipConfiguration(
            title: title,
            image: UIImage(systemName: "magnifyingglass"),
            foregroundColor: NativeSheetTheme.shared.secondaryForeground
        )
    }
}

private final class NativeSheetFaviconView: UIView {
    private let imageView = UIImageView()
    private let fallbackView = UIView()
    private let fallbackIconView = UIImageView()
    private var expectedImageUrl: String?
    private var imageLoadToken: NativeSheetImageLoadToken?

    init(side: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
        layer.cornerRadius = side / 2
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = NativeSheetTheme.shared.border.cgColor
        clipsToBounds = true
        backgroundColor = NativeSheetTheme.shared.surface

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFill
        imageView.isHidden = true
        addSubview(imageView)

        fallbackView.translatesAutoresizingMaskIntoConstraints = false
        fallbackView.backgroundColor = NativeSheetTheme.shared.input
        addSubview(fallbackView)

        fallbackIconView.translatesAutoresizingMaskIntoConstraints = false
        fallbackIconView.contentMode = .scaleAspectFit
        fallbackIconView.tintColor = NativeSheetTheme.shared.icon
        fallbackView.addSubview(fallbackIconView)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            fallbackView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            fallbackView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            fallbackView.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            fallbackView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            fallbackIconView.centerXAnchor.constraint(equalTo: fallbackView.centerXAnchor),
            fallbackIconView.centerYAnchor.constraint(equalTo: fallbackView.centerYAnchor),
            fallbackIconView.widthAnchor.constraint(equalTo: fallbackView.widthAnchor, multiplier: 0.6),
            fallbackIconView.heightAnchor.constraint(equalTo: fallbackView.heightAnchor, multiplier: 0.6),
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        imageLoadToken?.cancel()
    }

    func configure(rawUrl: String?, faviconUrl: String?, fallbackSystemName: String) {
        imageLoadToken?.cancel()
        imageLoadToken = nil
        expectedImageUrl = faviconUrl ?? NativeSheetURLFormatting.googleFaviconUrl(rawUrl: rawUrl, size: 32)
        imageView.image = nil
        imageView.isHidden = true
        fallbackView.isHidden = false
        fallbackIconView.image = UIImage(systemName: fallbackSystemName)

        guard let imageUrl = expectedImageUrl else { return }
        imageLoadToken = NativeSheetImageLoader.load(
            rawUrl: imageUrl,
            targetPixelSize: 96
        ) { [weak self] image in
            guard let self, self.expectedImageUrl == imageUrl else { return }
            self.imageView.image = image
            self.imageView.isHidden = false
            self.fallbackView.isHidden = true
        }
    }
}

private final class NativeSheetLinkChipButton: UIButton {
    private var actionUrl: URL?
    private var onOpen: ((URL) -> Void)?
    private var expectedImageUrl: String?
    private var imageLoadToken: NativeSheetImageLoadToken?

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel?.font = .preferredFont(forTextStyle: .caption1)
        titleLabel?.adjustsFontForContentSizeCategory = true
        titleLabel?.numberOfLines = 1
        titleLabel?.lineBreakMode = .byTruncatingTail
        contentHorizontalAlignment = .leading
        addAction(
            UIAction { [weak self] _ in
                guard let self, let actionUrl = self.actionUrl else { return }
                self.onOpen?(actionUrl)
            },
            for: .touchUpInside
        )
    }

    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        imageLoadToken?.cancel()
    }

    func configure(link: NativeSheetLink, onOpen: @escaping (URL) -> Void) {
        imageLoadToken?.cancel()
        imageLoadToken = nil
        self.onOpen = onOpen
        actionUrl = link.url
        expectedImageUrl = link.faviconUrl
            ?? NativeSheetURLFormatting.googleFaviconUrl(rawUrl: link.rawUrl, size: 16)

        let buttonConfiguration = nativeChipConfiguration(
            title: link.title ?? NativeSheetURLFormatting.displayLabel(for: link.rawUrl),
            image: UIImage(systemName: "globe"),
            foregroundColor: NativeSheetTheme.shared.foreground
        )
        configuration = buttonConfiguration
        isEnabled = link.url != nil
        alpha = link.url == nil ? 0.75 : 1

        guard let imageUrl = expectedImageUrl else { return }
        imageLoadToken = NativeSheetImageLoader.load(
            rawUrl: imageUrl,
            targetPixelSize: 48
        ) { [weak self] image in
            guard let self, self.expectedImageUrl == imageUrl else { return }
            var updated = self.configuration ?? buttonConfiguration
            updated.image = image.withRenderingMode(.alwaysOriginal)
            self.configuration = updated
        }
    }
}
private final class NativeSheetSourceTableViewCell: UITableViewCell {
    static let reuseId = "NativeSheetSourceTableViewCell"

    override func layoutSubviews() {
        super.layoutSubviews()
        NativeSheetSettingsStyle.alignSeparator(of: self, toLeadingOf: textStack)
    }

    private let rootStack = UIStackView()
    private let headerStack = UIStackView()
    private let indexLabel = UILabel()
    private let faviconView = NativeSheetFaviconView(side: NativeSheetSettingsStyle.iconSize)
    private let textStack = UIStackView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let snippetLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        NativeSheetSettingsStyle.applyCellStyle(self)
        rootStack.axis = .vertical
        rootStack.spacing = 6
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        headerStack.axis = .horizontal
        headerStack.alignment = .top
        headerStack.spacing = NativeSheetSettingsStyle.iconSpacing

        indexLabel.font = UIFontMetrics(forTextStyle: .caption1)
            .scaledFont(for: .systemFont(ofSize: 12, weight: .semibold))
        indexLabel.adjustsFontForContentSizeCategory = true
        indexLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        indexLabel.textAlignment = .natural
        indexLabel.setContentHuggingPriority(.required, for: .horizontal)
        indexLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        textStack.axis = .vertical
        textStack.spacing = 3
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        titleLabel.font = UIFontMetrics(forTextStyle: .body)
            .scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = NativeSheetTheme.shared.foreground
        titleLabel.numberOfLines = 2

        detailLabel.font = .preferredFont(forTextStyle: .caption1)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        detailLabel.numberOfLines = 1
        detailLabel.lineBreakMode = .byTruncatingMiddle

        snippetLabel.font = .preferredFont(forTextStyle: .footnote)
        snippetLabel.adjustsFontForContentSizeCategory = true
        snippetLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        snippetLabel.numberOfLines = 4

        contentView.addSubview(rootStack)
        rootStack.addArrangedSubview(headerStack)
        rootStack.addArrangedSubview(snippetLabel)
        headerStack.addArrangedSubview(indexLabel)
        headerStack.addArrangedSubview(faviconView)
        headerStack.addArrangedSubview(textStack)
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(detailLabel)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            rootStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
            indexLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 18),
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    func configure(item: NativeSheetItem) {
        titleLabel.text = item.title
        detailLabel.text = item.sourceDisplayUrl ?? item.sourceDisplayType
        detailLabel.isHidden = detailLabel.text?.isEmpty ?? true
        snippetLabel.text = item.sourceDisplaySnippet
        snippetLabel.isHidden = snippetLabel.text?.isEmpty ?? true

        if let sourceIndex = item.sourceIndex {
            indexLabel.text = "\(sourceIndex)."
            indexLabel.isHidden = false
        } else {
            indexLabel.text = nil
            indexLabel.isHidden = true
        }

        let fallbackSymbol = item.url == nil ? "doc.text" : "globe"
        faviconView.configure(
            rawUrl: item.sourceDisplayUrl,
            faviconUrl: item.faviconUrl,
            fallbackSystemName: fallbackSymbol
        )

        accessoryType = item.url == nil ? .none : .disclosureIndicator
        selectionStyle = item.url == nil ? .none : .default
        NativeSheetSettingsStyle.applyCellStyle(self)
    }
}

private final class NativeSheetStatusTableViewCell: UITableViewCell {
    static let reuseId = "NativeSheetStatusTableViewCell"

    override func layoutSubviews() {
        super.layoutSubviews()
        NativeSheetSettingsStyle.alignSeparator(of: self, toLeadingOf: contentStack)
    }

    private let rootStack = UIStackView()
    private let headerStack = UIStackView()
    private let iconView = UIImageView()
    private let contentStack = UIStackView()
    private let titleLabel = UILabel()
    private let querySectionLabel = UILabel()
    private let queryStack = UIStackView()
    private let linkSectionLabel = UILabel()
    private let linkStack = UIStackView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        NativeSheetSettingsStyle.applyCellStyle(self)

        rootStack.axis = .vertical
        rootStack.spacing = 10
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        headerStack.axis = .horizontal
        headerStack.alignment = .top
        headerStack.spacing = NativeSheetSettingsStyle.iconSpacing

        iconView.tintColor = NativeSheetTheme.shared.icon
        iconView.contentMode = .scaleAspectFit
        iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
            pointSize: NativeSheetSettingsStyle.iconSize,
            weight: .regular
        )
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        contentStack.axis = .vertical
        contentStack.spacing = 6
        contentStack.alignment = .fill

        titleLabel.font = UIFontMetrics(forTextStyle: .body)
            .scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = NativeSheetTheme.shared.foreground
        titleLabel.numberOfLines = 0

        querySectionLabel.text = nativeLocalized("native.sheet.searches", "Searches")
        querySectionLabel.font = .preferredFont(forTextStyle: .caption1)
        querySectionLabel.adjustsFontForContentSizeCategory = true
        querySectionLabel.textColor = NativeSheetTheme.shared.secondaryForeground

        queryStack.axis = .vertical
        queryStack.spacing = 6
        queryStack.alignment = .leading

        linkSectionLabel.text = nativeLocalized("native.sheet.sources", "Sources")
        linkSectionLabel.font = .preferredFont(forTextStyle: .caption1)
        linkSectionLabel.adjustsFontForContentSizeCategory = true
        linkSectionLabel.textColor = NativeSheetTheme.shared.secondaryForeground

        linkStack.axis = .vertical
        linkStack.spacing = 6
        linkStack.alignment = .leading

        contentView.addSubview(rootStack)
        rootStack.addArrangedSubview(headerStack)
        headerStack.addArrangedSubview(iconView)
        headerStack.addArrangedSubview(contentStack)
        contentStack.addArrangedSubview(titleLabel)
        contentStack.addArrangedSubview(querySectionLabel)
        contentStack.addArrangedSubview(queryStack)
        contentStack.addArrangedSubview(linkSectionLabel)
        contentStack.addArrangedSubview(linkStack)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            rootStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
            iconView.widthAnchor.constraint(equalToConstant: NativeSheetSettingsStyle.iconSize),
            iconView.heightAnchor.constraint(equalToConstant: NativeSheetSettingsStyle.iconSize),
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearArrangedSubviews(from: queryStack)
        clearArrangedSubviews(from: linkStack)
    }

    func configure(
        item: NativeSheetItem,
        onOpenLink: @escaping (URL) -> Void
    ) {
        titleLabel.text = item.title
        let symbolName = item.pending ? "circle.dotted" : "circle.fill"
        iconView.image = UIImage(systemName: symbolName)
        iconView.tintColor = item.pending
            ? NativeSheetTheme.shared.accent
            : NativeSheetTheme.shared.icon

        clearArrangedSubviews(from: queryStack)
        clearArrangedSubviews(from: linkStack)

        for query in item.queries {
            let chip = NativeSheetQueryChipButton(frame: .zero)
            chip.configure(title: query)
            queryStack.addArrangedSubview(chip)
        }
        querySectionLabel.isHidden = item.queries.isEmpty
        queryStack.isHidden = item.queries.isEmpty

        for link in item.links {
            let button = NativeSheetLinkChipButton(frame: .zero)
            button.configure(link: link, onOpen: onOpenLink)
            linkStack.addArrangedSubview(button)
        }
        linkSectionLabel.isHidden = item.links.isEmpty
        linkStack.isHidden = item.links.isEmpty
    }
}

/// A Settings page drawn from [payload], acting on nothing, for tests.
func makeNativeDetailPageForTesting(
    _ payload: [String: Any],
    onControlChanged: @escaping (String, Any?) -> Void = { _, _ in }
) -> UITableViewController? {
    NativeDetailTableViewController.makeForTesting(
        payload,
        onControlChanged: onControlChanged
    )
}

/// Gives [page] (made by [makeNativeDetailPageForTesting]) the page
/// [payload], as Dart sending it again does, for tests.
func applyNativeDetailPageForTesting(_ page: UITableViewController, _ payload: [String: Any]) {
    guard let page = page as? NativeDetailTableViewController,
          let detail = NativeSheetDetail(payload)
    else { return }
    page.applyUpdatedDetail(detail)
}

/// Lets [page] come back as a leave of it was let go of, for tests.
func resumeNativeDetailPageForTesting(_ page: UITableViewController) {
    (page as? NativeDetailTableViewController)?.resumeSearch()
}

/// Starts [page] leaving, as a back swipe does, for tests.
func leaveNativeDetailPageForTesting(_ page: UITableViewController) {
    (page as? NativeDetailTableViewController)?.startLeavingForTesting()
}

private final class NativeDetailTableViewController: UITableViewController, NativeSheetLeaveGuarding {
    private var detail: NativeSheetDetail
    private let canNavigate: (NativeSheetItem) -> Bool
    private let onSelect: (NativeSheetItem) -> Void
    private let sendControlChange: (NativeSheetItem, Any?) -> Void
    /// Whether anything changed on the page since it appeared. On a page
    /// that confirms with Done, those changes wait in Dart until then.
    private var controlEdits = false
    private let onReorder: (String, [String]) -> Void
    private let onConfirmAction: (String) -> Void
    private let onClose: () -> Void
    private var pendingTextValues: [String: String] = [:]
    private var committedTextValues: [String: String] = [:]
    /// Choices made in tiles and menu rows since Dart last sent the page. A
    /// choice such as Dark re-themes the sheet, which reloads its rows before
    /// any new rows arrive, and a speed is not sent back at all, so the rows
    /// draw this rather than the value they came with.
    private var chosenOptionValues: [String: String] = [:]
    /// Dates and times set in their pickers since Dart last sent the page. A
    /// result sheet keeps them without sending the page back, so a row drawn
    /// again (scrolled away and back) shows this, not the value it came with.
    private var chosenDateValues: [String: String] = [:]

    /// The page's search bar, kept above its rows as the list's filter.
    private var searchController: UISearchController?
    /// The query Dart last put in the search bar; text typed since stays
    /// until Dart sends another.
    private var shownSearchValue: String?
    /// Queries sent that the page has not echoed yet, oldest first,
    /// trimmed as the page echoes them.
    private var unechoedSearchQueries: [String] = []
    /// The query the search bar last sent, trimmed: what the page was last
    /// asked for since it last showed a query of its own.
    private var lastSentSearchQuery: String?
    private var searchDebounce: Timer?
    /// Set as the page is popped or its sheet closes: it sends no search.
    private var leaving = false
    /// The query waiting for typing to pause, kept when a back swipe drops
    /// its wait: a swipe let go of sends it after all.
    private var pendingSearchQuery: String?

    /// The page's month grid, the table's header, with its single-day
    /// selection.
    private var calendarView: UICalendarView?
    private var calendarSelection: UICalendarSelectionSingleDate?
    /// The month Dart last asked for (`yyyy-MM-dd`); the month the person
    /// paged to since stays until Dart asks for another.
    private var askedCalendarMonth: String?
    /// The month the grid shows now.
    private var visibleCalendarMonth: String?
    /// The width the header was last sized for.
    private var calendarHeaderWidth: CGFloat = 0

    var detailId: String { detail.id }

    private var tableSections: [NativeSheetSection] {
        if !detail.sections.isEmpty {
            return detail.sections
        }

        var sections = [
            NativeSheetSection(
                title: nil,
                footer: detail.subtitle,
                items: detail.items.filter { !$0.destructive }
            ),
        ].filter { !$0.items.isEmpty }

        let destructiveItems = detail.items.filter(\.destructive)
        if !destructiveItems.isEmpty {
            sections.append(
                NativeSheetSection(title: nil, footer: nil, items: destructiveItems)
            )
        }

        return sections
    }

    init(
        detail: NativeSheetDetail,
        canNavigate: @escaping (NativeSheetItem) -> Bool,
        onSelect: @escaping (NativeSheetItem) -> Void,
        onControlChanged: @escaping (NativeSheetItem, Any?) -> Void,
        onReorder: @escaping (String, [String]) -> Void,
        onConfirmAction: @escaping (String) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.detail = detail
        self.canNavigate = canNavigate
        self.onSelect = onSelect
        self.sendControlChange = onControlChanged
        self.onReorder = onReorder
        self.onConfirmAction = onConfirmAction
        self.onClose = onClose
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) {
        nil
    }

    fileprivate static func makeForTesting(
        _ payload: [String: Any],
        onControlChanged: @escaping (String, Any?) -> Void
    ) -> UITableViewController? {
        guard let detail = NativeSheetDetail(payload) else { return nil }
        let controller = NativeDetailTableViewController(
            detail: detail,
            canNavigate: { _ in false },
            onSelect: { _ in },
            onControlChanged: { item, value in onControlChanged(item.id, value) },
            onReorder: { _, _ in },
            onConfirmAction: { _ in },
            onClose: {}
        )
        controller.loadViewIfNeeded()
        return controller
    }

    private func onControlChanged(_ item: NativeSheetItem, _ value: Any?) {
        controlEdits = true
        // Text typed on the page goes first: the change can describe the
        // page again, which would drop it.
        if !Self.textKinds.contains(item.kind) {
            commitPendingTextChanges()
        }
        sendControlChange(item, value)
    }

    private static let textKinds: Set<String> = [
        "textField", "secureTextField", "multilineTextField",
    ]

    /// Unsaved changes: text not yet done, or, on a page that confirms with
    /// Done, anything changed since it appeared. Only a page with a discard
    /// question holds them back.
    var blocksLeaving: Bool {
        guard detail.discardPrompt != nil else { return false }
        let confirms = detail.confirmActionId.map { !$0.isEmpty } ?? false
        return detail.edited
            || !pendingTextValues.isEmpty
            || (confirms && controlEdits)
    }

    var asksBeforeDiscarding: Bool { detail.discardPrompt != nil }

    var holdsUnfinishedText: Bool { !pendingTextValues.isEmpty }

    /// Asks the page's discard question, then runs [leave] once the user
    /// chooses to discard; leaves at once when nothing would be lost. With
    /// [always], a page it opened holds the changes, so it asks regardless.
    func askBeforeLeaving(always: Bool, then leave: @escaping () -> Void) {
        guard always || blocksLeaving, let prompt = detail.discardPrompt else {
            leave()
            return
        }
        // The page asking may sit under the page on top; the question shows
        // over the sheet either way.
        let presenter: UIViewController = navigationController ?? self
        presenter.view.endEditing(true)
        let alert = UIAlertController(
            title: prompt.title,
            message: prompt.message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: prompt.keepLabel, style: .cancel))
        alert.addAction(UIAlertAction(
            title: prompt.discardLabel,
            style: .destructive
        ) { [weak self] _ in
            self?.dropUnsavedChanges()
            leave()
        })
        presenter.present(alert, animated: true)
    }

    func dropUnsavedChanges() {
        pendingTextValues.removeAll()
        controlEdits = false
    }

    /// Puts the page's search bar in its navigation item, always shown, so
    /// it reads as the list's filter. Text being typed stays when the page
    /// is described again; only a new query from Dart replaces it.
    private func configureSearch() {
        guard let search = detail.search else {
            if searchController != nil {
                navigationItem.searchController = nil
                searchController = nil
                shownSearchValue = nil
                // A search bar made again shows the query it is given, and
                // nothing typed into this one is searched for later.
                unechoedSearchQueries.removeAll()
                lastSentSearchQuery = nil
                searchDebounce?.invalidate()
                searchDebounce = nil
                pendingSearchQuery = nil
            }
            return
        }
        let controller: UISearchController
        if let existing = searchController {
            controller = existing
        } else {
            controller = UISearchController(searchResultsController: nil)
            controller.obscuresBackgroundDuringPresentation = false
            controller.hidesNavigationBarDuringPresentation = false
            controller.searchBar.delegate = self
            searchController = controller
            navigationItem.searchController = controller
            navigationItem.hidesSearchBarWhenScrolling = false
            definesPresentationContext = true
        }
        controller.searchBar.placeholder = search.placeholder
        if search.value != shownSearchValue {
            shownSearchValue = search.value
            // The page echoes a query trimmed; what is typed (a trailing
            // space included) stays. Only a query from elsewhere -- Show All
            // -- replaces it, and the send waiting for typing to pause goes.
            let trimmed = { (text: String?) in
                (text ?? "").trimmingCharacters(in: .whitespaces)
            }
            // An echo of a query sent -- the last or an earlier one answered
            // late -- leaves what is typed alone.
            if let echo = unechoedSearchQueries.firstIndex(of: trimmed(search.value)) {
                // Only this one: an earlier query answered later is still
                // known as an echo.
                unechoedSearchQueries.remove(at: echo)
            } else {
                // The page's own query: it is what the page was last asked.
                lastSentSearchQuery = nil
                if trimmed(controller.searchBar.text) != trimmed(search.value) {
                    // What was typed and not yet sent is dropped with it, so
                    // coming back to the page does not search for it.
                    searchDebounce?.invalidate()
                    searchDebounce = nil
                    pendingSearchQuery = nil
                    unechoedSearchQueries.removeAll()
                    controller.searchBar.text = search.value
                }
            }
        }
    }

    /// Keeps the page's month grid above its rows, as the table's header:
    /// the month Dart asks for, the chosen day selected, and a mark under
    /// each day that holds something. [previous] is what the page showed
    /// before, so only days whose marks changed are drawn again.
    private func configureCalendar(previous: NativeSheetMonthCalendar?) {
        guard let calendar = detail.calendar else {
            if calendarView != nil {
                tableView.tableHeaderView = nil
                calendarView = nil
                calendarSelection = nil
                askedCalendarMonth = nil
                visibleCalendarMonth = nil
            }
            return
        }
        let animated = !UIAccessibility.isReduceMotionEnabled
            && view.window != nil
        let grid: UICalendarView
        if let existing = calendarView {
            grid = existing
        } else {
            grid = UICalendarView()
            grid.fontDesign = .default
            grid.backgroundColor = .clear
            grid.delegate = self
            let selection = UICalendarSelectionSingleDate(delegate: self)
            grid.selectionBehavior = selection
            calendarSelection = selection
            grid.translatesAutoresizingMaskIntoConstraints = false
            let header = UIView()
            header.backgroundColor = .clear
            header.addSubview(grid)
            NSLayoutConstraint.activate([
                grid.topAnchor.constraint(equalTo: header.topAnchor),
                grid.bottomAnchor.constraint(equalTo: header.bottomAnchor),
                grid.leadingAnchor.constraint(
                    equalTo: header.leadingAnchor,
                    constant: 16
                ),
                grid.trailingAnchor.constraint(
                    equalTo: header.trailingAnchor,
                    constant: -16
                ),
            ])
            calendarView = grid
            calendarHeaderWidth = 0
            tableView.tableHeaderView = header
        }
        // The app's language for the month and weekday names, which may not
        // be the device's; the days stay Gregorian, as the rows' are.
        let gridLocale = calendar.locale ?? Locale.current
        var gridCalendar = NativeSheetMonthCalendar.gregorian
        gridCalendar.locale = gridLocale
        if grid.locale != gridLocale { grid.locale = gridLocale }
        if grid.calendar != gridCalendar { grid.calendar = gridCalendar }
        let asked = NativeSheetMonthCalendar.key(calendar.month)
        if asked != askedCalendarMonth {
            askedCalendarMonth = asked
            if asked != visibleCalendarMonth {
                // Shown before the grid says so, so the change it reports
                // for this is not sent back as the person's.
                visibleCalendarMonth = asked
                grid.setVisibleDateComponents(
                    calendar.month,
                    animated: animated && calendarHeaderWidth > 0
                )
            }
        }
        let selected = calendarSelection?.selectedDate
            .flatMap(NativeSheetMonthCalendar.key)
        if selected != NativeSheetMonthCalendar.key(calendar.selectedDay) {
            calendarSelection?.setSelected(calendar.selectedDay, animated: animated)
        }
        if let previous {
            let changed = Set(previous.marks.keys)
                .union(calendar.marks.keys)
                .filter { previous.marks[$0] != calendar.marks[$0] }
                .compactMap(NativeSheetMonthCalendar.components)
            if !changed.isEmpty {
                grid.reloadDecorations(forDateComponents: changed, animated: animated)
            }
        }
        layoutCalendarHeader(force: true)
    }

    /// Sizes the month grid's header to the table's width, as its height
    /// follows the width and the text size.
    private func layoutCalendarHeader(force: Bool = false) {
        guard calendarView != nil, let header = tableView.tableHeaderView else {
            return
        }
        let width = tableView.bounds.width
        guard width > 0, force || width != calendarHeaderWidth else { return }
        calendarHeaderWidth = width
        let height = header.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        guard header.frame.size != CGSize(width: width, height: height) else {
            return
        }
        header.frame = CGRect(x: 0, y: 0, width: width, height: height)
        tableView.tableHeaderView = header
    }

    /// Sends a change of the month grid: `:month` with the month paged to,
    /// or `:day` with the day chosen.
    fileprivate func sendCalendarChange(_ suffix: String, _ day: String) {
        guard let calendar = detail.calendar,
              let item = NativeSheetItem([
                  "id": calendar.id + suffix,
                  "title": calendar.id,
                  "kind": "calendar",
              ])
        else { return }
        sendControlChange(item, day)
    }

    /// The grid shows another month: one the person paged to is sent; the
    /// one Dart just asked for is not.
    fileprivate func calendarMonthPaged(_ components: DateComponents) {
        var month = components
        month.day = 1
        guard let key = NativeSheetMonthCalendar.key(month),
              key != visibleCalendarMonth
        else { return }
        visibleCalendarMonth = key
        sendCalendarChange(":month", key)
    }

    fileprivate func calendarMarkColors(
        _ components: DateComponents
    ) -> [UIColor] {
        guard let key = NativeSheetMonthCalendar.key(components),
              let colors = detail.calendar?.marks[key]
        else { return [] }
        return colors.prefix(3).map(nativeSheetColor)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutCalendarHeader()
        refreshCodeRowHeight()
    }

    // -- A page of code ---------------------------------------------------------

    /// Whether the page is one row of code, which fills it.
    private var isCodePage: Bool {
        let items = detail.allItems
        return items.count == 1 && items[0].kind == "code"
    }

    /// How much of the table the keyboard covers.
    private var keyboardOverlap: CGFloat = 0
    private var codeRowHeight: CGFloat = 0
    private var codeKeyboardObserver: NSObjectProtocol?

    /// A page of code does not scroll: its row fills what the keyboard
    /// leaves, and the code scrolls inside it.
    private func configureCodePage() {
        tableView.isScrollEnabled = !isCodePage
        // A page patched into one that is not code needs no keyboard watch.
        if !isCodePage, let observer = codeKeyboardObserver {
            NotificationCenter.default.removeObserver(observer)
            codeKeyboardObserver = nil
            keyboardOverlap = 0
        }
        guard isCodePage, codeKeyboardObserver == nil else { return }
        codeKeyboardObserver = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey]
                      as? NSValue)?.cgRectValue,
                  let window = self.tableView.window
            else { return }
            let table = self.tableView.convert(self.tableView.bounds, to: window)
            let keyboard = window.convert(end, from: window.screen.coordinateSpace)
            self.keyboardOverlap = max(0, table.maxY - keyboard.minY)
            self.refreshCodeRowHeight()
        }
    }

    private func codeRowHeightNow() -> CGFloat {
        let top = tableView.adjustedContentInset.top
        let bottom = max(keyboardOverlap, tableView.safeAreaInsets.bottom)
        let room = tableView.bounds.height - top - bottom - 32
        // Above the keyboard, the row fits what is left, however little: the
        // page does not scroll, so a taller row would hide its end.
        return keyboardOverlap > 0 ? max(44, room) : max(160, room)
    }

    deinit {
        if let observer = codeKeyboardObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Fits the row of code to the room there is, as the page or the
    /// keyboard changes size.
    private func refreshCodeRowHeight() {
        guard isCodePage else { return }
        let height = codeRowHeightNow()
        guard abs(height - codeRowHeight) > 0.5 else { return }
        codeRowHeight = height
        UIView.performWithoutAnimation {
            tableView.performBatchUpdates(nil)
        }
        tableView.setContentOffset(
            CGPoint(x: 0, y: -tableView.adjustedContentInset.top),
            animated: false
        )
    }

    override func tableView(
        _ tableView: UITableView,
        heightForRowAt indexPath: IndexPath
    ) -> CGFloat {
        guard isCodePage else { return UITableView.automaticDimension }
        if codeRowHeight <= 0 { codeRowHeight = codeRowHeightNow() }
        return codeRowHeight
    }

    override func traitCollectionDidChange(
        _ previousTraitCollection: UITraitCollection?
    ) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory
            != traitCollection.preferredContentSizeCategory {
            layoutCalendarHeader(force: true)
        }
    }

    /// Sends [query] as the page's search, as a change of its search id.
    fileprivate func sendSearch(_ query: String) {
        searchDebounce?.invalidate()
        searchDebounce = nil
        pendingSearchQuery = nil
        guard !leaving, let search = detail.search,
              let item = NativeSheetItem([
                  "id": search.id,
                  "title": search.placeholder ?? search.id,
                  "kind": "search",
              ])
        else { return }
        let asked = query.trimmingCharacters(in: .whitespaces)
        let previous = lastSentSearchQuery
            ?? (shownSearchValue ?? "").trimmingCharacters(in: .whitespaces)
        lastSentSearchQuery = asked
        // The page draws nothing for a query it was already asked for (a
        // field typed into and cleared before it searched, say), so no echo
        // of it is waited for: Show All's empty query is not taken for one.
        if asked != previous {
            unechoedSearchQueries.append(asked)
        }
        sendControlChange(item, query)
    }

    /// Sends what is typed once typing pauses for a moment.
    fileprivate func searchTextChanged(_ query: String) {
        searchDebounce?.invalidate()
        searchDebounce = nil
        // Cleared (its clear button, say): the whole list comes back at
        // once, as the field shows it empty.
        if query.isEmpty {
            sendSearch("")
            return
        }
        pendingSearchQuery = query
        searchDebounce = Timer.scheduledTimer(
            withTimeInterval: 0.25,
            repeats: false
        ) { [weak self] _ in
            self?.sendSearch(query)
        }
    }

    fileprivate func startLeavingForTesting() {
        leaving = true
        searchDebounce?.invalidate()
        searchDebounce = nil
    }

    /// Back on screen after a leave was let go of: what was typed and not yet
    /// sent is searched for, so the rows match the field.
    fileprivate func resumeSearch() {
        leaving = false
        if let pending = pendingSearchQuery { sendSearch(pending) }
    }

    func applyUpdatedDetail(_ newDetail: NativeSheetDetail) {
        let previousSectionCount = tableSections.count
        let previousAnnouncement = detail.announcement
        let previousCalendar = detail.calendar
        // Its owner had it edited and says it no longer is: what was
        // changed on it has been saved.
        if detail.edited && !newDetail.edited {
            controlEdits = false
        }
        // Text typed and not yet done stays in a field the update leaves as
        // it was (another row filled in meanwhile, say); every other field
        // starts from the page.
        var previousValues: [String: String] = [:]
        for item in detail.allItems {
            previousValues[item.id] = item.value as? String ?? ""
        }
        let keptText = pendingTextValues.filter { id, _ in
            guard let item = newDetail.allItems.first(where: { $0.id == id }),
                  let previous = previousValues[id]
            else { return false }
            return previous == (item.value as? String ?? "")
        }
        detail = newDetail
        configureSearch()
        configureCalendar(previous: previousCalendar)
        configureCodePage()
        if let announcement = newDetail.announcement, !announcement.isEmpty,
           announcement != previousAnnouncement {
            UIAccessibility.post(notification: .announcement, argument: announcement)
        }
        pendingTextValues = keptText
        committedTextValues.removeAll()
        chosenOptionValues.removeAll()
        chosenDateValues.removeAll()
        title = newDetail.title
        navigationItem.title = newDetail.title
        refreshNavigationAction()
        // Only after the reload: a change of editing asks about each cell
        // shown by its index path, which must be one the new rows have.
        let reordering = tableSections.contains { $0.reorderActionId != nil }
        // Groups that come or go with a switch (Notifications' options, say)
        // fade in and out rather than popping. A cross-fade moves nothing,
        // so it suits Reduce Motion as well.
        guard isViewLoaded,
              view.window != nil,
              previousSectionCount != tableSections.count
        else {
            tableView.reloadData()
            tableView.setEditing(reordering, animated: false)
            return
        }
        UIView.transition(
            with: tableView,
            duration: 0.25,
            options: [.transitionCrossDissolve, .allowUserInteraction],
            animations: {
                self.tableView.reloadData()
                self.tableView.setEditing(reordering, animated: false)
            }
        )
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Back on screen, as after a back swipe or a pull of the sheet let go
        // of: the page is not leaving, and searches again.
        resumeSearch()
        NativeSheetBridge.shared.markDetailVisible(self)
        refreshNavigationAction()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = detail.title
        navigationItem.largeTitleDisplayMode = .never
        refreshNavigationAction()
        configureSearch()
        configureCalendar(previous: nil)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        tableView.register(
            NativeSheetChoiceMenuTableViewCell.self,
            forCellReuseIdentifier: NativeSheetChoiceMenuTableViewCell.reuseId
        )
        tableView.register(
            NativeSheetAppearanceTilesTableViewCell.self,
            forCellReuseIdentifier: NativeSheetAppearanceTilesTableViewCell.reuseId
        )
        tableView.register(
            NativeSheetDropdownTableViewCell.self,
            forCellReuseIdentifier: NativeSheetDropdownTableViewCell.reuseId
        )
        tableView.register(
            NativeSheetMultilineTextTableViewCell.self,
            forCellReuseIdentifier: NativeSheetMultilineTextTableViewCell.reuseId
        )
        for id in NativeSheetTextFieldTableViewCell.reuseIds {
            tableView.register(NativeSheetTextFieldTableViewCell.self, forCellReuseIdentifier: id)
        }
        tableView.register(
            NativeSheetReadOnlyTextTableViewCell.self,
            forCellReuseIdentifier: NativeSheetReadOnlyTextTableViewCell.reuseId
        )
        tableView.register(
            NativeSheetDiffLineTableViewCell.self,
            forCellReuseIdentifier: NativeSheetDiffLineTableViewCell.reuseId
        )
        tableView.register(
            NativeSheetCodeTableViewCell.self,
            forCellReuseIdentifier: NativeSheetCodeTableViewCell.reuseId
        )
        configureCodePage()
        tableView.register(
            NativeSheetSliderTableViewCell.self,
            forCellReuseIdentifier: NativeSheetSliderTableViewCell.reuseId
        )
        tableView.register(
            NativeSheetSourceTableViewCell.self,
            forCellReuseIdentifier: NativeSheetSourceTableViewCell.reuseId
        )
        tableView.register(
            NativeSheetStatusTableViewCell.self,
            forCellReuseIdentifier: NativeSheetStatusTableViewCell.reuseId
        )
        tableView.estimatedRowHeight = NativeSheetSettingsStyle.defaultCellHeight
        tableView.rowHeight = UITableView.automaticDimension
        NativeSheetSettingsStyle.apply(to: tableView)
        tableView.allowsSelectionDuringEditing = true
        tableView.setEditing(tableSections.contains { $0.reorderActionId != nil }, animated: false)
    }

    override func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        tableSections[indexPath.section].reorderActionId != nil
    }

    override func tableView(
        _ tableView: UITableView,
        editingStyleForRowAt indexPath: IndexPath
    ) -> UITableViewCell.EditingStyle {
        // Reordering shows handles only; outside it a row with actions
        // offers them on a swipe.
        tableView.isEditing || item(at: indexPath).rowActions.isEmpty
            ? .none
            : .delete
    }

    override func tableView(
        _ tableView: UITableView,
        shouldIndentWhileEditingRowAt indexPath: IndexPath
    ) -> Bool { false }

    /// Clamps cross-section drags to the source section while preserving same-section moves.
    override func tableView(
        _ tableView: UITableView,
        targetIndexPathForMoveFromRowAt source: IndexPath,
        toProposedIndexPath proposed: IndexPath
    ) -> IndexPath {
        guard source.section != proposed.section else { return proposed }
        return IndexPath(
            row: proposed.section < source.section ? 0 : tableSections[source.section].items.count - 1,
            section: source.section
        )
    }

    /// Updates local order before delegating persistence with the complete ordered item IDs.
    override func tableView(
        _ tableView: UITableView,
        moveRowAt source: IndexPath,
        to destination: IndexPath
    ) {
        guard source.section == destination.section,
              let actionId = tableSections[source.section].reorderActionId else { return }
        let item = detail.sections[source.section].items.remove(at: source.row)
        detail.sections[source.section].items.insert(item, at: destination.row)
        onReorder(actionId, detail.sections[source.section].items.map(\.id))
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Popped, a page with no discard question keeps the text typed into
        // it, as if done: an address's key password typed on its Advanced
        // page, say, then Back.
        if isMovingFromParent, detail.discardPrompt == nil {
            commitPendingTextChanges()
        }
        // Left, a search still waiting for typing to pause is for no page,
        // nor is the field emptied as its bar goes.
        if isMovingFromParent || navigationController?.isBeingDismissed == true {
            leaving = true
            searchDebounce?.invalidate()
            searchDebounce = nil
            // A swipe let go of before it finishes leaves the page where it
            // was: it searches again, for what was waiting too.
            transitionCoordinator?.notifyWhenInteractionChanges { [weak self] context in
                if context.isCancelled { self?.resumeSearch() }
            }
        }
        view.endEditing(true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Gone, not covered by a page it opened: popped, or the sheet closed.
        let sheetClosed = navigationController?.isBeingDismissed == true
            || navigationController?.parent?.isBeingDismissed == true
            || navigationController?.presentingViewController == nil
        if isMovingFromParent || sheetClosed {
            NativeSheetBridge.shared.markDetailLeft(self)
        }
    }

    override func tableView(
        _ tableView: UITableView,
        titleForFooterInSection section: Int
    ) -> String? {
        tableSections[section].footer
    }

    override func tableView(
        _ tableView: UITableView,
        titleForHeaderInSection section: Int
    ) -> String? {
        tableSections[section].title
    }

    override func tableView(
        _ tableView: UITableView,
        willDisplayFooterView view: UIView,
        forSection section: Int
    ) {
        NativeSheetSettingsStyle.applyHeaderFooterStyle(view)
    }

    override func tableView(
        _ tableView: UITableView,
        willDisplayHeaderView view: UIView,
        forSection section: Int
    ) {
        NativeSheetSettingsStyle.applyHeaderFooterStyle(view)
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        tableSections[section].items.count
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        tableSections.count
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = makeCell(tableView, at: indexPath)
        NativeSheetSettingsStyle.applyCellMargins(cell)
        let item = item(at: indexPath)
        // A row waiting on another row's action, or on the page's Done,
        // takes no taps; one disabled outright is dimmed as well. Read-only
        // code still scrolls: its text view is not editable, and the page
        // itself does not scroll.
        let readOnlyCode = item.kind == "code" && item.disabled
        cell.isUserInteractionEnabled =
            readOnlyCode ? !detail.busy : !(item.disabled || detail.busy)
        cell.contentView.alpha = item.disabled ? 0.4 : 1
        cell.accessoryView?.alpha = item.disabled ? 0.4 : 1
        if item.disabled {
            cell.accessibilityTraits.insert(.notEnabled)
        } else {
            cell.accessibilityTraits.remove(.notEnabled)
        }
        return cell
    }

    override func tableView(
        _ tableView: UITableView,
        shouldHighlightRowAt indexPath: IndexPath
    ) -> Bool {
        let item = item(at: indexPath)
        return !(item.disabled || detail.busy)
    }

    override func tableView(
        _ tableView: UITableView,
        canEditRowAt indexPath: IndexPath
    ) -> Bool {
        tableSections[indexPath.section].reorderActionId != nil
            || !item(at: indexPath).rowActions.isEmpty
    }

    override func tableView(
        _ tableView: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        let item = item(at: indexPath)
        guard !item.rowActions.isEmpty, !item.disabled, !detail.busy else {
            return nil
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: item.rowActions.map { action in
                UIAction(
                    title: action.label,
                    image: action.sfSymbol.flatMap { UIImage(systemName: $0) },
                    attributes: action.destructive ? .destructive : []
                ) { _ in
                    self?.performRowAction(action)
                }
            })
        }
    }

    override func tableView(
        _ tableView: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        let item = item(at: indexPath)
        // A page reordering its rows keeps its handles; the long press still
        // lists what a row can do.
        guard !tableView.isEditing, !item.rowActions.isEmpty,
              !item.disabled, !detail.busy
        else { return nil }
        // The destructive one outermost, as Mail puts Delete.
        let ordered = item.rowActions.filter(\.destructive)
            + item.rowActions.filter { !$0.destructive }
        let configuration = UISwipeActionsConfiguration(actions: ordered.map { action in
            let contextual = UIContextualAction(
                style: action.destructive ? .destructive : .normal,
                title: action.label
            ) { [weak self] _, _, done in
                self?.performRowAction(action)
                done(true)
            }
            contextual.image = action.sfSymbol.flatMap { UIImage(systemName: $0) }
            return contextual
        })
        // Nothing happens on a full swipe that the user did not choose.
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }

    /// Acts on one of a row's other actions as on a tapped row: text typed
    /// on the page goes first, then the question when it has one, then the
    /// action's own id.
    private func performRowAction(_ action: NativeSheetRowAction) {
        commitPendingTextChanges()
        guard let actionItem = action.asItem else { return }
        onSelect(actionItem)
    }

    private func makeCell(
        _ tableView: UITableView,
        at indexPath: IndexPath
    ) -> UITableViewCell {
        let item = item(at: indexPath)
        switch item.kind {
        case "segment":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetChoiceMenuTableViewCell.reuseId,
                for: indexPath
            ) as! NativeSheetChoiceMenuTableViewCell
            cell.configure(
                item: item,
                selectedId: chosenOptionValues[item.id]
            ) { [weak self] newValue in
                self?.chosenOptionValues[item.id] = newValue
                self?.onControlChanged(item, newValue)
            }
            return cell
        case "appearanceTiles":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetAppearanceTilesTableViewCell.reuseId,
                for: indexPath
            ) as! NativeSheetAppearanceTilesTableViewCell
            cell.configure(
                item: item,
                selectedId: chosenOptionValues[item.id] ?? item.selectedOptionId
            ) { [weak self] newValue in
                self?.chosenOptionValues[item.id] = newValue
                self?.onControlChanged(item, newValue)
            }
            return cell
        case "dropdown":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetDropdownTableViewCell.reuseId,
                for: indexPath
            ) as! NativeSheetDropdownTableViewCell
            cell.configure(item: item) { [weak self] newValue in
                self?.onControlChanged(item, newValue)
            }
            return cell
        case "multilineTextField":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetMultilineTextTableViewCell.reuseId,
                for: indexPath
            ) as! NativeSheetMultilineTextTableViewCell
            cell.configure(item: item, value: currentTextValue(for: item)) { [weak self] text in
                self?.trackTextValueChanged(for: item, value: text)
            }
            return cell
        case "textField", "secureTextField":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetTextFieldTableViewCell.reuseId(for: item),
                for: indexPath
            ) as! NativeSheetTextFieldTableViewCell
            cell.configure(
                item: item,
                value: currentTextValue(for: item),
                onTextChanged: { [weak self] text in
                    self?.trackTextValueChanged(for: item, value: text)
                },
                onReturn: { [weak self] in
                    self?.confirmPendingTextChanges()
                }
            )
            return cell
        case "readOnlyText":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetReadOnlyTextTableViewCell.reuseId,
                for: indexPath
            ) as! NativeSheetReadOnlyTextTableViewCell
            cell.configure(item: item)
            return cell
        case "diffLine":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetDiffLineTableViewCell.reuseId,
                for: indexPath
            ) as! NativeSheetDiffLineTableViewCell
            cell.configure(item: item)
            return cell
        case "code":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetCodeTableViewCell.reuseId,
                for: indexPath
            ) as! NativeSheetCodeTableViewCell
            cell.configure(item: item, value: currentTextValue(for: item)) { [weak self] text in
                self?.trackTextValueChanged(for: item, value: text)
            }
            return cell
        case "source":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetSourceTableViewCell.reuseId,
                for: indexPath
            ) as! NativeSheetSourceTableViewCell
            cell.configure(item: item)
            return cell
        case "statusUpdate":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetStatusTableViewCell.reuseId,
                for: indexPath
            ) as! NativeSheetStatusTableViewCell
            cell.configure(item: item) { url in
                UIApplication.shared.open(url)
            }
            return cell
        case "slider":
            let cell = tableView.dequeueReusableCell(
                withIdentifier: NativeSheetSliderTableViewCell.reuseId,
                for: indexPath
            ) as! NativeSheetSliderTableViewCell
            cell.configure(item: item) { [weak self] value in
                self?.onControlChanged(item, value)
            }
            return cell
        default:
            let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
            configureCell(cell, item: item)
            cell.showsReorderControl = tableSections[indexPath.section].reorderActionId != nil
            return cell
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let item = item(at: indexPath)
        guard !item.disabled, !detail.busy else { return }
        switch item.kind {
        case "toggle":
            NativeSheetHaptics.selection()
            if let toggle = tableView.cellForRow(at: indexPath)?.accessoryView as? UISwitch {
                toggle.setOn(!toggle.isOn, animated: true)
                onControlChanged(item, toggle.isOn)
            } else {
                onControlChanged(item, !(item.value as? Bool ?? false))
            }
        case "info", "textField", "secureTextField", "dropdown", "segment",
             "appearanceTiles", "multilineTextField", "slider", "readOnlyText",
             "statusUpdate", "date", "time", "diffLine", "code":
            break
        case "source":
            guard item.url != nil || canNavigate(item) else { break }
            commitPendingTextChanges()
            onSelect(item)
        default:
            commitPendingTextChanges()
            if item.destructive {
                NativeSheetHaptics.mediumImpact()
            } else if item.url == nil
                && !(item.dismissOnSelect && item.showsDisclosure != false)
                && !canNavigate(item) {
                // A row that leaves (a link, a page, or one that closes the
                // sheet to open a page) moves on instead; only an in-place
                // action ticks. Closing rows that open nothing, such as a
                // confirmation's buttons, say so with showsDisclosure false.
                NativeSheetHaptics.selection()
            }
            onSelect(item)
        }
    }

    private func item(at indexPath: IndexPath) -> NativeSheetItem {
        tableSections[indexPath.section].items[indexPath.row]
    }

    /// Resets reused accessories and keeps toggles available while reorder handles are visible.
    private func configureCell(_ cell: UITableViewCell, item: NativeSheetItem) {
        cell.accessoryView = nil
        cell.editingAccessoryView = nil
        cell.accessoryType = .none
        cell.selectionStyle = .default

        switch item.kind {
        case "info":
            configureNavigationCell(cell, item: item, showsDisclosure: false)
            cell.selectionStyle = .none

        case "toggle":
            configureNavigationCell(cell, item: item, showsDisclosure: false)
            let toggle = UISwitch()
            toggle.isOn = item.value as? Bool ?? false
            toggle.isEnabled = !item.disabled && !detail.busy
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                self?.onControlChanged(item, toggle?.isOn ?? false)
            }, for: .valueChanged)
            cell.accessoryView = toggle
            cell.editingAccessoryView = toggle
            cell.selectionStyle = .none

        case "searchablePicker":
            configureNavigationCell(cell, item: item, showsDisclosure: true)

        case "date", "time":
            // The system's compact pill, as a form's date and time rows have.
            configureNavigationCell(cell, item: item, showsDisclosure: false)
            let picker = UIDatePicker()
            picker.preferredDatePickerStyle = .compact
            picker.datePickerMode = item.kind == "time" ? .time : .date
            picker.minimumDate = item.sliderMin.map {
                Date(timeIntervalSince1970: $0 / 1000)
            }
            picker.maximumDate = item.sliderMax.map {
                Date(timeIntervalSince1970: $0 / 1000)
            }
            picker.date = NativeSheetDateValue.date(
                from: chosenDateValues[item.id] ?? item.value
            ) ?? Date()
            picker.isEnabled = !item.disabled && !detail.busy
            picker.accessibilityLabel = item.title
            picker.addAction(UIAction { [weak self, weak picker] _ in
                guard let picker else { return }
                let value = NativeSheetDateValue.string(from: picker.date)
                self?.chosenDateValues[item.id] = value
                self?.onControlChanged(item, value)
            }, for: .valueChanged)
            picker.sizeToFit()
            // A compact picker sizes itself far wider than its pill, which
            // squeezes the row's title onto two lines ("Start Time"). The
            // accessory takes the pill's own width; the title gets the rest.
            let pill = picker.systemLayoutSizeFitting(
                UIView.layoutFittingCompressedSize,
                withHorizontalFittingPriority: .fittingSizeLevel,
                verticalFittingPriority: .fittingSizeLevel
            )
            if pill.width > 0, pill.width < picker.frame.width {
                picker.frame.size = CGSize(
                    width: ceil(pill.width),
                    height: max(picker.frame.height, ceil(pill.height))
                )
            }
            cell.accessoryView = picker
            cell.editingAccessoryView = picker
            cell.selectionStyle = .none

        default:
            // Rows that close the sheet to open a page get a chevron, as on
            // the root.
            configureNavigationCell(
                cell,
                item: item,
                showsDisclosure: item.showsDisclosure
                    ?? (item.url != nil || item.dismissOnSelect || canNavigate(item))
            )
        }
        // A row whose action is running shows it turning, in place of its
        // chevron or check.
        if item.pending, item.kind == "navigation" || item.kind == "info" {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessoryView = spinner
            cell.editingAccessoryView = spinner
        }
    }

    private func closeButton() -> UIBarButtonItem {
        iconBarButton(
            systemName: "xmark",
            action: UIAction { [weak self] _ in self?.onClose() }
        )
    }

    private func confirmButton(actionId: String, label: String? = nil) -> UIBarButtonItem {
        iconBarButton(
            systemName: "checkmark",
            label: label,
            style: .done,
            action: UIAction { [weak self] _ in
                self?.confirmConfiguredAction(actionId)
            }
        )
    }

    /// Back asks first when it would drop unsaved changes. Set only with a
    /// page to go back to: UIKit shows a Back button for a backAction even
    /// on a stack's first page, as the first page of Settings's second
    /// column on iPad is.
    private func refreshBackAction() {
        let isFirst = navigationController?.viewControllers.first === self
        navigationItem.backAction = isFirst ? nil : UIAction { [weak self] _ in
            self?.askBeforeLeaving { [weak self] in
                _ = self?.navigationController?.popViewController(animated: true)
            }
        }
    }

    /// Whether this page carries the sheet's Close: the first page of a
    /// one-column sheet does; in Settings's second column on iPad, the root
    /// list beside it carries Close instead.
    private var carriesClose: Bool {
        guard let navigation = navigationController,
              navigation.viewControllers.first === self
        else { return false }
        if let columns = navigation.parent as? NativeSettingsColumnsController,
           columns.pages === navigation {
            return false
        }
        return true
    }

    private func refreshNavigationAction() {
        refreshBackAction()
        if detail.busy {
            // Done is working: it turns until the page is described again.
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
            return
        }
        navigationItem.leftBarButtonItem = nil
        if let confirmActionId = detail.confirmActionId, !confirmActionId.isEmpty {
            if carriesClose {
                navigationItem.leftBarButtonItem = closeButton()
            }
            navigationItem.rightBarButtonItem = confirmButton(
                actionId: confirmActionId,
                label: detail.confirmActionLabel
            )
            return
        }

        if pendingTextValues.isEmpty {
            if let detailId = detail.trailingActionDetailId, !detailId.isEmpty,
               let page = NativeSheetItem(["id": detailId, "title": detailId]) {
                // Handled as a row leading to the page: it pushes it.
                navigationItem.rightBarButtonItem = iconBarButton(
                    systemName: detail.trailingActionSfSymbol ?? "plus",
                    action: UIAction { [weak self] _ in self?.onSelect(page) }
                )
                return
            }
            if let trailingActionId = detail.trailingActionId, !trailingActionId.isEmpty,
               let action = NativeSheetItem([
                   "id": trailingActionId,
                   "title": trailingActionId,
                   "dismissOnSelect": true,
                   "actionId": trailingActionId,
                   "actionValue": true,
               ]) {
                // Handled as a row that closes the sheet to send it.
                navigationItem.rightBarButtonItem = iconBarButton(
                    systemName: detail.trailingActionSfSymbol ?? "plus",
                    action: UIAction { [weak self] _ in self?.onSelect(action) }
                )
                return
            }
            // A pushed detail already has a Back button. Showing Close as
            // well creates two competing exit actions, so reserve Close for
            // the root controller of a presented sheet.
            navigationItem.rightBarButtonItem = carriesClose ? closeButton() : nil
            return
        }

        navigationItem.rightBarButtonItem = confirmButton(actionId: "")
    }

    private func currentTextValue(for item: NativeSheetItem) -> String {
        pendingTextValues[item.id]
            ?? committedTextValues[item.id]
            ?? (item.value as? String)
            ?? ""
    }

    private func baselineTextValue(for item: NativeSheetItem) -> String {
        committedTextValues[item.id]
            ?? (item.value as? String)
            ?? ""
    }

    private func trackTextValueChanged(for item: NativeSheetItem, value: String) {
        guard item.kind == "textField"
            || item.kind == "secureTextField"
            || item.kind == "multilineTextField"
            || item.kind == "code"
        else {
            return
        }

        if value == baselineTextValue(for: item) {
            pendingTextValues.removeValue(forKey: item.id)
        } else {
            pendingTextValues[item.id] = value
        }
        refreshNavigationAction()
    }

    @discardableResult
    private func commitPendingTextChanges() -> Bool {
        guard !pendingTextValues.isEmpty else { return false }

        view.endEditing(true)
        let changes = pendingTextValues
        pendingTextValues.removeAll()

        for (id, value) in changes {
            guard let item = detail.allItems.first(where: { $0.id == id }) else { continue }
            committedTextValues[id] = value
            onControlChanged(item, value)
        }
        refreshNavigationAction()
        return true
    }

    private func confirmPendingTextChanges() {
        guard commitPendingTextChanges() else { return }
        NativeSheetHaptics.success()
        if let actionItem = textChangeConfirmationActionItem() {
            onSelect(actionItem)
        } else if let confirmActionId = detail.confirmActionId, !confirmActionId.isEmpty {
            onConfirmAction(confirmActionId)
        }
    }

    private func confirmConfiguredAction(_ actionId: String) {
        if actionId.isEmpty {
            confirmPendingTextChanges()
            return
        }

        NativeSheetHaptics.success()
        _ = commitPendingTextChanges()
        onConfirmAction(actionId)
    }

    private func textChangeConfirmationActionItem() -> NativeSheetItem? {
        tableSections.flatMap(\.items).first { item in
            item.kind == "navigation"
                && !item.destructive
                && item.url == nil
                && !canNavigate(item)
                && item.sfSymbol.contains("checkmark")
        }
    }
}

private final class NativeModelSelectorTableViewController: UITableViewController, UISearchResultsUpdating {
    /// Lists this short show every model inline, in a sheet sized to fit,
    /// rather than behind a "More models" page.
    static let inlineModelLimit = 8

    private enum Section {
        case models
        case effort
        case controls
        case more
    }

    private let configuration: NativeModelSelectorConfiguration
    private let onSelect: (String) -> Void
    private let onTogglePin: (String) -> Void
    private let onEffortChanged: (String) -> Void
    private let onModelControlChanged: (String, String) -> Void
    private let onClose: () -> Void
    private var modelControls: [NativeModelControlOption]
    private var pinnedModelIds: [String]
    private var pinnedModelIdSet: Set<String>
    private var models: [NativeModelSelectorOption]
    private var featuredModels: [NativeModelSelectorOption] = []
    private var moreModels: [NativeModelSelectorOption] = []
    private var reasoningEffortValue: String
    private var reasoningEffortOptions: [String]
    private var allowsCustomReasoningEffort: Bool
    private weak var moreModelsController: NativeMoreModelsTableViewController?
    /// Only the sections that have rows, so an empty one (no effort to
    /// pick) leaves no gap between the models and "More models".
    private var sections: [Section] = []
    private var searchQuery = ""
    private var searchResults: [NativeModelSelectorOption] = []
    private var lastFittedHeight: CGFloat = 0

    /// Whether every model shows inline.
    var listsAllModelsInline: Bool { models.count <= Self.inlineModelLimit }

    private var isSearching: Bool { !searchQuery.isEmpty }

    /// The models the first section shows: search matches while searching.
    private var visibleModels: [NativeModelSelectorOption] {
        isSearching ? searchResults : featuredModels
    }

    /// Space the sheet keeps under the short list's last group: the inset
    /// the groups keep from the sheet's sides, so the list sits evenly in
    /// its sheet rather than over an empty band.
    static let fittedBottomInset: CGFloat = 20

    /// The fitted detent's height: measured from the laid-out sheet once
    /// there is one ([viewDidLayoutSubviews]), else an estimate from the rows.
    var fittedDetentHeight: CGFloat {
        if let measuredDetentHeight { return measuredDetentHeight }
        let barHeight = navigationController?.navigationBar.frame.height ?? 0
        let chrome = max(barHeight, 56)
        let rows = CGFloat(
            featuredModels.count + (effortSelectionEnabled ? 1 : 0)
                + modelControls.count
        )
        let groups = CGFloat(sections.count)
        return chrome + rows * 64 + groups * 36
    }

    /// The value the detent resolver last returned, which UIKit turned into
    /// the sheet height the view now has.
    var resolvedDetentHeight: CGFloat?

    /// The detent that ends the sheet [fittedBottomInset] under the last row,
    /// found by measuring rather than by assuming how UIKit pads a detent.
    private var measuredDetentHeight: CGFloat?

    private var lastRowIndexPath: IndexPath? {
        guard let section = sections.indices.last else { return nil }
        let rows = tableView.numberOfRows(inSection: section)
        guard rows > 0 else { return nil }
        return IndexPath(row: rows - 1, section: section)
    }

    init(
        configuration: NativeModelSelectorConfiguration,
        onSelect: @escaping (String) -> Void,
        onTogglePin: @escaping (String) -> Void,
        onEffortChanged: @escaping (String) -> Void,
        onModelControlChanged: @escaping (String, String) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.configuration = configuration
        self.onSelect = onSelect
        self.onTogglePin = onTogglePin
        self.onEffortChanged = onEffortChanged
        self.onModelControlChanged = onModelControlChanged
        self.onClose = onClose
        modelControls = configuration.modelControls
        pinnedModelIds = configuration.pinnedModelIds
        pinnedModelIdSet = Set(configuration.pinnedModelIds)
        models = configuration.models
        reasoningEffortValue = configuration.reasoningEffortValue
        reasoningEffortOptions = configuration.reasoningEffortOptions
        allowsCustomReasoningEffort = configuration.allowsCustomReasoningEffort
        super.init(style: .insetGrouped)
        refreshModelPartitions()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = configuration.title
        navigationItem.rightBarButtonItem = closeButton()
        tableView.register(
            NativeModelSelectorTableViewCell.self,
            forCellReuseIdentifier: "modelCell"
        )
        NativeSheetSettingsStyle.apply(to: tableView)
        if !listsAllModelsInline {
            // A long list is searched from the top, across every model.
            let search = UISearchController(searchResultsController: nil)
            search.searchResultsUpdater = self
            search.searchBar.placeholder = configuration.searchModelsTitle
            search.obscuresBackgroundDuringPresentation = false
            navigationItem.searchController = search
            navigationItem.hidesSearchBarWhenScrolling = false
            definesPresentationContext = true
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The fitted detent was estimated before the rows were measured. Now
        // that they are, see where the last row ends in the sheet -- with the
        // list resting at its top -- and move the detent by however far the
        // sheet's bottom is from [fittedBottomInset] under it. Whatever UIKit
        // adds to a detent (the bottom safe area) carries through unchanged,
        // so the next pass measures no difference and stops.
        guard listsAllModelsInline,
              let sheet = navigationController?.sheetPresentationController,
              let container = navigationController?.view,
              let resolved = resolvedDetentHeight,
              tableView.contentSize.height > 0,
              let last = lastRowIndexPath
        else { return }
        let tableTop = tableView.convert(tableView.bounds, to: container).minY
        let restingOffset = -tableView.adjustedContentInset.top
        let rowBottom = tableTop
            + tableView.rectForRow(at: last).maxY - restingOffset
        let target = resolved
            + (rowBottom + Self.fittedBottomInset - container.bounds.height)
        guard abs(target - lastFittedHeight) > 1 else { return }
        lastFittedHeight = target
        measuredDetentHeight = target
        if #available(iOS 16.0, *) {
            sheet.animateChanges { sheet.invalidateDetents() }
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .models: visibleModels.count
        case .controls: modelControls.count
        case .effort, .more: 1
        }
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let section = sections[indexPath.section]
        if section == .models {
            let model = visibleModels[indexPath.row]
            let cell = tableView.dequeueReusableCell(
                withIdentifier: "modelCell",
                for: indexPath
            ) as! NativeModelSelectorTableViewCell
            cell.configure(
                model: model,
                isSelected: model.id == configuration.selectedModelId,
                isPinned: pinnedModelIdSet.contains(model.id),
                avatarCacheIdentifier: "\(configuration.presentationId):\(model.id)"
            )
            return cell
        }

        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        if section == .effort {
            content.image = UIImage(systemName: "clock")
            content.text = configuration.reasoningEffortTitle
            content.secondaryText = effortLabel(reasoningEffortValue)
            cell.accessoryType = .disclosureIndicator
        } else if section == .controls {
            let control = modelControls[indexPath.row]
            content.image = UIImage(systemName: "slider.horizontal.3")
            content.text = control.title
            content.secondaryText = control.value.map(control.label(for:))
                ?? configuration.modelControlDefaultTitle
            cell.accessoryType = .disclosureIndicator
        } else {
            content.image = UIImage(systemName: "ellipsis")
            content.text = configuration.moreModelsTitle
            cell.accessoryType = .disclosureIndicator
        }
        content.imageProperties.tintColor = NativeSheetTheme.shared.icon
        cell.contentConfiguration = content
        applyTextAccessibilityLabel(to: cell, from: content)
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch sections[indexPath.section] {
        case .models:
            NativeSheetHaptics.selection()
            onSelect(visibleModels[indexPath.row].id)
        case .effort:
            guard effortSelectionEnabled else { return }
            presentEffortSelector(sourceView: tableView.cellForRow(at: indexPath))
        case .controls:
            presentModelControlSelector(
                at: indexPath.row,
                sourceView: tableView.cellForRow(at: indexPath)
            )
        case .more:
            let controller = NativeMoreModelsTableViewController(
                title: configuration.moreModelsTitle,
                searchPlaceholder: configuration.searchModelsTitle,
                presentationId: configuration.presentationId,
                models: moreModels,
                selectedModelId: configuration.selectedModelId,
                pinnedModelIds: pinnedModelIdSet,
                allowsPinning: configuration.allowsPinning,
                pinTitle: configuration.pinTitle,
                unpinTitle: configuration.unpinTitle,
                onSelect: onSelect,
                onTogglePin: { [weak self] modelId in
                    self?.togglePinnedModel(modelId)
                    self?.onTogglePin(modelId)
                }
            )
            moreModelsController = controller
            navigationController?.pushViewController(controller, animated: true)
        }
    }

    override func tableView(
        _ tableView: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard configuration.allowsPinning else { return nil }
        guard sections[indexPath.section] == .models else { return nil }
        let model = visibleModels[indexPath.row]
        let isPinned = pinnedModelIdSet.contains(model.id)
        let title = isPinned ? configuration.unpinTitle : configuration.pinTitle
        let image = UIImage(systemName: isPinned ? "pin.slash" : "pin")
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            let action = UIAction(
                title: title,
                image: image
            ) { [weak self] _ in
                NativeSheetHaptics.selection()
                self?.togglePinnedModel(model.id)
                self?.onTogglePin(model.id)
            }
            return UIMenu(children: [action])
        }
    }

    private func closeButton() -> UIBarButtonItem {
        systemCloseBarButton(
            action: UIAction { [weak self] _ in self?.onClose() }
        )
    }

    private func togglePinnedModel(_ modelId: String) {
        if pinnedModelIdSet.contains(modelId) {
            pinnedModelIdSet.remove(modelId)
            pinnedModelIds.removeAll { $0 == modelId }
        } else {
            pinnedModelIdSet.insert(modelId)
            pinnedModelIds.append(modelId)
        }
        refreshModelPartitions()
        moreModelsController?.updateModels(moreModels)
        tableView.reloadData()
    }

    func updateModels(_ updatedModels: [NativeModelSelectorOption]) {
        guard !updatedModels.isEmpty else { return }
        var updatesById: [String: NativeModelSelectorOption] = [:]
        updatedModels.forEach { updatesById[$0.id] = $0 }
        models = models.map { updatesById[$0.id] ?? $0 }
        refreshModelPartitions()
        moreModelsController?.updateModels(moreModels)
        if isViewLoaded { tableView.reloadData() }
    }

    func updateReasoningEffort(
        value: String,
        options: [String],
        allowsCustom: Bool
    ) {
        guard let normalized = normalizedEffort(value) else { return }
        reasoningEffortValue = normalized
        reasoningEffortOptions = options
        allowsCustomReasoningEffort = allowsCustom
        // The effort row may have just become available.
        rebuildSections()
        if isViewLoaded { tableView.reloadData() }
    }

    func updateSearchResults(for searchController: UISearchController) {
        searchQuery = searchController.searchBar.text?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        applySearch()
        rebuildSections()
        if isViewLoaded { tableView.reloadData() }
    }

    private func applySearch() {
        guard isSearching else {
            searchResults = []
            return
        }
        func matches(_ text: String?) -> Bool {
            guard let text else { return false }
            return text.range(
                of: searchQuery,
                options: [.caseInsensitive, .diacriticInsensitive]
            ) != nil
        }
        searchResults = models.filter { model in
            matches(model.name) || matches(model.id) || matches(model.subtitle)
                || model.tags.contains(where: matches)
        }
    }

    private func rebuildSections() {
        if isSearching {
            sections = [.models]
            return
        }
        var next: [Section] = [.models]
        // Like the Flutter sheet, offer the row only when the selected model
        // has an effort to choose; a disabled row looks tappable but does
        // nothing.
        if effortSelectionEnabled { next.append(.effort) }
        if !modelControls.isEmpty { next.append(.controls) }
        if !moreModels.isEmpty { next.append(.more) }
        sections = next
    }

    private func refreshModelPartitions() {
        let ids = nativeModelSelectorFeaturedIds(
            pinnedModelIds: pinnedModelIds,
            configuredFeaturedModelIds: configuration.featuredModelIds,
            selectedModelId: configuration.selectedModelId
        )
        let byId = Dictionary(
            models.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        featuredModels = ids.compactMap { byId[$0] }
        let featuredIds = Set(featuredModels.map(\.id))
        let others = models.filter { !featuredIds.contains($0.id) }
        if listsAllModelsInline {
            // Pinned and featured first, then the rest, in one group.
            featuredModels += others
            moreModels = []
        } else {
            moreModels = others
        }
        applySearch()
        rebuildSections()
    }

    private func effortLabel(_ value: String) -> String {
        configuration.reasoningEffortLabels[value] ?? value.capitalized
    }

    private var effortSelectionEnabled: Bool {
        !reasoningEffortOptions.isEmpty || allowsCustomReasoningEffort
    }

    /// Shows [controls] as the account holds them, as after a pick Flutter
    /// could not save.
    func updateModelControls(_ controls: [NativeModelControlOption]) {
        modelControls = controls
        rebuildSections()
        if isViewLoaded { tableView.reloadData() }
    }

    /// Offers the options of the control in row [index], as the effort row
    /// does, and reports a new pick to Flutter, which saves it.
    private func presentModelControlSelector(at index: Int, sourceView: UIView?) {
        guard modelControls.indices.contains(index) else { return }
        let control = modelControls[index]
        let alert = UIAlertController(
            title: control.title,
            message: nil,
            preferredStyle: .actionSheet
        )
        for option in control.options {
            let label = control.label(for: option)
            let action = UIAlertAction(
                title: option == control.value ? "✓ \(label)" : label,
                style: .default
            ) { [weak self] _ in self?.commitModelControl(key: control.key, value: option) }
            alert.addAction(action)
        }
        alert.addAction(UIAlertAction(title: nativeLocalized("native.cancel", "Cancel"), style: .cancel))
        if let popover = alert.popoverPresentationController {
            popover.sourceView = sourceView ?? view
            popover.sourceRect = sourceView?.bounds ?? view.bounds
        }
        present(alert, animated: true)
    }

    private func commitModelControl(key: String, value: String) {
        guard let index = modelControls.firstIndex(where: { $0.key == key }),
              modelControls[index].value != value
        else { return }
        NativeSheetHaptics.selection()
        modelControls[index].value = value
        if let section = sections.firstIndex(of: .controls),
           index < tableView.numberOfRows(inSection: section) {
            tableView.reloadRows(
                at: [IndexPath(row: index, section: section)],
                with: .none
            )
        }
        onModelControlChanged(key, value)
    }

    private func presentEffortSelector(sourceView: UIView?) {
        let alert = UIAlertController(
            title: configuration.reasoningEffortTitle,
            message: nil,
            preferredStyle: .actionSheet
        )
        for option in reasoningEffortOptions {
            let label = option == reasoningEffortValue
                ? "✓ \(effortLabel(option))"
                : effortLabel(option)
            let action = UIAlertAction(title: label, style: .default) {
                [weak self] _ in self?.commitEffort(option)
            }
            alert.addAction(action)
        }
        if allowsCustomReasoningEffort {
            alert.addAction(UIAlertAction(
                title: configuration.customReasoningEffortTitle,
                style: .default
            ) { [weak self] _ in self?.presentCustomEffort() })
        }
        alert.addAction(UIAlertAction(title: nativeLocalized("native.cancel", "Cancel"), style: .cancel))
        if let popover = alert.popoverPresentationController {
            popover.sourceView = sourceView ?? view
            popover.sourceRect = sourceView?.bounds ?? view.bounds
        }
        present(alert, animated: true)
    }

    private func presentCustomEffort() {
        let alert = UIAlertController(
            title: configuration.customReasoningEffortTitle,
            message: nil,
            preferredStyle: .alert
        )
        alert.addTextField { [weak self] field in
            guard let self else { return }
            field.placeholder = configuration.customReasoningEffortHint
            if !reasoningEffortOptions.contains(reasoningEffortValue) {
                field.text = reasoningEffortValue
            }
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: nativeLocalized("native.cancel", "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: nativeLocalized("native.save", "Save"), style: .default) {
            [weak self, weak alert] _ in
            guard let self else { return }
            guard let value = alert?.textFields?.first?.text?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return }
            guard let normalized = self.normalizedEffort(value) else {
                DispatchQueue.main.async { [weak self] in
                    self?.presentCustomEffort()
                }
                return
            }
            self.commitEffort(normalized)
        })
        present(alert, animated: true)
    }

    private func commitEffort(_ value: String) {
        guard let normalized = normalizedEffort(value) else { return }
        NativeSheetHaptics.selection()
        reasoningEffortValue = normalized
        if let effortSection = sections.firstIndex(of: .effort) {
            tableView.reloadSections(IndexSet(integer: effortSection), with: .none)
        }
        onEffortChanged(normalized)
    }

    private func normalizedEffort(_ value: String) -> String? {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard normalized.count <= 64,
              normalized.range(
                of: #"^[a-z0-9][a-z0-9_-]{0,63}$"#,
                options: .regularExpression
              ) != nil else {
            return nil
        }
        return normalized
    }
}

func nativeModelSelectorFeaturedIds(
    pinnedModelIds: [String],
    configuredFeaturedModelIds: [String],
    selectedModelId: String?
) -> [String] {
    var ids = pinnedModelIds.isEmpty
        ? configuredFeaturedModelIds
        : pinnedModelIds
    if let selectedModelId,
       !selectedModelId.isEmpty,
       !ids.contains(selectedModelId) {
        ids.append(selectedModelId)
    }
    return ids
}

private final class NativeMoreModelsTableViewController: UITableViewController, UISearchResultsUpdating {
    private let searchPlaceholder: String
    private let presentationId: String
    private let selectedModelId: String?
    private var pinnedModelIds: Set<String>
    private let allowsPinning: Bool
    private let pinTitle: String
    private let unpinTitle: String
    private let onSelect: (String) -> Void
    private let onTogglePin: (String) -> Void
    private var models: [NativeModelSelectorOption]
    private var filteredModels: [NativeModelSelectorOption]
    private var query = ""

    init(
        title: String,
        searchPlaceholder: String,
        presentationId: String,
        models: [NativeModelSelectorOption],
        selectedModelId: String?,
        pinnedModelIds: Set<String>,
        allowsPinning: Bool,
        pinTitle: String,
        unpinTitle: String,
        onSelect: @escaping (String) -> Void,
        onTogglePin: @escaping (String) -> Void
    ) {
        self.searchPlaceholder = searchPlaceholder
        self.presentationId = presentationId
        self.models = models
        filteredModels = models
        self.selectedModelId = selectedModelId
        self.pinnedModelIds = pinnedModelIds
        self.allowsPinning = allowsPinning
        self.pinTitle = pinTitle
        self.unpinTitle = unpinTitle
        self.onSelect = onSelect
        self.onTogglePin = onTogglePin
        super.init(style: .insetGrouped)
        self.title = title
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(NativeModelSelectorTableViewCell.self, forCellReuseIdentifier: "modelCell")
        NativeSheetSettingsStyle.apply(to: tableView)
        let search = UISearchController(searchResultsController: nil)
        search.searchResultsUpdater = self
        search.searchBar.placeholder = searchPlaceholder
        search.obscuresBackgroundDuringPresentation = false
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        filteredModels.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let model = filteredModels[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "modelCell", for: indexPath)
            as! NativeModelSelectorTableViewCell
        cell.configure(
            model: model,
            isSelected: model.id == selectedModelId,
            isPinned: pinnedModelIds.contains(model.id),
            avatarCacheIdentifier: "\(presentationId):\(model.id)"
        )
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        NativeSheetHaptics.selection()
        onSelect(filteredModels[indexPath.row].id)
    }

    override func tableView(
        _ tableView: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard allowsPinning else { return nil }
        let model = filteredModels[indexPath.row]
        let pinned = pinnedModelIds.contains(model.id)
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            let action = UIAction(
                title: pinned ? self?.unpinTitle ?? "Unpin" : self?.pinTitle ?? "Pin",
                image: UIImage(systemName: pinned ? "pin.slash" : "pin")
            ) { [weak self] _ in
                NativeSheetHaptics.selection()
                if pinned { self?.pinnedModelIds.remove(model.id) }
                else { self?.pinnedModelIds.insert(model.id) }
                self?.tableView.reloadRows(at: [indexPath], with: .none)
                self?.onTogglePin(model.id)
            }
            return UIMenu(children: [action])
        }
    }

    func updateModels(_ updated: [NativeModelSelectorOption]) {
        models = updated
        applyFilter()
    }

    func updateSearchResults(for searchController: UISearchController) {
        query = searchController.searchBar.text?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        applyFilter()
    }

    private func applyFilter() {
        filteredModels = query.isEmpty ? models : models.filter { model in
            model.name.lowercased().contains(query)
                || model.id.lowercased().contains(query)
                || (model.subtitle?.lowercased().contains(query) ?? false)
                || model.tags.contains { $0.lowercased().contains(query) }
        }
        if isViewLoaded { tableView.reloadData() }
    }
}

private final class NativeModelTagButton: UIButton {
    init(text: String) {
        super.init(frame: .zero)

        var configuration = UIButton.Configuration.gray()
        configuration.title = text.uppercased()
        configuration.buttonSize = .mini
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(
            top: 2,
            leading: 6,
            bottom: 2,
            trailing: 6
        )
        configuration.baseForegroundColor = NativeSheetTheme.shared.secondaryForeground
        configuration.baseBackgroundColor = NativeSheetTheme.shared.elevatedSurface
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            incoming in
            var outgoing = incoming
            outgoing.font = .preferredFont(forTextStyle: .caption1)
            return outgoing
        }
        self.configuration = configuration

        isUserInteractionEnabled = false
        titleLabel?.adjustsFontForContentSizeCategory = true
        titleLabel?.numberOfLines = 1
        titleLabel?.lineBreakMode = .byTruncatingTail
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) {
        nil
    }
}

final class NativeOptionsSelectorTableViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let configuration: NativeOptionsSelectorConfiguration
    private let onSelect: (String) -> Void
    private let onClose: () -> Void
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let filterButton = UIButton(type: .system)
    private var selectedFilter: String?
    private var query = ""
    private var filteredOptions: [NativeSheetOption]

    fileprivate init(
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
        _ payload: [String: Any], filterGroup: String?
    ) -> UIViewController? {
        guard let configuration = NativeOptionsSelectorConfiguration(payload) else { return nil }
        let controller = NativeOptionsSelectorTableViewController(
            configuration: configuration, onSelect: { _ in }, onClose: {}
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
            searchController.obscuresBackgroundDuringPresentation = false
            navigationItem.searchController = searchController
            navigationItem.hidesSearchBarWhenScrolling = false
        }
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
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let option = filteredOptions[indexPath.row]
        guard option.enabled else { return }
        NativeSheetHaptics.selection()
        onSelect(option.id)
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
        tableView.contentInset.bottom = 52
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

private final class NativeModelSelectorTableViewCell: UITableViewCell {

    override func layoutSubviews() {
        super.layoutSubviews()
        NativeSheetSettingsStyle.alignSeparator(of: self, toLeadingOf: textStack)
    }
    private let avatarView = NativeModelAvatarView(side: 32)
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let tagsStack = UIStackView()
    private let textStack = UIStackView()
    private let pinImageView = UIImageView(image: UIImage(systemName: "pin.fill"))
    private var pinWidthConstraint: NSLayoutConstraint?
    private var textTrailingToPinConstraint: NSLayoutConstraint?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        configureViews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        avatarView.cancelImageLoad()
    }

    func configure(
        model: NativeModelSelectorOption,
        isSelected: Bool,
        isPinned: Bool,
        avatarCacheIdentifier: String
    ) {
        titleLabel.text = model.name
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.textColor = NativeSheetTheme.shared.foreground
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 2

        let subtitle = model.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        subtitleLabel.text = subtitle
        subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
        subtitleLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.numberOfLines = 2
        subtitleLabel.isHidden = subtitle.isEmpty

        configureTags(model.tags)

        avatarView.configure(
            name: model.name,
            avatarUrl: model.avatarUrl,
            avatarData: model.avatarData,
            avatarHeaders: model.avatarHeaders,
            sfSymbol: model.sfSymbol,
            usesTemplateImage: model.id.hasPrefix("hermes:agent:"),
            avatarCacheIdentifier: avatarCacheIdentifier
        )

        accessoryType = isSelected ? .checkmark : .none
        pinImageView.isHidden = !isPinned
        pinWidthConstraint?.constant = isPinned ? 16 : 0
        textTrailingToPinConstraint?.constant = isPinned ? -NativeSheetSettingsStyle.iconSpacing : 0
        selectionStyle = .default
        isUserInteractionEnabled = true
        NativeSheetSettingsStyle.applyCellStyle(self)
    }

    private func configureTags(_ tags: [String]) {
        tagsStack.arrangedSubviews.forEach { view in
            tagsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let sortedTags = tags.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        let visibleTags = sortedTags.prefix(3)
        for tag in visibleTags {
            addTagLabel(tag)
        }
        if sortedTags.count > visibleTags.count {
            addTagLabel("+\(sortedTags.count - visibleTags.count)")
        }
        if !sortedTags.isEmpty {
            let spacer = UIView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            tagsStack.addArrangedSubview(spacer)
        }
        tagsStack.isHidden = sortedTags.isEmpty
    }

    private func addTagLabel(_ text: String) {
        let button = NativeModelTagButton(text: text)
        button.widthAnchor.constraint(lessThanOrEqualToConstant: 120).isActive = true
        tagsStack.addArrangedSubview(button)
    }

    private func configureViews() {
        backgroundColor = NativeSheetTheme.shared.surface
        contentView.addSubview(avatarView)
        contentView.addSubview(textStack)
        contentView.addSubview(pinImageView)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.alignment = .fill
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)
        textStack.addArrangedSubview(tagsStack)
        tagsStack.translatesAutoresizingMaskIntoConstraints = false
        tagsStack.axis = .horizontal
        tagsStack.spacing = 4
        tagsStack.alignment = .center
        tagsStack.distribution = .fill
        tagsStack.isHidden = true
        pinImageView.translatesAutoresizingMaskIntoConstraints = false
        pinImageView.contentMode = .scaleAspectFit
        pinImageView.tintColor = NativeSheetTheme.shared.icon
        pinImageView.isHidden = true
        pinImageView.setContentHuggingPriority(.required, for: .horizontal)
        pinWidthConstraint = pinImageView.widthAnchor.constraint(equalToConstant: 0)
        textTrailingToPinConstraint = textStack.trailingAnchor.constraint(
            equalTo: pinImageView.leadingAnchor
        )

        NSLayoutConstraint.activate([
            avatarView.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            avatarView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            avatarView.widthAnchor.constraint(equalToConstant: 32),
            avatarView.heightAnchor.constraint(equalToConstant: 32),

            textStack.leadingAnchor.constraint(
                equalTo: avatarView.trailingAnchor,
                constant: NativeSheetSettingsStyle.iconSpacing
            ),
            textTrailingToPinConstraint!,
            textStack.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor),
            textStack.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor),
            pinImageView.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            pinImageView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            pinImageView.heightAnchor.constraint(equalToConstant: 16),
            pinWidthConstraint!,
        ])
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
    private let textStack = UIStackView()
    private var hierarchyWidthConstraint: NSLayoutConstraint?
    private var iconWidthConstraint: NSLayoutConstraint?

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

        hierarchyWidthConstraint = hierarchyGuideView.widthAnchor.constraint(equalToConstant: 0)
        hierarchyWidthConstraint?.isActive = true
        iconWidthConstraint = iconView.widthAnchor.constraint(
            equalToConstant: NativeSheetSettingsStyle.iconSize
        )
        iconWidthConstraint?.isActive = true

        NSLayoutConstraint.activate([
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
            textStack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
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

func nativeSheetImageCacheKey(
    rawUrl: String,
    headers: [String: String]
) -> NSString {
    guard !headers.isEmpty else {
        return NSString(string: rawUrl)
    }

    let canonicalHeaders = headers
        .map { ($0.key.lowercased(), $0.value) }
        .sorted {
            if $0.0 == $1.0 { return $0.1 < $1.1 }
            return $0.0 < $1.0
        }
    var digestInput = Data()

    func appendComponent(_ value: String) {
        var byteCount = UInt64(value.utf8.count).bigEndian
        withUnsafeBytes(of: &byteCount) { digestInput.append(contentsOf: $0) }
        digestInput.append(contentsOf: value.utf8)
    }

    appendComponent(rawUrl)
    for (key, value) in canonicalHeaders {
        appendComponent(key)
        appendComponent(value)
    }

    let fingerprint = SHA256.hash(data: digestInput)
        .map { String(format: "%02x", $0) }
        .joined()
    return NSString(string: "\(rawUrl)#headers=\(fingerprint)")
}

func nativeSheetAvatarDataCacheKey(
    cacheIdentifier: String,
    data: Data,
    targetPixelSize: Int
) -> NSString {
    let fingerprint = SHA256.hash(data: data)
        .map { String(format: "%02x", $0) }
        .joined()
    return NSString(
        string: "data:\(cacheIdentifier)#sha256=\(fingerprint)#px=\(targetPixelSize)"
    )
}

func nativeSheetImageSessionConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 10
    configuration.timeoutIntervalForResource = 15
    configuration.httpMaximumConnectionsPerHost = 4
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    return configuration
}

final class NativeSheetImageLoadToken {
    private let lock = NSLock()
    private var cancellationHandler: (() -> Void)?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        let value = cancelled
        lock.unlock()
        return value
    }

    func installCancellationHandler(_ handler: @escaping () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            handler()
            return
        }
        cancellationHandler = handler
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        cancelled = true
        let handler = cancellationHandler
        cancellationHandler = nil
        lock.unlock()
        handler?()
    }
}

private struct NativeSheetHTTPOrigin: Equatable {
    let scheme: String
    let host: String
    let port: Int

    init?(_ url: URL) {
        guard let components = URLComponents(
            url: url,
            resolvingAgainstBaseURL: false
        ),
        let rawScheme = components.scheme?.lowercased(),
        rawScheme == "http" || rawScheme == "https",
        let rawHost = components.host?.lowercased(),
        !rawHost.isEmpty,
        components.user == nil,
        components.password == nil else {
            return nil
        }
        scheme = rawScheme
        host = rawHost
        port = components.port ?? (rawScheme == "https" ? 443 : 80)
    }
}

func nativeSheetRedirectStaysWithinOrigin(
    originalURL: URL,
    redirectURL: URL
) -> Bool {
    guard let original = NativeSheetHTTPOrigin(originalURL),
          let redirected = NativeSheetHTTPOrigin(redirectURL) else {
        return false
    }
    if original == redirected {
        return true
    }

    // Google's public favicon endpoint always redirects the headerless image
    // request to a numbered gstatic shard. Keep the general same-origin rule,
    // but allow this exact HTTPS asset hop so source favicons can render.
    guard original.scheme == "https",
          original.host == "www.google.com",
          original.port == 443,
          originalURL.path == "/s2/favicons",
          redirected.scheme == "https",
          redirected.port == 443,
          redirectURL.path == "/faviconV2" else {
        return false
    }
    return redirected.host.range(
        of: #"^t[0-9]+\.gstatic\.com$"#,
        options: .regularExpression
    ) != nil
}

/// Builds an image request without allowing caller-supplied credentials to
/// choose their own destination. Headerless HTTP(S) URLs remain valid, while
/// nonempty headers are forwarded only for the explicitly trusted origin.
func nativeSheetImageRequest(
    rawUrl: String,
    headers: [String: String],
    trustedServerOriginURL: URL?
) -> URLRequest? {
    guard let url = URL(string: rawUrl),
          let targetOrigin = NativeSheetHTTPOrigin(url) else {
        return nil
    }
    var request = URLRequest(url: url)
    guard !headers.isEmpty,
          let trustedServerOriginURL,
          let trustedOrigin = NativeSheetHTTPOrigin(trustedServerOriginURL),
          targetOrigin == trustedOrigin else {
        return request
    }
    for (key, value) in headers {
        request.setValue(value, forHTTPHeaderField: key)
    }
    return request
}

final class NativeSheetRequestAdmission {
    private let lock = NSLock()
    private let limit: Int
    private var outstanding = 0

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() -> Bool {
        lock.lock()
        guard outstanding < limit else {
            lock.unlock()
            return false
        }
        outstanding += 1
        lock.unlock()
        return true
    }

    func release() {
        lock.lock()
        outstanding = max(0, outstanding - 1)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        let value = outstanding
        lock.unlock()
        return value
    }
}

private final class NativeSheetBoundedImageClient: NSObject, URLSessionDataDelegate {
    static let shared = NativeSheetBoundedImageClient()
    private static let maximumOutstandingRequests = 24

    private final class RequestState {
        let maxBytes: Int
        let originalURL: URL
        let completion: (Data?) -> Void
        var receivedData = Data()

        init(
            maxBytes: Int,
            originalURL: URL,
            completion: @escaping (Data?) -> Void
        ) {
            self.maxBytes = maxBytes
            self.originalURL = originalURL
            self.completion = completion
        }
    }

    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.cogwheel.conduit.native-sheet-image-network"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let stateLock = NSLock()
    private let admission = NativeSheetRequestAdmission(
        limit: NativeSheetBoundedImageClient.maximumOutstandingRequests
    )
    private var requests: [Int: RequestState] = [:]
    private lazy var session = URLSession(
        configuration: nativeSheetImageSessionConfiguration(),
        delegate: self,
        delegateQueue: delegateQueue
    )

    private override init() {
        super.init()
    }

    func load(
        _ request: URLRequest,
        maxBytes: Int,
        completion: @escaping (Data?) -> Void
    ) -> NativeSheetImageLoadToken {
        let token = NativeSheetImageLoadToken()
        guard maxBytes > 0,
              let originalURL = request.url,
              NativeSheetHTTPOrigin(originalURL) != nil,
              admission.acquire() else {
            completion(nil)
            token.cancel()
            return token
        }

        let task = session.dataTask(with: request)
        let state = RequestState(
            maxBytes: maxBytes,
            originalURL: originalURL,
            completion: completion
        )
        stateLock.lock()
        requests[task.taskIdentifier] = state
        stateLock.unlock()
        token.installCancellationHandler { [weak self, weak task] in
            task?.cancel()
            self?.finish(taskIdentifier: task?.taskIdentifier, data: nil)
        }
        task.resume()
        return token
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let state = requestState(for: task.taskIdentifier),
              let redirectURL = request.url,
              nativeSheetRedirectStaysWithinOrigin(
                originalURL: state.originalURL,
                redirectURL: redirectURL
              ) else {
            completionHandler(nil)
            task.cancel()
            finish(taskIdentifier: task.taskIdentifier, data: nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let state = requestState(for: dataTask.taskIdentifier) else {
            completionHandler(.cancel)
            return
        }
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            completionHandler(.cancel)
            finish(taskIdentifier: dataTask.taskIdentifier, data: nil)
            return
        }
        if let mimeType = response.mimeType,
           !mimeType.lowercased().hasPrefix("image/") {
            completionHandler(.cancel)
            finish(taskIdentifier: dataTask.taskIdentifier, data: nil)
            return
        }
        if response.expectedContentLength > Int64(state.maxBytes) {
            completionHandler(.cancel)
            finish(taskIdentifier: dataTask.taskIdentifier, data: nil)
            return
        }
        if response.expectedContentLength > 0 {
            stateLock.lock()
            state.receivedData.reserveCapacity(
                min(Int(response.expectedContentLength), state.maxBytes)
            )
            stateLock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        stateLock.lock()
        guard let state = requests[dataTask.taskIdentifier] else {
            stateLock.unlock()
            dataTask.cancel()
            return
        }
        guard data.count <= state.maxBytes - state.receivedData.count else {
            stateLock.unlock()
            dataTask.cancel()
            finish(taskIdentifier: dataTask.taskIdentifier, data: nil)
            return
        }
        state.receivedData.append(data)
        stateLock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        stateLock.lock()
        let state = requests[task.taskIdentifier]
        let data = error == nil && state?.receivedData.isEmpty == false
            ? state?.receivedData
            : nil
        stateLock.unlock()
        guard state != nil else { return }
        finish(taskIdentifier: task.taskIdentifier, data: data)
    }

    private func requestState(for taskIdentifier: Int) -> RequestState? {
        stateLock.lock()
        let state = requests[taskIdentifier]
        stateLock.unlock()
        return state
    }

    private func finish(taskIdentifier: Int?, data: Data?) {
        guard let taskIdentifier else { return }
        stateLock.lock()
        let state = requests.removeValue(forKey: taskIdentifier)
        stateLock.unlock()
        guard let state else { return }
        admission.release()
        state.completion(data)
    }
}

enum NativeSheetImageLoader {
    private final class InFlightRequest {
        let requestId: UUID
        var callbacks: [UUID: (NativeSheetImageLoadToken, (UIImage) -> Void)]
        var networkToken: NativeSheetImageLoadToken?

        init(
            requestId: UUID,
            callbackId: UUID,
            token: NativeSheetImageLoadToken,
            completion: @escaping (UIImage) -> Void
        ) {
            self.requestId = requestId
            callbacks = [callbackId: (token, completion)]
        }
    }

    private static let maxEncodedBytes = 2 * 1024 * 1024
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 128
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    private static let stateLock = NSLock()
    private static var inFlight: [NSString: InFlightRequest] = [:]
    private static var avatarHashExecutionObserver: ((Bool) -> Void)?
    private static let processingQueue = DispatchQueue(
        label: "app.cogwheel.conduit.native-sheet-images",
        qos: .userInitiated
    )

    static func setAvatarHashExecutionObserverForTesting(
        _ observer: ((Bool) -> Void)?
    ) {
        stateLock.lock()
        avatarHashExecutionObserver = observer
        stateLock.unlock()
    }

    @discardableResult
    static func load(
        rawUrl: String,
        headers: [String: String] = [:],
        trustedServerOriginURL: URL? = nil,
        targetPixelSize: Int = 96,
        completion: @escaping (UIImage) -> Void
    ) -> NativeSheetImageLoadToken {
        let token = NativeSheetImageLoadToken()
        if rawUrl.hasPrefix("data:image") {
            processingQueue.async {
                guard !token.isCancelled else { return }
                guard let image = decodeDataImage(
                    rawUrl,
                    targetPixelSize: targetPixelSize
                ) else { return }
                deliver(image, token: token, completion: completion)
            }
            return token
        }

        guard let request = nativeSheetImageRequest(
            rawUrl: rawUrl,
            headers: headers,
            trustedServerOriginURL: trustedServerOriginURL
        ) else {
            return token
        }

        let forwardedHeaders = request.allHTTPHeaderFields ?? [:]
        let baseKey = nativeSheetImageCacheKey(
            rawUrl: rawUrl,
            headers: forwardedHeaders
        )
        let cacheKey = NSString(string: "\(baseKey)#px=\(targetPixelSize)")
        if let cached = cache.object(forKey: cacheKey) {
            deliver(cached, token: token, completion: completion)
            return token
        }

        let callbackId = UUID()
        let requestId = register(
            cacheKey: cacheKey,
            callbackId: callbackId,
            token: token,
            completion: completion
        )
        guard let requestId else { return token }

        let networkToken = NativeSheetBoundedImageClient.shared.load(
            request,
            maxBytes: maxEncodedBytes
        ) { data in
            processingQueue.async {
                let image = data.flatMap {
                    downsample(data: $0, targetPixelSize: targetPixelSize)
                }
                finish(
                    cacheKey: cacheKey,
                    requestId: requestId,
                    image: image
                )
            }
        }
        installNetworkToken(
            networkToken,
            cacheKey: cacheKey,
            requestId: requestId
        )
        return token
    }

    @discardableResult
    static func load(
        data: Data,
        cacheIdentifier: String? = nil,
        targetPixelSize: Int,
        completion: @escaping (UIImage) -> Void
    ) -> NativeSheetImageLoadToken {
        let token = NativeSheetImageLoadToken()
        guard !data.isEmpty, data.count <= maxEncodedBytes else { return token }
        processingQueue.async {
            guard !token.isCancelled else { return }
            stateLock.lock()
            let observer = avatarHashExecutionObserver
            stateLock.unlock()
            observer?(Thread.isMainThread)
            let cacheKey = cacheIdentifier.map {
                nativeSheetAvatarDataCacheKey(
                    cacheIdentifier: $0,
                    data: data,
                    targetPixelSize: targetPixelSize
                )
            }
            guard !token.isCancelled else { return }
            if let cacheKey, let cached = cache.object(forKey: cacheKey) {
                deliver(cached, token: token, completion: completion)
                return
            }
            if let cacheKey {
                let callbackId = UUID()
                let requestId = register(
                    cacheKey: cacheKey,
                    callbackId: callbackId,
                    token: token,
                    completion: completion
                )
                guard let requestId else { return }
                let image = downsample(
                    data: data,
                    targetPixelSize: targetPixelSize
                )
                finish(
                    cacheKey: cacheKey,
                    requestId: requestId,
                    image: image
                )
                return
            }
            let image = downsample(
                data: data,
                targetPixelSize: targetPixelSize
            )
            if let image {
                deliver(image, token: token, completion: completion)
            }
        }
        return token
    }

    private static func register(
        cacheKey: NSString,
        callbackId: UUID,
        token: NativeSheetImageLoadToken,
        completion: @escaping (UIImage) -> Void
    ) -> UUID? {
        stateLock.lock()
        let requestId: UUID?
        if let request = inFlight[cacheKey] {
            request.callbacks[callbackId] = (token, completion)
            requestId = nil
        } else {
            let newRequestId = UUID()
            inFlight[cacheKey] = InFlightRequest(
                requestId: newRequestId,
                callbackId: callbackId,
                token: token,
                completion: completion
            )
            requestId = newRequestId
        }
        stateLock.unlock()
        token.installCancellationHandler {
            cancelSubscriber(cacheKey: cacheKey, callbackId: callbackId)
        }
        return requestId
    }

    private static func cancelSubscriber(
        cacheKey: NSString,
        callbackId: UUID
    ) {
        var networkToken: NativeSheetImageLoadToken?
        stateLock.lock()
        if let request = inFlight[cacheKey] {
            request.callbacks.removeValue(forKey: callbackId)
            if request.callbacks.isEmpty {
                inFlight.removeValue(forKey: cacheKey)
                networkToken = request.networkToken
            }
        }
        stateLock.unlock()
        networkToken?.cancel()
    }

    private static func installNetworkToken(
        _ token: NativeSheetImageLoadToken,
        cacheKey: NSString,
        requestId: UUID
    ) {
        stateLock.lock()
        if let request = inFlight[cacheKey],
           request.requestId == requestId,
           !request.callbacks.isEmpty {
            request.networkToken = token
            stateLock.unlock()
        } else {
            stateLock.unlock()
            token.cancel()
        }
    }

    private static func finish(
        cacheKey: NSString,
        requestId: UUID,
        image: UIImage?
    ) {
        stateLock.lock()
        let request: InFlightRequest?
        if inFlight[cacheKey]?.requestId == requestId {
            request = inFlight.removeValue(forKey: cacheKey)
        } else {
            request = nil
        }
        stateLock.unlock()
        guard let request else { return }
        if let image {
            let pixelWidth = Int(image.size.width * image.scale)
            let pixelHeight = Int(image.size.height * image.scale)
            cache.setObject(
                image,
                forKey: cacheKey,
                cost: max(1, pixelWidth * pixelHeight * 4)
            )
        }
        guard let image else { return }
        DispatchQueue.main.async {
            request.callbacks.values.forEach { token, callback in
                guard !token.isCancelled else { return }
                callback(image)
            }
        }
    }

    /// Narrow test seam for reproducing stale completion and token-install
    /// races without issuing a real network request.
    static func beginInFlightRequestForTesting(
        cacheKey: NSString,
        completion: @escaping (UIImage) -> Void
    ) -> (token: NativeSheetImageLoadToken, requestId: UUID?) {
        let token = NativeSheetImageLoadToken()
        let requestId = register(
            cacheKey: cacheKey,
            callbackId: UUID(),
            token: token,
            completion: completion
        )
        return (token, requestId)
    }

    static func installNetworkTokenForTesting(
        _ token: NativeSheetImageLoadToken,
        cacheKey: NSString,
        requestId: UUID
    ) {
        installNetworkToken(
            token,
            cacheKey: cacheKey,
            requestId: requestId
        )
    }

    static func finishInFlightRequestForTesting(
        cacheKey: NSString,
        requestId: UUID,
        image: UIImage?
    ) {
        finish(cacheKey: cacheKey, requestId: requestId, image: image)
    }

    private static func deliver(
        _ image: UIImage,
        token: NativeSheetImageLoadToken,
        completion: @escaping (UIImage) -> Void
    ) {
        let callback = {
            guard !token.isCancelled else { return }
            completion(image)
        }
        if Thread.isMainThread {
            callback()
        } else {
            DispatchQueue.main.async(execute: callback)
        }
    }

    private static func decodeDataImage(
        _ dataUrl: String,
        targetPixelSize: Int
    ) -> UIImage? {
        guard let commaIndex = dataUrl.firstIndex(of: ",") else {
            return nil
        }
        let payload = dataUrl[dataUrl.index(after: commaIndex)...]
        // A base64 payload is roughly 4/3 the decoded size. Reject it before
        // allocating a potentially huge intermediary String/Data pair.
        guard payload.utf8.count <= (maxEncodedBytes * 4 / 3) + 8 else {
            return nil
        }
        guard let data = Data(base64Encoded: String(payload)),
              data.count <= maxEncodedBytes else {
            return nil
        }
        return downsample(data: data, targetPixelSize: targetPixelSize)
    }

    private static func downsample(
        data: Data,
        targetPixelSize: Int
    ) -> UIImage? {
        autoreleasepool {
            guard targetPixelSize > 0,
                  let source = CGImageSourceCreateWithData(
                      data as CFData,
                      [kCGImageSourceShouldCache: false] as CFDictionary
                  ) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: targetPixelSize,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                options as CFDictionary
            ) else { return nil }
            return UIImage(cgImage: cgImage)
        }
    }
}

private final class NativeModelAvatarView: UIView {
    private let imageView = UIImageView()
    private let initialsLabel = UILabel()
    private let symbolView = UIImageView()
    private var expectedImageUrl: String?
    private var imageGeneration = UUID()
    private var imageLoadToken: NativeSheetImageLoadToken?

    init(side: CGFloat = 32) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        clipsToBounds = true

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFill
        imageView.isHidden = true
        addSubview(imageView)

        initialsLabel.translatesAutoresizingMaskIntoConstraints = false
        initialsLabel.font = .preferredFont(forTextStyle: .footnote)
        initialsLabel.adjustsFontForContentSizeCategory = true
        initialsLabel.textAlignment = .center
        addSubview(initialsLabel)

        symbolView.translatesAutoresizingMaskIntoConstraints = false
        // A system symbol (Apple's models: a phone, a cloud) at the optical
        // size and weight of the solid brand logos beside it -- about 19 pt
        // across -- drawn unscaled, so a line glyph is not thinned into a
        // smaller box.
        symbolView.contentMode = .center
        symbolView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
            pointSize: 18,
            weight: .semibold
        )
        symbolView.isHidden = true
        addSubview(symbolView)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),

            initialsLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            initialsLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            initialsLabel.topAnchor.constraint(equalTo: topAnchor),
            initialsLabel.bottomAnchor.constraint(equalTo: bottomAnchor),

            symbolView.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbolView.centerYAnchor.constraint(equalTo: centerYAnchor),
            symbolView.widthAnchor.constraint(equalToConstant: 26),
            symbolView.heightAnchor.constraint(equalToConstant: 26),
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        imageLoadToken?.cancel()
    }

    func cancelImageLoad() {
        imageLoadToken?.cancel()
        imageLoadToken = nil
        imageGeneration = UUID()
        expectedImageUrl = nil
    }

    func configure(
        name: String,
        avatarUrl: String?,
        avatarData: Data?,
        avatarHeaders: [String: String],
        sfSymbol: String?,
        usesTemplateImage: Bool = false,
        avatarCacheIdentifier: String? = nil
    ) {
        imageLoadToken?.cancel()
        imageLoadToken = nil
        imageGeneration = UUID()
        let generation = imageGeneration
        expectedImageUrl = avatarUrl
        imageView.image = nil
        imageView.tintColor = nil
        imageView.contentMode = .scaleAspectFill
        imageView.isHidden = true

        // One neutral plate for every model, like Settings' icon tiles: the
        // logo tells models apart, not an arbitrary colour per name.
        let ink = NativeSheetTheme.shared.secondaryForeground
        backgroundColor = NativeSheetTheme.shared.input
        layer.borderColor = NativeSheetTheme.shared.border
            .resolvedColor(with: traitCollection)
            .withAlphaComponent(0.35)
            .cgColor

        if let sfSymbol, !sfSymbol.isEmpty {
            symbolView.image = UIImage(systemName: sfSymbol)
            // The full ink the logos are rendered in, not the initials' grey.
            symbolView.tintColor = NativeSheetTheme.shared.foreground
            symbolView.isHidden = false
            initialsLabel.isHidden = true
        } else {
            symbolView.isHidden = true
            initialsLabel.text = name
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(1)
                .uppercased()
            initialsLabel.textColor = ink
            initialsLabel.isHidden = false
        }

        if let avatarData {
            imageLoadToken = NativeSheetImageLoader.load(
                data: avatarData,
                cacheIdentifier: avatarCacheIdentifier,
                targetPixelSize: 96
            ) { [weak self] image in
                guard let self, self.imageGeneration == generation else { return }
                self.imageView.image = usesTemplateImage
                    ? image.withRenderingMode(.alwaysTemplate)
                    : image
                self.imageView.tintColor = usesTemplateImage
                    ? NativeSheetTheme.shared.foreground
                    : nil
                self.imageView.contentMode = usesTemplateImage ? .scaleAspectFit : .scaleAspectFill
                self.imageView.isHidden = false
                self.initialsLabel.isHidden = true
                self.symbolView.isHidden = true
            }
            return
        }

        guard let avatarUrl, !avatarUrl.isEmpty else {
            return
        }

        // Dart builds nonempty avatar headers only for URLs on the active
        // server origin (see imageUrlIsServerOrigin), so the avatar URL itself
        // is the origin these credentials were issued for. Cross-origin
        // redirects still drop the request entirely.
        imageLoadToken = NativeSheetImageLoader.load(
            rawUrl: avatarUrl,
            headers: avatarHeaders,
            trustedServerOriginURL: URL(string: avatarUrl),
            targetPixelSize: 96
        ) { [weak self] image in
            guard let self,
                  self.imageGeneration == generation,
                  self.expectedImageUrl == avatarUrl else { return }
            self.imageView.image = usesTemplateImage
                ? image.withRenderingMode(.alwaysTemplate)
                : image
            self.imageView.tintColor = usesTemplateImage
                ? NativeSheetTheme.shared.foreground
                : nil
            self.imageView.contentMode = usesTemplateImage ? .scaleAspectFit : .scaleAspectFill
            self.imageView.isHidden = false
            self.initialsLabel.isHidden = true
            self.symbolView.isHidden = true
        }
    }
}

private final class NativeTextEditorViewController: UIViewController, UITextViewDelegate {
    private let configuration: NativeTextEditorConfiguration
    private let onChange: (String) -> Void
    private let onClose: () -> Void
    private let onSend: () -> Void
    private let textView = UITextView()
    private let placeholderLabel = UILabel()

    var closeActionId: String { configuration.closeActionId }

    init(
        configuration: NativeTextEditorConfiguration,
        onChange: @escaping (String) -> Void,
        onClose: @escaping () -> Void,
        onSend: @escaping () -> Void
    ) {
        self.configuration = configuration
        self.onChange = onChange
        self.onClose = onClose
        self.onSend = onSend
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = configuration.title
        view.backgroundColor = NativeSheetTheme.shared.background
        navigationItem.leftBarButtonItem = iconBarButton(
            systemName: "xmark",
            action: UIAction { [weak self] _ in self?.closeTapped() }
        )
        let sendButton = UIBarButtonItem(
            title: configuration.sendLabel,
            primaryAction: UIAction { [weak self] _ in self?.sendTapped() }
        )
        sendButton.style = .done
        navigationItem.rightBarButtonItem = sendButton

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = .clear
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = NativeSheetTheme.shared.foreground
        textView.tintColor = NativeSheetTheme.shared.accent
        textView.text = configuration.initialValue
        textView.delegate = self
        textView.keyboardDismissMode = .interactive
        textView.alwaysBounceVertical = true
        textView.textContainerInset = UIEdgeInsets(top: 16, left: 0, bottom: 16, right: 0)
        textView.textContainer.lineFragmentPadding = 0

        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.text = configuration.placeholder
        placeholderLabel.font = textView.font
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.numberOfLines = 0
        placeholderLabel.adjustsFontForContentSizeCategory = true

        view.addSubview(textView)
        textView.addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            textView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            textView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),

            placeholderLabel.leadingAnchor.constraint(equalTo: textView.leadingAnchor),
            placeholderLabel.trailingAnchor.constraint(equalTo: textView.trailingAnchor),
            placeholderLabel.topAnchor.constraint(equalTo: textView.topAnchor, constant: textView.textContainerInset.top),
        ])

        refreshActions()
    }

    func focusEditor() {
        DispatchQueue.main.async { [weak self] in
            self?.textView.becomeFirstResponder()
        }
    }

    func resultPayload(actionId: String) -> [String: Any] {
        [
            "actionId": actionId,
            "values": [configuration.valueId: textView.text ?? ""],
        ]
    }

    func textViewDidChange(_ textView: UITextView) {
        onChange(textView.text ?? "")
        refreshActions()
    }

    private func refreshActions() {
        placeholderLabel.isHidden = !textView.text.isEmpty
        navigationItem.rightBarButtonItem?.isEnabled =
            !textView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func closeTapped() {
        onClose()
    }

    private func sendTapped() {
        guard !textView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        onSend()
    }
}

private final class NativeDatePickerViewController: UIViewController {
    private let configuration: NativeDatePickerConfiguration
    private let onConfirm: (Date) -> Void
    private let onClose: () -> Void
    private let datePicker = UIDatePicker()

    init(
        configuration: NativeDatePickerConfiguration,
        onConfirm: @escaping (Date) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.configuration = configuration
        self.onConfirm = onConfirm
        self.onClose = onClose
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = configuration.title
        view.backgroundColor = NativeSheetTheme.shared.background
        navigationItem.leftBarButtonItem = iconBarButton(
            systemName: "xmark",
            label: nativeLocalized("native.cancel", "Cancel"),
            action: UIAction { [weak self] _ in self?.cancelTapped() }
        )
        navigationItem.rightBarButtonItem = iconBarButton(
            systemName: "checkmark",
            style: .done,
            action: UIAction { [weak self] _ in self?.doneTapped() }
        )

        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = NativeSheetTheme.shared.surface
        container.layer.cornerRadius = 16
        container.layer.cornerCurve = .continuous

        datePicker.translatesAutoresizingMaskIntoConstraints = false
        datePicker.datePickerMode = .date
        datePicker.preferredDatePickerStyle = .wheels
        datePicker.minimumDate = configuration.firstDate
        datePicker.maximumDate = configuration.lastDate
        datePicker.date = min(
            max(configuration.initialDate, configuration.firstDate),
            configuration.lastDate
        )

        view.addSubview(container)
        container.addSubview(datePicker)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            container.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
            datePicker.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            datePicker.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            datePicker.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            datePicker.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
        ])
    }

    @objc private func cancelTapped() {
        onClose()
    }

    @objc private func doneTapped() {
        NativeSheetHaptics.success()
        onConfirm(datePicker.date)
    }
}

private func configureNavigationCell(
    _ cell: UITableViewCell,
    item: NativeSheetItem,
    showsDisclosure: Bool = true
) {
    // A picker shows what is chosen on the right, as Settings does
    // ("Language   English >"), and drops below the title only when the two
    // do not fit side by side.
    // A read-only fact ("Version   4.3.0") reads the same way. A person or
    // a checked choice keeps its detail under its name.
    let isFact = item.kind == "info" && !showsDisclosure && !item.checked
        && item.avatarName == nil && item.avatarData == nil
    let showsValue = item.kind == "searchablePicker"
        || (isFact && nativeRowValueFits(item.subtitle))
    var content = showsValue
        ? UIListContentConfiguration.valueCell()
        : cell.defaultContentConfiguration()
    content.text = item.title
    content.secondaryText = showsValue
        ? (item.selectedOptionLabel ?? item.subtitle)
        : item.subtitle
    let avatar = nativeRowAvatarImage(for: item)
    if let avatar {
        content.image = avatar
    } else if let iconAsset = item.iconAsset {
        content.image = loadFlutterAssetImage(iconAsset)?
            .withRenderingMode(.alwaysTemplate)
            ?? nativeSettingsSymbolImage(item.sfSymbol)
    } else {
        content.image = nativeSettingsSymbolImage(item.sfSymbol)
    }
    NativeSheetSettingsStyle.applyContentStyle(&content, symbol: item.sfSymbol)
    if avatar == nil, let symbolColor = item.symbolColor {
        content.imageProperties.tintColor = symbolColor
    }
    if avatar != nil {
        // A picture keeps its own colors, at the size a symbol takes.
        content.imageProperties.tintColor = nil
        content.imageProperties.maximumSize = CGSize(
            width: nativeRowAvatarDiameter,
            height: nativeRowAvatarDiameter
        )
        content.imageProperties.reservedLayoutSize = CGSize(
            width: nativeRowAvatarDiameter,
            height: nativeRowAvatarDiameter
        )
    } else if item.iconAsset != nil {
        let assetSize = item.iconSize ?? NativeSheetSettingsStyle.iconSize
        content.imageProperties.maximumSize = CGSize(
            width: assetSize,
            height: assetSize
        )
    }
    content.textProperties.font = .preferredFont(forTextStyle: .body)
    if item.destructive {
        content.textProperties.color = NativeSheetTheme.shared.destructive
        content.imageProperties.tintColor = NativeSheetTheme.shared.destructive
    } else if item.accent {
        // An action row (Add Account) takes the accent but every row's
        // weight, as Settings sets its Add rows; its plus symbol and the
        // missing chevron say it acts rather than opens a page.
        content.textProperties.color = NativeSheetTheme.shared.accent
    }
    if showsValue {
        content.secondaryTextProperties.font = .preferredFont(forTextStyle: .body)
        content.secondaryTextProperties.numberOfLines = 1
        content.prefersSideBySideTextAndSecondaryText = true
    }
    if item.kind == "toggle" {
        // A switch's explanation is never cut short.
        content.secondaryTextProperties.numberOfLines = 0
    }
    if item.kind == "info" && !showsDisclosure && !showsValue {
        content.textProperties.numberOfLines = 0
        content.textProperties.lineBreakMode = .byWordWrapping
        content.secondaryTextProperties.numberOfLines = 0
        content.secondaryTextProperties.lineBreakMode = .byWordWrapping
    }
    // A palette shows its colour beside its name, as Calendar shows a
    // calendar's, so the row says what the palette looks like, not only what
    // it is called.
    var swatchedValue: String?
    if showsValue,
       let selected = item.selectedOption,
       let swatch = nativePaletteSwatchImage(selected.currentSwatches) {
        swatchedValue = selected.label
        content.secondaryAttributedText = nativeSwatchedText(
            swatch,
            selected.label,
            font: content.secondaryTextProperties.font,
            color: content.secondaryTextProperties.color
        )
    }
    cell.contentConfiguration = content
    applyTextAccessibilityLabel(to: cell, from: content)
    if let swatchedValue {
        cell.accessibilityLabel = [item.title, swatchedValue].joined(separator: ", ")
    }
    if item.checked {
        // The check takes the accent the sheet tints its views with.
        cell.accessoryType = .checkmark
        cell.accessibilityTraits.insert(.selected)
    } else {
        cell.accessoryType = showsDisclosure ? .disclosureIndicator : .none
        cell.accessibilityTraits.remove(.selected)
    }
    NativeSheetSettingsStyle.applyCellStyle(cell)
}

/// The most options an inline picker lists without a search field.
private let nativeInlinePickerSearchThreshold = 8

/// Whether [value] is short enough to sit on the right of its row, as a
/// value does in Settings, rather than under the title.
private func nativeRowValueFits(_ value: String?) -> Bool {
    guard let value, !value.isEmpty else { return false }
    return value.count <= 32 && !value.contains("\n")
}

/// A row's round picture fills the symbol column exactly, so its title lines
/// up with the titles of the symbol rows around it.
private let nativeRowAvatarDiameter: CGFloat = NativeSheetSettingsStyle.iconColumnWidth

/// A row's round picture: its bytes, cut to a circle, else its name's
/// initials; nil for a row that has neither.
private func nativeRowAvatarImage(for item: NativeSheetItem) -> UIImage? {
    let size = CGSize(width: nativeRowAvatarDiameter, height: nativeRowAvatarDiameter)
    if let data = item.avatarData, let picture = UIImage(data: data) {
        return UIGraphicsImageRenderer(size: size).image { _ in
            let rect = CGRect(origin: .zero, size: size)
            UIBezierPath(ovalIn: rect).addClip()
            let scale = max(size.width / picture.size.width, size.height / picture.size.height)
            let drawn = CGSize(
                width: picture.size.width * scale,
                height: picture.size.height * scale
            )
            picture.draw(in: CGRect(
                x: (size.width - drawn.width) / 2,
                y: (size.height - drawn.height) / 2,
                width: drawn.width,
                height: drawn.height
            ))
        }.withRenderingMode(.alwaysOriginal)
    }
    guard let name = item.avatarName else { return nil }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return nativeMonogramUIImage(
        initials: nativeExtractInitials(from: trimmed.isEmpty ? "User" : trimmed),
        diameter: nativeRowAvatarDiameter
    ).withRenderingMode(.alwaysOriginal)
}

/// VoiceOver otherwise leads with the SF Symbol's generated description
/// ("Paint palette", "trash") instead of the row's title.
private func applyTextAccessibilityLabel(
    to cell: UITableViewCell,
    from content: UIListContentConfiguration
) {
    cell.accessibilityLabel = [content.text, content.secondaryText]
        .compactMap { $0 }
        .filter { !$0.isEmpty }
        .joined(separator: ", ")
}

private final class NativeAvatarView: UIView {
    private let imageView = UIImageView()
    private let initialsLabel = UILabel()
    private let imageGeneration = NativeAvatarSelectionGeneration()
    private var imageLoadToken: NativeSheetImageLoadToken?

    init(profile: NativeSheetProfile, diameter: CGFloat = 88) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: diameter).isActive = true
        heightAnchor.constraint(equalToConstant: diameter).isActive = true
        layer.cornerRadius = diameter / 2
        clipsToBounds = true
        backgroundColor = NativeSheetTheme.shared.surface

        initialsLabel.text = profile.initials
        let fontStyle: UIFont.TextStyle = diameter >= 96 ? .largeTitle : .title2
        initialsLabel.font = .preferredFont(forTextStyle: fontStyle)
        initialsLabel.adjustsFontForContentSizeCategory = true
        initialsLabel.textColor = NativeSheetTheme.shared.secondaryForeground
        initialsLabel.textAlignment = .center
        initialsLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(initialsLabel)

        imageView.contentMode = .scaleAspectFill
        imageView.translatesAutoresizingMaskIntoConstraints = false
        // Until (unless) a photo loads, the initials sit on a grey disc, as
        // a contact without a photo does; the card's own colour would leave
        // them floating with no disc at all.
        imageView.image = nativeMonogramUIImage(
            initials: profile.initials,
            diameter: diameter
        )
        initialsLabel.isHidden = true
        addSubview(imageView)

        NSLayoutConstraint.activate([
            initialsLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            initialsLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            initialsLabel.topAnchor.constraint(equalTo: topAnchor),
            initialsLabel.bottomAnchor.constraint(equalTo: bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        loadImage(profile: profile)
    }

    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        imageLoadToken?.cancel()
    }

    func setPickedPreview(_ image: UIImage?) {
        imageLoadToken?.cancel()
        imageLoadToken = nil
        imageGeneration.invalidate()
        if let image {
            applyNativeAvatarImage(
                image,
                isTemplate: false,
                to: imageView,
                initialsLabel: initialsLabel
            )
        }
    }

    func showRemovedPlaceholder() {
        imageLoadToken?.cancel()
        imageLoadToken = nil
        imageGeneration.invalidate()
        let img = UIImage(systemName: "person.crop.circle.fill")?
            .withRenderingMode(.alwaysTemplate)
        imageView.image = img
        imageView.tintColor = NativeSheetTheme.shared.icon
        imageView.contentMode = .scaleAspectFit
        imageView.isHidden = false
        initialsLabel.isHidden = true
    }

    private func loadImage(profile: NativeSheetProfile) {
        imageLoadToken?.cancel()
        imageLoadToken = nil
        let generation = imageGeneration.begin()
        if let avatarData = profile.avatarData {
            imageLoadToken = NativeSheetImageLoader.load(
                data: avatarData,
                targetPixelSize: 408
            ) { [weak self] image in
                guard let self,
                      self.imageGeneration.isCurrent(generation) else { return }
                applyNativeAvatarImage(
                    image,
                    isTemplate: profile.avatarIsTemplate,
                    to: self.imageView,
                    initialsLabel: self.initialsLabel
                )
            }
            return
        }

        guard let avatarUrl = profile.avatarUrl,
              !avatarUrl.isEmpty else {
            return
        }
        // Dart builds nonempty avatar headers only for URLs on the active
        // server origin (see imageUrlIsServerOrigin), so the avatar URL itself
        // is the origin these credentials were issued for. Cross-origin
        // redirects still drop the request entirely.
        imageLoadToken = NativeSheetImageLoader.load(
            rawUrl: avatarUrl,
            headers: profile.avatarHeaders,
            trustedServerOriginURL: URL(string: avatarUrl),
            targetPixelSize: 408
        ) { [weak self] image in
            guard let self,
                  self.imageGeneration.isCurrent(generation) else { return }
            applyNativeAvatarImage(
                image,
                isTemplate: profile.avatarIsTemplate,
                to: self.imageView,
                initialsLabel: self.initialsLabel
            )
        }
    }
}


/// A sign-in page in a web view over Settings: a dashboard's own sign-in,
/// whose session stays in the web view's cookies. What it types never
/// reaches Conduit. Each main-frame load is Dart's to allow; on the pages
/// Dart names, the request's check runs, and once it says the user is
/// signed in the page closes.
final class NativeWebSignInViewController: UIViewController,
    WKNavigationDelegate,
    WKUIDelegate,
    UIAdaptivePresentationControllerDelegate
{
    typealias Question<Answer> = (String, @escaping (Answer) -> Void) -> Void

    private let request: PlatformWebSignInRequest
    private let startURL: URL
    /// Nil ends the sign-in.
    private let allowsNavigation: Question<Bool?>
    private let checksPage: Question<Bool>
    private var onFinish: ((Bool) -> Void)?
    private var webView: WKWebView?
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let failureLabel = UILabel()
    private var checking = false

    /// The page whose load failed, which Retry loads again: an identity
    /// provider's, when that is where the sign-in failed. Reloading the
    /// dashboard's sign-in instead would count as its return, after which
    /// the flow may not leave for the provider again.
    private var failedURL: URL?

    /// What Retry loads.
    var retryURL: URL { failedURL ?? startURL }

    init(
        request: PlatformWebSignInRequest,
        startURL: URL,
        allowsNavigation: @escaping Question<Bool?>,
        checksPage: @escaping Question<Bool>,
        onFinish: @escaping (Bool) -> Void
    ) {
        self.request = request
        self.startURL = startURL
        self.allowsNavigation = allowsNavigation
        self.checksPage = checksPage
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = request.title
        view.backgroundColor = .systemBackground
        // An opaque bar: the page under it brings its own colours, which a
        // see-through bar would put behind the title.
        let bar = UINavigationBarAppearance()
        bar.configureWithOpaqueBackground()
        navigationItem.standardAppearance = bar
        navigationItem.scrollEdgeAppearance = bar
        navigationItem.compactAppearance = bar
        // The default store: the app reads the session's cookies there.
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        self.webView = webView

        failureLabel.text = request.loadFailedMessage
        failureLabel.textAlignment = .center
        failureLabel.numberOfLines = 0
        failureLabel.font = .preferredFont(forTextStyle: .body)
        failureLabel.adjustsFontForContentSizeCategory = true
        failureLabel.textColor = .secondaryLabel
        failureLabel.isHidden = true
        failureLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(failureLabel)

        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)

        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            failureLabel.leadingAnchor.constraint(
                equalTo: view.layoutMarginsGuide.leadingAnchor
            ),
            failureLabel.trailingAnchor.constraint(
                equalTo: view.layoutMarginsGuide.trailingAnchor
            ),
            failureLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: request.cancelLabel,
            style: .plain,
            target: self,
            action: #selector(cancelTapped)
        )
        let reload = UIBarButtonItem(
            barButtonSystemItem: .refresh,
            target: self,
            action: #selector(reloadTapped)
        )
        reload.accessibilityLabel = request.reloadLabel
        navigationItem.rightBarButtonItem = reload
        webView.load(URLRequest(url: startURL))
    }

    @objc private func cancelTapped() {
        finish(false)
        dismiss(animated: true)
    }

    @objc private func reloadTapped() {
        failureLabel.isHidden = true
        let url = retryURL
        failedURL = nil
        webView?.load(URLRequest(url: url))
    }

    private func finish(_ signedIn: Bool) {
        let finish = onFinish
        onFinish = nil
        finish?(signedIn)
    }

    func presentationControllerDidDismiss(
        _ presentationController: UIPresentationController
    ) {
        finish(false)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Gone with whatever closed it -- Settings closed from Dart under
        // it, say, which UIKit reports to no delegate: the sign-in ends,
        // not signed in, so Dart stops waiting.
        let navigation = navigationController
        if navigation?.isBeingDismissed == true
            || navigation?.presentingViewController == nil {
            finish(false)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let frame = navigationAction.targetFrame else {
            // A new window opens nothing.
            decisionHandler(.cancel)
            return
        }
        guard frame.isMainFrame else {
            // Frames load as the page asks.
            decisionHandler(.allow)
            return
        }
        guard let target = navigationAction.request.url?.absoluteString else {
            decisionHandler(.cancel)
            return
        }
        allowsNavigation(target) { [weak self] allowed in
            decisionHandler(allowed == true ? .allow : .cancel)
            guard let self, allowed == nil, self.onFinish != nil else { return }
            self.finish(false)
            self.dismiss(animated: true)
        }
    }

    func webView(
        _ webView: WKWebView,
        didStartProvisionalNavigation navigation: WKNavigation!
    ) {
        failureLabel.isHidden = true
        spinner.startAnimating()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        spinner.stopAnimating()
        guard let loaded = webView.url?.absoluteString else { return }
        // Finished while a check runs: looked at once that check ends.
        guard !checking else {
            finishedWhileChecking = loaded
            return
        }
        considerChecking(loaded)
    }

    /// The page that finished loading while a check ran, if any.
    private var finishedWhileChecking: String?

    private func considerChecking(_ loaded: String) {
        checksPage(loaded) { [weak self] check in
            guard check else { return }
            self?.checkSignedIn(approved: loaded)
        }
    }

    /// A check ended without a sign-in: a page that finished meanwhile, and
    /// is still the one shown, is looked at now.
    private func checkLatestPage() {
        guard let latest = finishedWhileChecking else { return }
        finishedWhileChecking = nil
        guard webView?.url?.absoluteString == latest else { return }
        considerChecking(latest)
    }

    /// Runs the signed-in check on [approved], the page Dart said to check,
    /// and only while it is still the page shown: another may have loaded
    /// while Dart answered.
    private func checkSignedIn(approved: String) {
        guard let webView, !checking, onFinish != nil,
              webView.url?.absoluteString == approved
        else { return }
        checking = true
        webView.callAsyncJavaScript(
            request.checkScript,
            arguments: ["url": request.checkUrl],
            in: nil,
            in: .page
        ) { [weak self] result in
            guard let self else { return }
            self.checking = false
            guard case .success(let value) = result,
                  (value as? Bool) == true || (value as? NSNumber)?.boolValue == true
            else {
                self.checkLatestPage()
                return
            }
            self.finish(true)
            self.dismiss(animated: true)
        }
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        showFailure(error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        showFailure(error)
    }

    private func showFailure(_ error: Error) {
        spinner.stopAnimating()
        let nsError = error as NSError
        // A load this page refused, or replaced with another, is no failure.
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == "WebKitErrorDomain", nsError.code == 102 { return }
        failedURL = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? webView?.url
            ?? failedURL
        failureLabel.isHidden = false
    }
}

extension NativeDetailTableViewController: UICalendarViewDelegate,
    UICalendarSelectionSingleDateDelegate {
    func calendarView(
        _ calendarView: UICalendarView,
        decorationFor dateComponents: DateComponents
    ) -> UICalendarView.Decoration? {
        let colors = calendarMarkColors(dateComponents)
        switch colors.count {
        case 0:
            return nil
        case 1:
            return .default(color: colors[0], size: .medium)
        default:
            return .customView { NativeCalendarDotsView(colors: colors) }
        }
    }

    func calendarView(
        _ calendarView: UICalendarView,
        didChangeVisibleDateComponentsFrom previousDateComponents: DateComponents
    ) {
        calendarMonthPaged(calendarView.visibleDateComponents)
    }

    func dateSelection(
        _ selection: UICalendarSelectionSingleDate,
        didSelectDate dateComponents: DateComponents?
    ) {
        guard let dateComponents else {
            // The chosen day tapped again deselects it; the page still
            // shows that day, so the grid keeps it chosen.
            if let day = detail.calendar?.selectedDay {
                selection.setSelected(day, animated: false)
            }
            return
        }
        guard let key = NativeSheetMonthCalendar.key(dateComponents) else {
            return
        }
        sendCalendarChange(":day", key)
    }
}

extension NativeDetailTableViewController: UISearchBarDelegate {
    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        searchTextChanged(searchText)
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        sendSearch(searchBar.text ?? "")
    }

    func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        // Cancel clears the field: the whole list comes back at once, and
        // the field shows it empty (the page's echo of "" changes nothing).
        searchBar.text = ""
        sendSearch("")
    }
}
