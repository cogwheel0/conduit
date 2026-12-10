// A local log of what wasted an agent's time, so the paper-cuts that recur
// stand out. The tool writes one local file and makes no network call.
//
//   dart run tool/friction.dart note "ios build: <what went wrong>"
//   dart run tool/friction.dart [summary] [--days N]
//
// See [usage] for what a note may hold.
import 'dart:convert';
import 'dart:io';

const String usage = '''
Usage:
  dart run tool/friction.dart note "<one sentence>"
  dart run tool/friction.dart [summary] [--days N]   (default: 14 days)

A note records a tool, build step, simulator quirk or doc that cost you time.
Lead with a topic and a colon, as in "ios build: ...", so repeats group.

A note holds what went wrong with a tool, in your own words, with a short
error line at most. Never chat content, prompts, server addresses, tokens,
file contents or screenshots.

Each note is one JSON line with the UTC time, the sentence, and the repo's
HEAD commit and branch, in one file per machine shared by every worktree:
\$XDG_DATA_HOME/conduit/friction.jsonl (default ~/.local/share/...), or
%LOCALAPPDATA%\\conduit\\friction.jsonl on Windows. The tool records no command
output, arguments or paths under your home, and makes no network call.''';

const int maxNoteLength = 300;

/// The machine's friction log, or null when the environment names no home.
File? frictionFile(Map<String, String> env, {required bool windows}) {
  String? set(String key) => env[key]?.isNotEmpty ?? false ? env[key] : null;
  if (windows) {
    final profile = set('USERPROFILE');
    final base =
        set('LOCALAPPDATA') ??
        (profile == null ? null : '$profile\\AppData\\Local');
    return base == null ? null : File('$base\\conduit\\friction.jsonl');
  }
  final home = set('HOME');
  final base =
      set('XDG_DATA_HOME') ?? (home == null ? null : '$home/.local/share');
  return base == null ? null : File('$base/conduit/friction.jsonl');
}

/// The note as one line of JSON, or throws [FormatException] when it is empty
/// or too long. Each of [homes] becomes `~`, with either slash and, for a Windows home,
/// any letter case; then whitespace collapses to single spaces.
String noteLine({
  required String note,
  required DateTime now,
  required String commit,
  required String branch,
  Iterable<String?> homes = const [],
}) {
  var text = note;
  for (final home in homes) {
    if (home == null || home.length <= 1) continue;
    final pattern = home
        .split(RegExp(r'[\\/]'))
        .map(RegExp.escape)
        .join(r'[\\/]');
    text = text.replaceAll(
      RegExp(pattern, caseSensitive: !RegExp(r'^[A-Za-z]:|\\').hasMatch(home)),
      '~',
    );
  }
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (text.isEmpty) throw const FormatException('The note is empty.');
  if (text.length > maxNoteLength) {
    throw const FormatException(
      'Keep a note to one sentence ($maxNoteLength characters at most).',
    );
  }
  return jsonEncode({
    'time': now.toUtc().toIso8601String(),
    'note': text,
    'commit': commit,
    'branch': branch,
  });
}

/// Appends [line] under an exclusive lock: Dart's append mode seeks to the end
/// rather than opening with O_APPEND, so two writers could otherwise overlap.
void appendLine(File file, String line) {
  file.parent.createSync(recursive: true);
  final raf = file.openSync(mode: FileMode.append);
  try {
    raf.lockSync(FileLock.blockingExclusive);
    final length = raf.lengthSync();
    // A write cut short leaves a line open; close it so this note stands alone.
    var open = false;
    if (length > 0) {
      raf.setPositionSync(length - 1);
      open = raf.readByteSync() != 0x0a;
    }
    raf.setPositionSync(length);
    raf.writeStringSync('${open ? '\n' : ''}$line\n');
    raf.flushSync();
  } finally {
    raf.closeSync();
  }
}

typedef Note = ({DateTime time, String note, String commit, String branch});

/// The notes in [file]; lines it cannot read are skipped. The shared lock
/// waits out an append, which on Windows would otherwise refuse the read.
List<Note> readNotes(File file) {
  if (!file.existsSync()) return const [];
  final raf = file.openSync();
  final List<int> bytes;
  try {
    raf.lockSync(FileLock.blockingShared);
    bytes = raf.readSync(raf.lengthSync());
  } finally {
    raf.closeSync();
  }
  final notes = <Note>[];
  final text = utf8.decode(bytes, allowMalformed: true);
  for (final line in const LineSplitter().convert(text)) {
    try {
      final json = jsonDecode(line) as Map<String, dynamic>;
      notes.add((
        time: DateTime.parse(json['time'] as String),
        note: json['note'] as String,
        commit: json['commit'] as String? ?? '',
        branch: json['branch'] as String? ?? '',
      ));
    } on Object {
      continue;
    }
  }
  return notes;
}

/// The words before a note's first colon, lower-cased, or '' when it has none.
String topicOf(String note) {
  final colon = note.indexOf(':');
  if (colon <= 0) return '';
  return note.substring(0, colon).trim().toLowerCase();
}

/// The notes of the last [days] days, grouped by topic: the topic seen most
/// often first, and the newest note first within a group.
String summarize(List<Note> notes, {required DateTime now, int days = 14}) {
  final since = now.toUtc().subtract(Duration(days: days));
  final recent = notes.where((n) => !n.time.isBefore(since)).toList()
    ..sort((a, b) => b.time.compareTo(a.time));
  final span = days == 1 ? 'day' : '$days days';
  if (recent.isEmpty) return 'No friction notes in the last $span.';

  final groups = <String, List<Note>>{};
  for (final n in recent) {
    (groups[topicOf(n.note)] ??= []).add(n);
  }
  final ordered = groups.entries.toList()
    ..sort((a, b) {
      final byCount = b.value.length.compareTo(a.value.length);
      return byCount != 0
          ? byCount
          : b.value.first.time.compareTo(a.value.first.time);
    });

  final out = StringBuffer(
    '${_count(recent.length, 'note')} in the last $span, '
    '${_count(groups.length, 'topic')}.\n',
  );
  for (final MapEntry(key: topic, value: group) in ordered) {
    out.writeln('\n${topic.isEmpty ? '(no topic)' : topic} (${group.length})');
    for (final n in group) {
      final when = n.time
          .toIso8601String()
          .substring(0, 16)
          .replaceFirst('T', ' ');
      final commit = n.commit.length > 10
          ? n.commit.substring(0, 10)
          : n.commit;
      out.writeln('  $when  ${n.note}  [${n.branch} $commit]');
    }
  }
  return out.toString().trimRight();
}

String _git(List<String> args) {
  try {
    final result = Process.runSync('git', args);
    return result.exitCode == 0 ? (result.stdout as String).trim() : '';
  } on ProcessException {
    return '';
  }
}

void main(List<String> args) {
  if (args case ['help' || '-h' || '--help']) {
    stdout.writeln(usage);
    return;
  }
  final file = frictionFile(Platform.environment, windows: Platform.isWindows);
  if (file == null) {
    stderr.writeln(
      'Set HOME (USERPROFILE on Windows) so the log has a place to live.',
    );
    exitCode = 78;
    return;
  }
  final command = args.isEmpty || args.first == '--days'
      ? 'summary'
      : args.first;

  switch (command) {
    case 'note':
      if (args.length != 2) {
        stderr.writeln('Give the note as one quoted argument.\n\n$usage');
        exitCode = 64;
        return;
      }
      final String line;
      try {
        line = noteLine(
          note: args[1],
          now: DateTime.now(),
          commit: _git(['rev-parse', 'HEAD']),
          branch: _git(['branch', '--show-current']),
          homes: [
            Platform.environment['HOME'],
            Platform.environment['USERPROFILE'],
          ],
        );
      } on FormatException catch (e) {
        stderr.writeln(e.message);
        exitCode = 64;
        return;
      }
      appendLine(file, line);
      stdout.writeln('Noted in ${file.path}.');
    case 'summary':
      final rest = args.isNotEmpty && args.first == 'summary'
          ? args.sublist(1)
          : args;
      var days = 14;
      if (rest.isNotEmpty) {
        final parsed = rest.length == 2 && rest[0] == '--days'
            ? int.tryParse(rest[1])
            : null;
        if (parsed == null || parsed <= 0) {
          stderr.writeln(usage);
          exitCode = 64;
          return;
        }
        days = parsed;
      }
      stdout.writeln(
        summarize(readNotes(file), now: DateTime.now(), days: days),
      );
    case 'help' || '-h' || '--help':
      stdout.writeln(usage);
    default:
      stderr.writeln(usage);
      exitCode = 64;
  }
}

String _count(int n, String noun) => '$n $noun${n == 1 ? '' : 's'}';
