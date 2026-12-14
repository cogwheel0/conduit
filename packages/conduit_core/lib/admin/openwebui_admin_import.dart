import 'dart:convert';

import 'openwebui_admin_users.dart';

/// What an import file adds: people to the server (Name, Email, Password,
/// Role, as the web's Add User › CSV Import), or existing people to a group
/// (Name, Email, as the web's group Users › Import).
enum OpenWebUiImportKind { users, members }

/// What is wrong with one row; such a row is never sent.
enum OpenWebUiImportProblem {
  /// Not the kind's number of columns, a quote left open, anything but
  /// spaces after a closing quote, or a quoted field running over a line
  /// break (taking the lines after it with it). Such a row keeps nothing of
  /// its columns.
  format,

  /// Not admin, user or pending.
  role,

  /// Not an address the server would read as one.
  email,

  /// The password is blank (the server would take it; Add User doesn't).
  noPassword,

  /// The name is blank.
  noName,

  /// The email is already on an earlier row (case-insensitive).
  duplicateInFile,
}

/// Why a whole file is refused, holding no row.
enum OpenWebUiImportFailure {
  /// Not UTF-8 text.
  unreadable,

  /// No row after the header.
  empty,

  /// Over [openWebUiImportMaxBytes].
  tooLarge,

  /// More rows than [openWebUiImportMaxRows].
  tooManyRows,

  /// The first row isn't the kind's header ([openWebUiImportHeader]), so
  /// no column can be trusted to be what its place says.
  header,
}

/// The header an import file must start with, in this order (compared
/// without case, trimmed; a field may be quoted, and a BOM is ignored).
/// The web ignores the header; here a file whose columns are named in
/// another order is refused rather than read by position.
List<String> openWebUiImportHeader(OpenWebUiImportKind kind) => switch (kind) {
  OpenWebUiImportKind.users => const ['Name', 'Email', 'Password', 'Role'],
  OpenWebUiImportKind.members => const ['Name', 'Email'],
};

const openWebUiImportMaxRows = 1000;
const openWebUiImportMaxBytes = 1024 * 1024;

/// One row of an import file, by its line. Holds the password (users
/// only), so it prints neither that nor the email.
final class OpenWebUiImportRow {
  const OpenWebUiImportRow({
    required this.line,
    required this.name,
    required this.email,
    this.role,
    this.password = '',
    this.problem,
  });

  /// The row's line in the file, from 1 (the header).
  final int line;
  final String name;
  final String email;
  final OpenWebUiUserRole? role;
  final String password;
  final OpenWebUiImportProblem? problem;

  bool get hasPassword => password.isNotEmpty;
  bool get ready => problem == null;

  @override
  String toString() => 'OpenWebUiImportRow(line $line, <redacted>)';
}

/// A file read: its rows, or why none are taken.
final class OpenWebUiImportParse {
  const OpenWebUiImportParse.rows(this.rows) : failure = null;
  const OpenWebUiImportParse.failed(this.failure) : rows = const [];

  final List<OpenWebUiImportRow> rows;
  final OpenWebUiImportFailure? failure;
}

/// Reads an import file as the web does: the first line is the header, a
/// blank line is skipped, `\r\n` or `\n` ends a line, and each column is
/// trimmed. Also: a field may be in double quotes (`""` inside is a
/// quote), so a name may hold a comma; the header must name the kind's
/// columns ([openWebUiImportHeader]). A field with a line break in it isn't
/// supported (the web splits on lines too): a quote still open at a line's
/// end takes the lines after it, up to its closing quote or the file's end,
/// into one row with a format problem, by its first line, so no line
/// inside it is read as a row of its own. The bytes are only read here;
/// nothing of them is kept but the rows.
OpenWebUiImportParse parseOpenWebUiImport(
  List<int> bytes,
  OpenWebUiImportKind kind,
) {
  if (bytes.length > openWebUiImportMaxBytes) {
    return const OpenWebUiImportParse.failed(OpenWebUiImportFailure.tooLarge);
  }
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    return const OpenWebUiImportParse.failed(
      OpenWebUiImportFailure.unreadable,
    );
  }
  final lines = [
    for (final l in text.split('\n'))
      l.endsWith('\r') ? l.substring(0, l.length - 1) : l,
  ];
  if (lines.every((l) => l.trim().isEmpty || l.trim() == '\uFEFF')) {
    return const OpenWebUiImportParse.failed(OpenWebUiImportFailure.empty);
  }
  final header = _fields(lines.first.replaceFirst('\uFEFF', ''));
  final wanted = openWebUiImportHeader(kind);
  if (header == null ||
      header.length != wanted.length ||
      [
        for (var i = 0; i < wanted.length; i++)
          header[i].toLowerCase() == wanted[i].toLowerCase(),
      ].contains(false)) {
    return const OpenWebUiImportParse.failed(OpenWebUiImportFailure.header);
  }
  // Each record by its first line; a record whose quote is still open at a
  // line's end runs on (null text: it has a line break in a field).
  final taken = <(int, String?)>[];
  for (var i = 1; i < lines.length; i++) {
    if (lines[i].trim().isEmpty) continue;
    final first = i;
    var open = _quoteOpen(lines[i], false);
    while (open && i + 1 < lines.length) {
      i++;
      open = _quoteOpen(lines[i], true);
    }
    taken.add((first + 1, i == first ? lines[first] : null));
  }
  if (taken.isEmpty) {
    return const OpenWebUiImportParse.failed(OpenWebUiImportFailure.empty);
  }
  if (taken.length > openWebUiImportMaxRows) {
    return const OpenWebUiImportParse.failed(
      OpenWebUiImportFailure.tooManyRows,
    );
  }
  final columns = kind == OpenWebUiImportKind.users ? 4 : 2;
  final seen = <String>{};
  final rows = <OpenWebUiImportRow>[];
  for (final (line, text) in taken) {
    final fields = text == null ? null : _fields(text);
    // Without the file's exact columns, no column can be told from another
    // (a password may sit where the email should): nothing of it is kept.
    if (fields == null || fields.length != columns) {
      rows.add(
        OpenWebUiImportRow(
          line: line,
          name: '',
          email: '',
          problem: OpenWebUiImportProblem.format,
        ),
      );
      continue;
    }
    final name = fields[0];
    final email = fields[1];
    final role = kind == OpenWebUiImportKind.users
        ? OpenWebUiUserRole.parse(fields[3].toLowerCase())
        : null;
    final password = kind == OpenWebUiImportKind.users ? fields[2] : '';
    final problem = switch (()) {
      _ when kind == OpenWebUiImportKind.users && name.isEmpty =>
        OpenWebUiImportProblem.noName,
      _ when !openWebUiEmailFormatValid(email) => OpenWebUiImportProblem.email,
      _ when kind == OpenWebUiImportKind.users && role == null =>
        OpenWebUiImportProblem.role,
      _ when kind == OpenWebUiImportKind.users && password.isEmpty =>
        OpenWebUiImportProblem.noPassword,
      _ when seen.contains(email.toLowerCase()) =>
        OpenWebUiImportProblem.duplicateInFile,
      _ => null,
    };
    // A repeat is of a row that will be sent.
    if (problem == null) seen.add(email.toLowerCase());
    // An email column that isn't an email may be anything (a password,
    // when the columns are swapped): not kept, whatever the row's problem.
    // In a users file its columns are then out of place, and the name
    // column may hold the password as well: not kept either.
    final emailRead = openWebUiEmailFormatValid(email);
    rows.add(
      OpenWebUiImportRow(
        line: line,
        name: emailRead || kind == OpenWebUiImportKind.members ? name : '',
        email: emailRead ? email : '',
        role: role,
        password: password,
        problem: problem,
      ),
    );
  }
  return OpenWebUiImportParse.rows(List.unmodifiable(rows));
}

/// Whether a quote is still open at the end of [line], read as [_fields]
/// reads quotes, starting [quoted] when the line before ended inside one.
bool _quoteOpen(String line, bool quoted) {
  // A quote opens only at a field's start, before anything but spaces.
  var canOpen = !quoted;
  for (var i = 0; i < line.length; i++) {
    final c = line[i];
    if (quoted) {
      if (c == '"') {
        if (i + 1 < line.length && line[i + 1] == '"') {
          i++;
          continue;
        }
        quoted = false;
        canOpen = false;
      }
    } else if (c == ',') {
      canOpen = true;
    } else if (c == '"' && canOpen) {
      quoted = true;
    } else if (c.trim().isNotEmpty) {
      canOpen = false;
    }
  }
  return quoted;
}

/// A line's fields, each trimmed; null for a quote left open, or for
/// anything but spaces between a closing quote and the next comma.
List<String>? _fields(String line) {
  final fields = <String>[];
  final field = StringBuffer();
  var quoted = false;
  var closed = false;
  var i = 0;
  while (i < line.length) {
    final c = line[i];
    if (quoted) {
      if (c == '"') {
        if (i + 1 < line.length && line[i + 1] == '"') {
          field.write('"');
          i += 2;
          continue;
        }
        quoted = false;
        closed = true;
      } else {
        field.write(c);
      }
    } else if (c == ',') {
      fields.add(field.toString().trim());
      field.clear();
      closed = false;
    } else if (closed) {
      if (c.trim().isNotEmpty) return null;
    } else if (c == '"' && field.toString().trim().isEmpty) {
      field.clear();
      quoted = true;
    } else {
      field.write(c);
    }
    i++;
  }
  if (quoted) return null;
  fields.add(field.toString().trim());
  return fields;
}
