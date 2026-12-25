import 'package:conduit_core/features/terminal/controllers/terminal_screen.dart';
import 'package:xterm/xterm.dart';

/// The core's [TerminalScreen] over xterm: the [terminal] buffer the session
/// writes into, and the [controller] (selection) `TerminalView` renders with.
final class XtermTerminalScreen implements TerminalScreen {
  XtermTerminalScreen({int maxLines = 5000})
    : terminal = _Terminal(maxLines: maxLines);

  final Terminal terminal;
  final TerminalController controller = TerminalController();

  @override
  int get columns => terminal.viewWidth;

  @override
  int get rows => terminal.viewHeight;

  @override
  void write(String data) => terminal.write(data);

  @override
  void clear() {
    terminal.buffer.clear();
    terminal.buffer.setCursor(0, 0);
  }

  @override
  set onOutput(void Function(String data)? handler) =>
      terminal.onOutput = handler;

  @override
  set onResize(void Function(int columns, int rows)? handler) =>
      terminal.onResize = handler == null
      ? null
      : (width, height, pixelWidth, pixelHeight) => handler(width, height);
}

/// How many numbers a cell takes in a line's data.
const int _cellSize = 4;

/// xterm 4.0.0's terminal, without what its change of width gets wrong.
final class _Terminal extends Terminal {
  _Terminal({super.maxLines});

  @override
  void resize(
    int newWidth,
    int newHeight, [
    int? pixelWidth,
    int? pixelHeight,
  ]) {
    if (newWidth == viewWidth) {
      return super.resize(newWidth, newHeight, pixelWidth, pixelHeight);
    }
    final buffers = [mainBuffer.lines, altBuffer.lines];
    // It puts the new lines where the first one was, and then starts at the
    // buffer's own start: once lines were dropped at the top, that shows
    // those again and loses as many at the end.
    for (final lines in buffers) {
      final kept = lines.toList();
      lines
        ..clear()
        ..pushAll(kept);
    }
    super.resize(newWidth, newHeight, pixelWidth, pixelHeight);
    // A narrower line keeps the cells it lost, which nothing clears any more
    // and a wider one shows again.
    for (final lines in buffers) {
      lines.forEach((line) {
        line.data.fillRange(line.length * _cellSize, line.data.length, 0);
      });
    }
  }
}
