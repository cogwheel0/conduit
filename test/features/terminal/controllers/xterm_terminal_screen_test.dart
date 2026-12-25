import 'package:checks/checks.dart';
import 'package:conduit/features/terminal/controllers/xterm_terminal_screen.dart';
import 'package:conduit_core/features/terminal/services/terminal_shell.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a resize reports the new grid size to the session', () {
    final screen = XtermTerminalScreen();
    final reported = <(int, int)>[];
    final seenDuringCallback = <(int, int)>[];
    screen.onResize = (columns, rows) {
      reported.add((columns, rows));
      seenDuringCallback.add((screen.columns, screen.rows));
    };

    screen.terminal.resize(50, 20);

    check(reported).deepEquals([(50, 20)]);
    // xterm updates its view size only after the callback: reading the
    // screen there gave the previous size, which the session used to send.
    check(seenDuringCallback).deepEquals([(80, 24)]);
    check((screen.columns, screen.rows)).equals((50, 20));
  });

  test('a cleared screen shows nothing of before at any later size', () {
    final screen = XtermTerminalScreen();
    final terminal = screen.terminal;
    for (final sizes in [
      [45, 22, 44],
      [45, 26, 45],
      [30, 60, 20, 50],
    ]) {
      terminal.resize(sizes.first, 10);
      screen.write('${'A' * 70}\r\n${'A' * 38}\r\nA');
      terminal.resize(sizes[1], 10);
      screen
        ..write(TerminalShell.resetScreen)
        ..clear()
        ..write(r'b$ ');
      for (final columns in sizes.skip(2)) {
        terminal.resize(columns, 10);
        final lines = terminal.buffer.lines;
        final shown = [
          for (var y = 0; y < lines.length; y++) lines[y].getText(0, columns),
        ].join();
        check(because: '$sizes', shown.trim()).equals(r'b$');
      }
    }
  });

  /// What the emulator shows, history included, lines that wrapped joined.
  String shown(XtermTerminalScreen screen) {
    final lines = screen.terminal.buffer.lines;
    final text = StringBuffer();
    for (var y = 0; y < lines.length; y++) {
      if (y > 0 && !lines[y].isWrapped) text.write('\n');
      text.write(lines[y].getText(0, screen.columns));
    }
    return text.toString().trimRight();
  }

  for (final (what, clear, left) in [
    // Its first line had scrolled out, and stays in the history.
    ('the screen', '\x1b[2J\x1b[H', '${'A' * 45}\nb'),
    ('the screen and the history', '\x1b[H\x1b[2J\x1b[3J', 'b'),
  ]) {
    test('$what cleared at one width stays so at another', () {
      final screen = XtermTerminalScreen();
      screen.terminal.resize(45, 10);
      screen.write('${'A' * 45}\r\n${'A' * 45}\r\nA');
      screen.terminal.resize(34, 10);
      screen.write('${clear}b');
      screen.terminal.resize(42, 10);
      check(shown(screen)).equals(left);
    });
  }

  test('output longer than the history keeps its end at another width', () {
    final screen = XtermTerminalScreen(maxLines: 60);
    screen.terminal.resize(40, 10);
    screen.write([for (var i = 0; i < 90; i++) 'line $i'].join('\r\n'));
    screen.terminal.resize(30, 10);
    check(shown(screen)).endsWith('line 87\nline 88\nline 89');
  });
}
