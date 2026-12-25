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
}
