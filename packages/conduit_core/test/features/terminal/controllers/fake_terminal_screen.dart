import 'package:conduit_core/features/terminal/controllers/terminal_screen.dart';

/// Records what the session writes; a stand-in for the xterm adapters.
final class FakeTerminalScreen implements TerminalScreen {
  final StringBuffer written = StringBuffer();
  int clears = 0;

  /// What it sends back while it reads a question.
  Map<String, String> answers = const {};
  void Function(String data)? output;
  void Function(int columns, int rows)? resized;

  @override
  int columns = 80;

  @override
  int rows = 24;

  @override
  void write(String data) {
    written.write(data);
    for (final MapEntry(key: question, value: answer) in answers.entries) {
      if (data.contains(question)) output?.call(answer);
    }
  }

  @override
  void clear() {
    clears++;
    written.clear();
  }

  @override
  set onOutput(void Function(String data)? handler) => output = handler;

  @override
  set onResize(void Function(int columns, int rows)? handler) =>
      resized = handler;
}
