import ConduitProtocol
import ConduitStrings
import Foundation

/// The lines of an answer's usage, in the order Flutter's popover lists
/// them (`UsageStatsModal._usageStats`): how full the context window was,
/// then generation, the prompt, reasoning, the total, and the times. The
/// figures are the core's (`ChatUsageDto`); this only words them.
public enum UsageRows {
  public struct Row: Equatable, Sendable {
    public var label: String
    public var value: String
    public var detail: String?
  }

  public static func rows(_ usage: ChatUsageDto, strings: ConduitStrings) -> [Row] {
    let locale = Locale(identifier: strings.localization)
    var rows: [Row] = []
    func add(_ label: String, _ value: String, detail: String? = nil) {
      rows.append(Row(label: label, value: value, detail: detail))
    }
    if let tokens = usage.contextTokens, let length = usage.contextLength, length > 0 {
      let fill = Double(tokens) / Double(length)
      add(
        strings.usageContextWindow,
        strings.usageContextWindowValue(
          percent: fill.formatted(.percent.precision(.fractionLength(0)).locale(locale)),
          used: compact(tokens, locale: locale),
          // Whole 1,024-token blocks that are not a round thousand are named
          // by their number, as models advertise them: 131,072 is 128K.
          total: compact(length % 1000 != 0 && length % 1024 == 0 ? length / 1024 * 1000 : length, locale: locale)))
    }
    if let rate = usage.generationPerSecond {
      add(
        strings.usageTokenGeneration, strings.usageTokensPerSecond(speed: String(format: "%.1f", rate)),
        detail: usage.generationTokens.map { strings.usageTokenCount(count: $0) })
    } else if let tokens = usage.generationTokens {
      add(strings.usageTokenGeneration, strings.usageTokenCount(count: tokens))
    }
    if let rate = usage.promptPerSecond {
      add(
        strings.usagePromptEval, strings.usageTokensPerSecond(speed: String(format: "%.1f", rate)),
        detail: usage.promptTokens.map { strings.usageTokenCount(count: $0) })
    } else if let tokens = usage.promptTokens {
      add(strings.usagePromptEval, strings.usageTokenCount(count: tokens))
    }
    if let tokens = usage.reasoningTokens { add(strings.usageReasoningTokens, strings.usageTokenCount(count: tokens)) }
    if let tokens = usage.totalTokens { add(strings.usageTotalTokens, strings.usageTokenCount(count: tokens)) }
    if let seconds = usage.totalSeconds {
      add(strings.usageTotalDuration, strings.usageSecondsFormat(seconds: String(format: "%.2f", seconds)))
    }
    if let seconds = usage.queueSeconds {
      add(strings.usageQueueTime, strings.usageSecondsFormat(seconds: String(format: "%.3f", seconds)))
    }
    if let seconds = usage.loadSeconds {
      add(strings.usageLoadDuration, strings.usageSecondsFormat(seconds: String(format: "%.2f", seconds)))
    }
    return rows
  }

  /// A count in the locale's short form, to one decimal: 79K, 128K.
  static func compact(_ count: Int, locale: Locale) -> String {
    count.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)).locale(locale))
  }
}
