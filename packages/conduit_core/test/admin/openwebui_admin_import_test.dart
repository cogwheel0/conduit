import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/admin/openwebui_admin_import.dart';
import 'package:conduit_core/admin/openwebui_admin_import_file.dart';
import 'package:test/test.dart';

/// Invented people and passwords only; the passwords are distinct enough
/// to search for.
void main() {
  OpenWebUiImportParse users(String text) =>
      parseOpenWebUiImport(utf8.encode(text), OpenWebUiImportKind.users);

  String row(OpenWebUiImportRow r) =>
      '${r.line} ${r.name}|${r.email}|${r.role?.name}|'
      '${r.hasPassword ? 'set' : 'none'}|${r.problem?.name}';

  test('a users file is read as the web reads it, plus a BOM and quoted '
      'fields; each row says what is wrong with it, by its line', () {
    final parsed = users(
      '﻿Name,Email,Password,Role\r\n'
      'Nell Brightwater,nell@example.test,tide-lamp-0001,user\r\n'
      '\r\n'
      '"Quill, Ashdown",quill@example.test,tide-lamp-0002,ADMIN\n'
      '"Wren ""Kit"" Abernathy",wren@example.test,tide-lamp-0003,pending\n'
      'Too,Few,Columns\n'
      'Odile Marsh,odile@example.test,tide-lamp-0004,owner\n'
      'Pax Holloway,not-an-email,tide-lamp-0005,user\n'
      'Isolde Kettering,isolde@example.test,,user\n'
      ',nameless@example.test,tide-lamp-0006,user\n'
      'Nell Again,NELL@example.test,tide-lamp-0007,user\n'
      '  Caspian Thorne , caspian@example.test , tide-lamp-0009 , user  \n'
      // After a closing quote: only spaces, then a comma or the line's end.
      'Fern Ashby,fern@example.test,"tide-lamp-0010"extra,user\n'
      '"Gale" Marsh,gale@example.test,tide-lamp-0011,user\n'
      'Hale Dunmore,hale@example.test,"tide-lamp-0012"  ,"user"  \n'
      // A repeat is of a ready row: line 9 isn't one, so line 16 is ready.
      'Isolde Again,ISOLDE@example.test,tide-lamp-0013,user\n'
      'Isolde Third,isolde@example.test,tide-lamp-0014,user\n',
    );
    check(parsed.failure).isNull();
    check(parsed.rows.map(row).toList()).deepEquals([
      '2 Nell Brightwater|nell@example.test|user|set|null',
      '4 Quill, Ashdown|quill@example.test|admin|set|null',
      '5 Wren "Kit" Abernathy|wren@example.test|pending|set|null',
      '6 ||null|none|format',
      '7 Odile Marsh|odile@example.test|null|set|role',
      // Its email column isn't an email: neither that nor its name is kept.
      '8 ||user|set|email',
      '9 Isolde Kettering|isolde@example.test|user|none|noPassword',
      '10 |nameless@example.test|user|set|noName',
      '11 Nell Again|NELL@example.test|user|set|duplicateInFile',
      '12 Caspian Thorne|caspian@example.test|user|set|null',
      '13 ||null|none|format',
      '14 ||null|none|format',
      '15 Hale Dunmore|hale@example.test|user|set|null',
      '16 Isolde Again|ISOLDE@example.test|user|set|null',
      '17 Isolde Third|isolde@example.test|user|set|duplicateInFile',
    ]);
    // A row prints neither its password nor its email.
    for (final r in parsed.rows) {
      check(r.toString())
        ..not((it) => it.contains('tide-lamp'))
        ..not((it) => it.contains('@'));
    }
  });

  test('a row without the file\'s number of columns carries nothing of its '
      'columns, so a shifted password is never read as a name or an email', () {
    final parsed = users(
      'Name,Email,Password,Role\n'
      // Each column missing in turn, one too many, and one in quotes.
      'shift-nell@example.test,tide-lamp-0201,user\n'
      'Nell Brightwater,tide-lamp-0202,user\n'
      'Nell Brightwater,nell@example.test,user\n'
      'Nell Brightwater,nell@example.test,tide-lamp-0204\n'
      'Nell,Brightwater,nell@example.test,tide-lamp-0205,user\n'
      '"Nell, Brightwater",tide-lamp-0206,user\n'
      'Quill Ashdown,shift-nell@example.test,tide-lamp-0207,user\n'
      // The email and password swapped: the email column isn't an email.
      'Wren Abernathy,tide-lamp-0208,wren@example.test,user\n'
      // The same with no name: said as no name, and still not shown.
      ',tide-lamp-0209,odile@example.test,user\n'
      // The password first: the name column holds it, and the email
      // column a name.
      'tide-lamp-0210,Wren Abernathy,wren@example.test,user\n',
    );
    final shifted = parsed.rows
        .where((r) => r.problem == OpenWebUiImportProblem.format)
        .toList();
    check(shifted.map((r) => r.line).toList()).deepEquals([2, 3, 4, 5, 6, 7]);
    for (final r in shifted) {
      check(
        because: 'line ${r.line}',
        r.problem,
      ).equals(OpenWebUiImportProblem.format);
      check(
        because: 'line ${r.line}',
        '${r.name}|${r.email}|${r.password}',
      ).equals('||');
      check(because: 'line ${r.line}', r.role).isNull();
    }
    // Not counted for repeats either: the later row is ready.
    check(parsed.rows[6].problem).isNull();
    // A column that isn't an email is not shown as one, whatever else is
    // wrong with its row.
    check(parsed.rows[7].problem).equals(OpenWebUiImportProblem.email);
    check(parsed.rows[7].email).isEmpty();
    check(parsed.rows[8].problem).equals(OpenWebUiImportProblem.noName);
    check(parsed.rows[8].email).isEmpty();
    // Nor is the name of a row whose email column isn't one: its columns
    // are out of place, and any of them may be the password.
    for (final i in [7, 9]) {
      check(
        because: 'row $i',
        parsed.rows[i].problem,
      ).equals(OpenWebUiImportProblem.email);
      check(
        because: 'row $i',
        '${parsed.rows[i].name}|${parsed.rows[i].email}',
      ).equals('|');
    }
  });

  test('a quote left open at a line\'s end takes the lines after it into '
      'one row with a format problem, by its first line, so nothing inside '
      'it is read as a row', () {
    final parsed = users(
      'Name,Email,Password,Role\n'
      // An inner line that is a whole record by itself.
      '"Nell, the first,nell@example.test,tide-lamp-0301,user\n'
      'Quill Ashdown,quill@example.test,tide-lamp-0302,user\n'
      'still Nell",nell2@example.test,tide-lamp-0303,user\n'
      // Closed two lines later, then a good row.
      'Wren,"wren@\n'
      '\n'
      'example.test",tide-lamp-0304,user\n'
      'Odile Marsh,odile@example.test,tide-lamp-0305,user\n'
      // Left open to the file's end.
      '"Pax Holloway,pax@example.test,tide-lamp-0306,user\n'
      'Caspian Thorne,caspian@example.test,tide-lamp-0307,user\n',
    );
    check(parsed.failure).isNull();
    check(parsed.rows.map(row).toList()).deepEquals([
      '2 ||null|none|format',
      '5 ||null|none|format',
      '8 Odile Marsh|odile@example.test|user|set|null',
      '9 ||null|none|format',
    ]);
    // Rows after a record that runs on count once toward the limit, and a
    // file of nothing but one such record is not empty.
    final one = users('Name,Email,Password,Role\n"a\nb\nc\n');
    check(one.rows.map(row).toList()).deepEquals(['2 ||null|none|format']);
  });

  test('a members file takes a name and an email; the same rules for the '
      'email and repeats', () {
    final parsed = parseOpenWebUiImport(
      utf8.encode(
        'Name,Email\n'
        'Linden Marsh,linden@example.test\n'
        ',quill@example.test\n'
        'Pax,not-an-email\n'
        'Linden Again,LINDEN@example.test\n'
        'Three,columns@example.test,extra\n',
      ),
      OpenWebUiImportKind.members,
    );
    check(parsed.failure).isNull();
    check(parsed.rows.map(row).toList()).deepEquals([
      '2 Linden Marsh|linden@example.test|null|none|null',
      '3 |quill@example.test|null|none|null',
      '4 Pax||null|none|email',
      '5 Linden Again|LINDEN@example.test|null|none|duplicateInFile',
      '6 ||null|none|format',
    ]);
  });

  test('a file is refused whole, holding no row, when it is not text, has '
      'no rows, or is over a limit', () {
    final header = 'Name,Email,Password,Role\n';
    final one = 'Nell,nell@example.test,tide-lamp-0001,user\n';
    // The limit the app says (1 MB), stated here rather than read from the
    // constant under test.
    const mb = 1024 * 1024;
    final cases = <(String, List<int>, OpenWebUiImportFailure?)>[
      ('not UTF-8', [0x4e, 0xff, 0xfe, 0x0a], OpenWebUiImportFailure.unreadable),
      ('header only', utf8.encode(header), OpenWebUiImportFailure.empty),
      ('blank lines only', utf8.encode('$header\n\r\n  \n'),
          OpenWebUiImportFailure.empty),
      ('nothing at all', <int>[], OpenWebUiImportFailure.empty),
      ('1,000 rows', utf8.encode(header + one * 1000), null),
      (
        '1,001 rows',
        utf8.encode(header + one * 1001),
        OpenWebUiImportFailure.tooManyRows,
      ),
      (
        '1 MB',
        [
          ...utf8.encode(header + one),
          ...List.filled(mb - (header + one).length, 0x0a),
        ],
        null,
      ),
      (
        'over 1 MB',
        [
          ...utf8.encode(header + one),
          ...List.filled(mb - (header + one).length + 1, 0x0a),
        ],
        OpenWebUiImportFailure.tooLarge,
      ),
    ];
    for (final (label, bytes, failure) in cases) {
      final parsed = parseOpenWebUiImport(bytes, OpenWebUiImportKind.users);
      check(because: label, parsed.failure).equals(failure);
      if (failure != null) check(because: label, parsed.rows).isEmpty();
    }
    check(
      because: 'every row of 1,000',
      parseOpenWebUiImport(
        utf8.encode(header + one * 1000),
        OpenWebUiImportKind.users,
      ).rows,
    ).length.equals(1000);
  });

  test('the first row must name the kind\'s columns, in order; any other '
      'header refuses the whole file, holding no row', () {
    const users = OpenWebUiImportKind.users;
    const members = OpenWebUiImportKind.members;
    const row4 = 'Nell,nell@example.test,tide-lamp-0401,user\n';
    const row2 = 'Nell,nell@example.test\n';
    final cases = <(String, OpenWebUiImportKind, String, bool)>[
      ('the web\'s template', users, 'Name,Email,Password,Role\n$row4', true),
      (
        'other case, spaces, quotes',
        users,
        ' name , "EMAIL", password ,ROLE \r\n$row4',
        true,
      ),
      ('a BOM', users, '\uFEFFName,Email,Password,Role\n$row4', true),
      ('members', members, 'Name,Email\n$row2', true),
      (
        'Password before Email',
        users,
        'Name,Password,Email,Role\n$row4',
        false,
      ),
      ('three names', users, 'Name,Email,Password\n$row4', false),
      ('a members header on a users import', users, 'Name,Email\n$row4', false),
      (
        'a users header on a members import',
        members,
        'Name,Email,Password,Role\n$row2',
        false,
      ),
      ('no header at all', users, row4 + row4, false),
    ];
    for (final (label, kind, text, ok) in cases) {
      final parsed = parseOpenWebUiImport(utf8.encode(text), kind);
      check(
        because: label,
        parsed.failure,
      ).equals(ok ? null : OpenWebUiImportFailure.header);
      check(because: label, parsed.rows).length.equals(ok ? 1 : 0);
    }
  });

  test('a file is read from one open and refused once it holds more than '
      '1 MB, whatever size it had when its size was read', () async {
    const mb = 1024 * 1024;
    final dir = await Directory.systemTemp.createTemp('import-read');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/people.csv');
    await file.writeAsBytes(List.filled(mb, 0x0a));
    check(await readOpenWebUiImportFile(file))
        .isNotNull()
        .has((b) => b.length, 'length')
        .equals(mb);
    // Grown past the limit after its size was read (here, before the open).
    await file.writeAsBytes(List.filled(3 * mb, 0x0a));
    check(await readOpenWebUiImportFile(file)).isNull();
  });
}
