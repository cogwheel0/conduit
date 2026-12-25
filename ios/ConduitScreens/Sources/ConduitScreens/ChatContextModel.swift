import ConduitProtocol
import ConduitStrings
import Foundation

/// The native page's Context & Usage for a Hermes chat: the report
/// `hermes.context.get` serves (a Desktop Gateway's window, what fills it,
/// totals and plan; an API server's totals only) and Compact Now
/// (`hermes.context.compact`, a Desktop Gateway's only).
///
/// Every call is for the chat, conversation and account the sheet opened
/// for: a reply after the page shows another changes nothing, and a second
/// Compact Now while one is out sends nothing.
@MainActor
public final class ChatContextModel {
  public enum Phase: Equatable, Sendable {
    case loading
    case ready
    case loadFailed
  }

  /// What the last Compact Now came to.
  public enum Note: Equatable, Sendable {
    /// A reply runs: Hermes compacts only between turns. Nothing was sent.
    case wait
    case result(HermesCompactResultDto)
    case failed
    /// The server is set to Always use Tailscale, which isn't on.
    case refused(AlwaysRefusal)
  }

  public let chatId: String
  public private(set) var phase: Phase = .loading
  /// Set with `.loadFailed` when the report was refused by Always.
  public private(set) var loadRefusal: AlwaysRefusal?
  public private(set) var report: HermesContextReportDto?
  /// Compact Now is out.
  public private(set) var compacting = false
  public private(set) var note: Note?

  /// Something shown changed.
  public var onChange: (() -> Void)?
  /// The account changed: nothing of the last one's may stay up.
  public var onOwnerGone: (() -> Void)?

  private let client: ScreenHostClient
  private let current: () -> (chatId: String?, conversation: Int)
  private let answering: () -> Bool
  private let conversation: Int
  private var accounts: AccountChanges?
  private var accountGone = false
  private var watching: AnyObject?
  private var loads = 0

  public init(
    client: ScreenHostClient, chatId: String, current: @escaping () -> (chatId: String?, conversation: Int),
    answering: @escaping () -> Bool
  ) {
    self.client = client
    self.chatId = chatId
    self.current = current
    self.answering = answering
    conversation = current().conversation
    accounts = AccountChanges(client) { [weak self] in
      self?.accountGone = true
      self?.onOwnerGone?()
    }
    watching = client.watch { [weak self] event in
      guard let self, case .event(_, .success(let event)) = event else { return }
      switch event {
      // A compaction still running when the sheet asked is done once the
      // chat changes on the server: the report is read again.
      case .chatsChanged(let changed) where self.pending && (changed.chatId == nil || changed.chatId == chatId):
        Task { await self.load() }
      default:
        break
      }
    }
  }

  public var owns: Bool {
    let now = current()
    return now.chatId == chatId && now.conversation == conversation && !accountGone
  }

  /// A compaction runs on the server, started here or before the sheet.
  public var pending: Bool {
    if report?.compacting == true { return true }
    if case .result(let result) = note, result.outcome == .pending { return true }
    return false
  }

  public var compactOffered: Bool { report?.canCompact == true }

  public var compactEnabled: Bool { compactOffered && !compacting && !pending }

  public func load() async {
    guard owns else { return }
    loads += 1
    let load = loads
    if report == nil {
      phase = .loading
      onChange?()
    }
    do {
      let report = try await client.call(Methods.HermesContextGet.self, HermesContextRef(chatId: chatId))
      guard load == loads, owns else { return }
      self.report = report
      phase = .ready
      loadRefusal = nil
      // The report says no compaction runs any more.
      if case .result(let result) = note, result.outcome == .pending, !report.compacting { note = nil }
    } catch {
      sheetLog.error("context-load-failed \((error as? RpcError)?.code.description ?? "other", privacy: .public)")
      guard load == loads, owns else { return }
      // A report already shown stays; a refresh that failed says nothing.
      if report == nil {
        phase = .loadFailed
        loadRefusal = AlwaysRefusal(error)
      }
    }
    onChange?()
  }

  /// Compact Now, keeping `focus` in view when it holds anything.
  /// `compacted` runs when this compaction worked, before Compact Now and
  /// the focus field are offered again.
  public func compact(focus: String, compacted: (() -> Void)? = nil) async {
    guard compactEnabled, owns else { return }
    if answering() {
      note = .wait
      onChange?()
      return
    }
    compacting = true
    note = nil
    onChange?()
    let focus = focus.trimmingCharacters(in: .whitespacesAndNewlines)
    do {
      let result = try await client.call(
        Methods.HermesContextCompact.self, HermesCompact(chatId: chatId, focus: focus.isEmpty ? nil : focus))
      guard owns else { return }
      compacting = false
      note = .result(result)
      if result.outcome == .compacted { compacted?() }
      onChange?()
      await load()
    } catch {
      sheetLog.error("context-compact-failed \((error as? RpcError)?.code.description ?? "other", privacy: .public)")
      guard owns else { return }
      compacting = false
      note = AlwaysRefusal(error).map { .refused($0) } ?? .failed
      onChange?()
    }
  }
}

/// Context & Usage in words, in the order Flutter's sheet and the Mac's
/// list it. Only what the report carries shows: an API server's chat has
/// no window and no plan.
enum ChatContextRows {
  struct Row: Equatable {
    var label: String
    var value: String = ""
    /// A bar under it, 0 to 1.
    var fill: Double?
  }

  struct Section: Equatable {
    var title: String
    var rows: [Row]
  }

  static func sections(_ report: HermesContextReportDto, _ strings: ConduitStrings, now: Date = Date())
    -> [Section]
  {
    let locale = Locale(identifier: strings.localization)
    func n(_ value: Int) -> String { value.formatted(.number.locale(locale)) }
    var sections: [Section] = []

    let max = report.contextMax.flatMap { $0 > 0 ? $0 : nil }
    var window: [Row] = []
    if let used = report.contextUsed, let max {
      // An overfull window reads as full, the bar and the words alike.
      let fill = Swift.min(Swift.max(Double(used) / Double(max), 0), 1)
      var value = strings.hermesContextPercentFull(percent: Int((fill * 100).rounded()))
      if report.contextEstimated { value += " · \(strings.hermesContextEstimatedNote)" }
      window.append(Row(label: strings.hermesContextUsed(used: n(used), max: n(max)), value: value, fill: fill))
      if let total = report.estimatedTotal {
        window.append(Row(label: strings.hermesContextRequestEstimate(tokens: n(total))))
      }
    } else if let total = report.estimatedTotal {
      // No window size, but the next request's estimate is still known.
      window.append(Row(label: strings.hermesContextRequestEstimate(tokens: n(total))))
    } else {
      window.append(Row(label: strings.hermesContextNoWindow))
    }
    let windowTitle = report.model.map { "\(strings.hermesContextWindow) · \($0)" } ?? strings.hermesContextWindow
    sections.append(Section(title: windowTitle, rows: window))

    if !report.categories.isEmpty {
      sections.append(
        Section(
          title: strings.hermesContextBreakdown,
          rows: report.categories.map { part in
            Row(
              label: category(part, strings), value: n(part.tokens),
              fill: max.map { Double(part.tokens) / Double($0) })
          }))
    }

    let totals = report.totals
    var spent: [Row] = []
    for (label, value) in [
      (strings.hermesContextInput, totals.input), (strings.hermesContextOutput, totals.output),
      (strings.hermesContextReasoning, totals.reasoning), (strings.hermesContextCacheRead, totals.cacheRead),
      (strings.hermesContextCacheWrite, totals.cacheWrite),
    ] {
      if let value { spent.append(Row(label: label, value: n(value))) }
    }
    if let hits = totals.cacheHitPercent {
      spent.append(Row(label: strings.hermesContextCacheHits, value: "\(hits)%", fill: Double(hits) / 100))
    }
    for (label, value) in [
      (strings.hermesContextCalls, totals.calls), (strings.hermesContextCompactions, totals.compressions),
    ] {
      if let value { spent.append(Row(label: label, value: n(value))) }
    }
    if let cost = totals.costUsd {
      spent.append(
        Row(
          label: totals.costEstimated ? strings.hermesContextCostEstimated : strings.hermesContextCost,
          value: dollars(cost)))
    }
    if !spent.isEmpty { sections.append(Section(title: strings.hermesContextTotals, rows: spent)) }

    var plan: [Row] = []
    for gauge in report.planGauges + (report.providerPlan?.gauges ?? []) {
      var value = strings.hermesContextUsedPercent(percent: Int((gauge.usedFraction * 100).rounded()))
      if let ms = gauge.resetsAtMs {
        value += " · \(strings.hermesContextResets(time: moment(ms, locale: locale, now: now)))"
      }
      plan.append(Row(label: gaugeName(gauge, strings), value: value, fill: gauge.usedFraction))
    }
    if let provider = report.providerPlan {
      if provider.rateLimited {
        plan.append(
          Row(
            label: provider.rateLimitedUntilMs.map {
              strings.hermesContextRateLimitedUntil(time: moment($0, locale: locale, now: now))
            } ?? strings.hermesContextRateLimited))
      }
      if let level = provider.usageLevel {
        plan.append(Row(label: strings.hermesContextUsageLevel(level: levelName(level, strings))))
      }
    }
    if let bars = report.usageBars {
      for (name, bar) in [(bars.planName, bars.plan), (strings.hermesContextTopUp, bars.topup)] {
        guard let bar else { continue }
        let value =
          if let remaining = bar.remaining, let total = bar.total {
            strings.hermesContextLeftOf(remaining: remaining, total: total)
          } else {
            bar.spent ?? ""
          }
        plan.append(Row(label: name ?? strings.hermesContextPlan, value: value, fill: bar.fill))
      }
      if let renews = bars.renews { plan.append(Row(label: strings.hermesContextRenews(date: renews))) }
    }
    plan += report.creditsLines.map { Row(label: $0) }
    if !plan.isEmpty { sections.append(Section(title: strings.hermesContextPlan, rows: plan)) }
    return sections
  }

  /// What Compact Now came to, and whether it went wrong.
  static func note(_ note: ChatContextModel.Note, _ strings: ConduitStrings) -> (lines: [String], failed: Bool) {
    let locale = Locale(identifier: strings.localization)
    switch note {
    case .wait: return ([strings.hermesContextCompactWait], true)
    case .failed: return ([strings.hermesContextCompactFailed], true)
    case .refused(let refusal): return ([refusal.words(strings)], true)
    case .result(let result):
      switch result.outcome {
      case .compacted:
        var lines = [strings.hermesContextCompacted]
        if let before = result.beforeTokens, let after = result.afterTokens {
          lines.append(
            strings.hermesContextCompactedTokens(
              before: before.formatted(.number.locale(locale)), after: after.formatted(.number.locale(locale))))
        }
        if let before = result.beforeMessages, let after = result.afterMessages {
          lines.append(strings.hermesContextCompactedMessages(before: before, after: after))
        }
        return (lines, false)
      case .unchanged: return ([strings.hermesContextCompactUnchanged], false)
      case .refused: return ([strings.hermesContextCompactRefused], false)
      case .pending: return ([strings.hermesContextCompactPending], false)
      case .aborted: return ([strings.hermesContextCompactAborted], true)
      case .busy: return ([strings.hermesContextCompactBusy], true)
      case .unknown: return ([strings.hermesContextCompactFailed], true)
      }
    }
  }

  private static func category(_ category: HermesContextCategoryDto, _ strings: ConduitStrings) -> String {
    switch category.id {
    case "system_prompt": strings.hermesContextSystemPrompt
    case "tool_definitions": strings.hermesContextToolDefinitions
    case "subagent_definitions": strings.hermesContextSubagentDefinitions
    case "conversation": strings.hermesContextConversation
    default: category.label.isEmpty ? category.id : category.label
    }
  }

  private static func gaugeName(_ gauge: HermesPlanGaugeDto, _ strings: ConduitStrings) -> String {
    switch gauge.id {
    case "day": strings.hermesContextGaugeDay
    case "week": strings.hermesContextGaugeWeek
    case "month": strings.hermesContextGaugeMonth
    case "top_tier": strings.hermesContextGaugeTopTier
    default: gauge.title ?? gauge.id
    }
  }

  private static func levelName(_ level: String, _ strings: ConduitStrings) -> String {
    switch level {
    case "free": strings.hermesContextLevelFree
    case "low": strings.hermesContextLevelLow
    case "medium": strings.hermesContextLevelMedium
    case "top_tier": strings.hermesContextLevelTopTier
    default: level
    }
  }

  /// A cost in US dollars, as the phone writes it.
  static func dollars(_ usd: Double) -> String {
    usd > 0 && usd < 0.01 ? "<$0.01" : String(format: "$%.2f", usd)
  }

  /// A moment as a short local time, with the date when it is not today.
  private static func moment(_ ms: Int, locale: Locale, now: Date) -> String {
    let date = Date(timeIntervalSince1970: Double(ms) / 1000)
    let time = Date.FormatStyle(locale: locale).hour().minute()
    return Calendar.current.isDate(date, inSameDayAs: now)
      ? date.formatted(time) : date.formatted(time.month(.abbreviated).day())
  }
}
