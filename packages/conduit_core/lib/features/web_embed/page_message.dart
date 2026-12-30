/// A message a page in an answer (a chart, an HTML page a tool returned) asks to
/// send for the person.
///
/// A model or a tool wrote the page, so nothing goes out on its word. The person
/// sees the whole text and sends it, or not: once not, that page asks no more. A
/// question that went without their answer, with its chat or a sign-out, is no no.
/// It goes out alone, with nothing from the message box.
library;

import 'package:riverpod/riverpod.dart';

/// The longest text a page may ask to send, in UTF-16 units.
const int kPageMessageMaxChars = 16000;

/// The app's own [PageMessages], for as long as it runs.
final pageMessagesProvider = Provider<PageMessages>((ref) => PageMessages());

/// What a page wants to send: the text the person is shown, and, if they send
/// it, what goes out.
final class PageMessageQuestion {
  PageMessageQuestion._(this.text, this._page, this._chat);

  final String text;
  final Object _page;
  final String _chat;
}

/// The one rule for such messages, whichever page asks. Every UI has it, and
/// runs its cases (`test/fixtures/web_embed/page_messages.json`).
final class PageMessages {
  final Set<Object> _declined = {};
  PageMessageQuestion? _open;

  /// The question to put to the person about [text], which [page] asks to send
  /// into [chat], the one open now (null for none). [canSend]: a follow-up could
  /// be sent there. Null where they are not to be asked: then it is not sent.
  /// [page] names the page by its place and what it holds: another version of an
  /// answer can have another in the same place.
  PageMessageQuestion? ask({
    required Object page,
    required String? text,
    required String? chat,
    required bool canSend,
  }) {
    final words = text?.trim() ?? '';
    if (words.isEmpty ||
        text!.length > kPageMessageMaxChars ||
        chat == null ||
        !canSend ||
        _open != null ||
        _declined.contains(page)) {
      return null;
    }
    return _open = PageMessageQuestion._(words, page, chat);
  }

  /// What to send now that [question] was answered, or null for nothing.
  /// [send]: the person chose to send it, and didn't just close the question.
  /// [chat] and [canSend] as they are now.
  String? answered(
    PageMessageQuestion question, {
    required bool send,
    required String? chat,
    required bool canSend,
  }) {
    if (!identical(_open, question)) return null;
    _open = null;
    if (!send) {
      _declined.add(question._page);
      return null;
    }
    return canSend && chat == question._chat ? question.text : null;
  }

  /// [question] went and nobody answered it: another may be asked, and its page
  /// may ask again.
  void gone(PageMessageQuestion question) {
    if (identical(_open, question)) _open = null;
  }

  /// Takes [page]'s [text] through the question ([confirm]) to [sender], which
  /// is null where no follow-up could be sent. Whether the chat took it.
  ///
  /// [confirm] gives null where the question went and nobody answered it. It may
  /// never come back then, so the question ends with [pageGone] too.
  Future<bool> request({
    required Object page,
    required String? text,
    required String? Function() chat,
    required Future<bool> Function(String text)? Function() sender,
    required Future<bool?> Function(String text) confirm,
    required Future<void> pageGone,
  }) async {
    final question = ask(
      page: page,
      text: text,
      chat: chat(),
      canSend: sender() != null,
    );
    if (question == null) return false;
    final bool? send;
    try {
      send = await Future.any([
        confirm(question.text),
        pageGone.then((_) => null),
      ]);
    } catch (_) {
      // Nobody was asked, so nobody said no.
      gone(question);
      rethrow;
    }
    if (send == null) {
      gone(question);
      return false;
    }
    final deliver = sender();
    final words = answered(
      question,
      send: send,
      chat: chat(),
      canSend: deliver != null,
    );
    return words != null && await deliver!(words);
  }
}
