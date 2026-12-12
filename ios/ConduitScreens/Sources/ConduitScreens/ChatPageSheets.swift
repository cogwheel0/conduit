#if os(iOS)
  import UIKit

  /// Chat Settings, Context & Usage, Merge Responses and Compare Models'
  /// setup while one is up, so
  /// the page dresses them as its look changes.
  @MainActor
  final class ChatPageSheets {
    weak var settings: ChatSettingsSheet?
    weak var context: ChatContextSheet?
    weak var merge: ChatMergeSheet?
    weak var compare: ChatCompareSetupSheet?

    var shown: [UINavigationController] { [settings, context, merge, compare].compactMap { $0 } }
  }

  /// The page's own Chat Settings and Context & Usage sheets, opened from
  /// More for the chat it showed as More opened. Each closes when the page's
  /// chat or account changes (`chatOpened`, and the model's own account
  /// watch), and its answers act only for the chat it opened for.
  extension ChatPageContentController {
    func presentChatSettings(_ chatId: String?, conversation: Int) {
      guard let client, let model, model.chatId == chatId, model.conversation == conversation else { return }
      let settings = ChatSettingsModel(client: client) { [weak self] in
        (self?.model?.chatId, self?.model?.conversation ?? -1)
      }
      let sheet = ChatSettingsSheet(model: settings, strings: strings)
      sheets.settings = sheet
      presentSheet(sheet)
    }

    func presentContext(_ chatId: String, conversation: Int) {
      guard let client, let model, model.chatId == chatId, model.conversation == conversation else { return }
      let context = ChatContextModel(
        client: client, chatId: chatId,
        current: { [weak self] in (self?.model?.chatId, self?.model?.conversation ?? -1) },
        answering: { [weak self] in self?.answering ?? false })
      let sheet = ChatContextSheet(model: context, strings: strings)
      sheets.context = sheet
      presentSheet(sheet)
    }

    private func presentSheet(_ sheet: UINavigationController) {
      composer.endEditing()
      dress(sheet)
      chatOpened.add(sheet)
      presentOnTop(sheet)
    }
  }
#endif
