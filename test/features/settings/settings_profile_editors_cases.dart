part of 'settings_account_pages_test.dart';

void _profileEditors() {
  group('Profile editors', () {
    /// A Profile page whose [row], tapped as Name, opens its editor.
    Future<_Rig> open(
      WidgetTester tester, {
      AccountMetadata? fresh,
      AccountMetadata? cached,
      String row = 'profile-name',
    }) async {
      final rig = await _pump(
        tester,
        cached: cached ?? _profile('Old'),
        fresh: fresh,
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => GestureDetector(
              onTap: () => editSettingsProfileField(context, ref, row),
              child: const Text('Name'),
            ),
          ),
        ),
      );
      await rig.container.read(accountProfileProvider.future);
      return rig;
    }

    Future<void> rename(WidgetTester tester, String name) async {
      await tester.tap(find.text('Name'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), name);
    }

    Future<void> save(WidgetTester tester) async {
      await tester.tap(find.text(_l10n.save));
      await tester.pumpAndSettle();
      // The message the edit ends with goes away by itself.
      await tester.pump(const Duration(seconds: 5));
    }

    testWidgets('edit the copy kept while its refresh failed', (tester) async {
      final rig = await open(tester);
      await rig.container.read(accountProfileProvider.notifier).refresh();
      check(rig.container.read(accountProfileProvider).hasError).isTrue();

      await rename(tester, 'Grace');
      await save(tester);

      check(rig.profile.savedNames).deepEquals(['Grace']);
    });

    for (final (row, taps) in [
      ('profile-details', [_l10n.genderLabel, _l10n.genderPreferNotToSay]),
      ('profile-photo', [_l10n.removeAvatar]),
    ]) {
      testWidgets('$row left as it was saves nothing', (tester) async {
        final rig = await open(tester, row: row);

        await tester.tap(find.text('Name'));
        await tester.pumpAndSettle();
        for (final tap in taps) {
          await tester.tap(find.text(tap));
          await tester.pumpAndSettle();
        }
        await tester.pump(const Duration(seconds: 5));

        check(rig.profile.savedNames).isEmpty();
      });
    }

    testWidgets('typing the old name back while the new one is being saved '
        'saves it, and a save that fails once Settings is gone says '
        'nothing', (tester) async {
      final rig = await open(tester);
      final gate = rig.profile.saveGate = Completer<void>();
      for (final name in ['Grace', 'Ada']) {
        await rename(tester, name);
        await tester.tap(find.text(_l10n.save));
        await tester.pumpAndSettle();
      }
      check(rig.profile.savedNames).deepEquals(['Grace', 'Ada']);

      await tester.pumpWidget(const SizedBox());
      gate.completeError(StateError('offline'));
      await tester.pump();
      check(tester.takeException()).isNull();
    });

    testWidgets(
      'a name is on the page at the press; refused, its editor has it '
      'again until that is left',
      (tester) async {
        final rig = await open(tester);
        rig.pages.register([
          buildNativeLoadingDetail(
            l10n: _l10n,
            id: NativeSheetRoutes.profile,
            title: '',
          ),
        ]);
        Object? name() => rig
            .rows(NativeSheetRoutes.profile)
            .singleWhere((row) => row.id == 'profile-name')
            .subtitle;
        final gate = rig.profile.saveGate = Completer<void>();
        await rename(tester, 'Grace');
        await tester.tap(find.text(_l10n.save));
        await tester.pumpAndSettle();
        check(name()).equals('Grace');

        // The server is not read again yet.
        final read = rig.profile.readGate = Completer<void>();
        gate.completeError(StateError('offline'));
        await tester.pumpAndSettle();
        check(find.text(_l10n.artifactSaveFailed).evaluate()).length.equals(1);
        check(name()).equals('Ada');
        read.complete();
        await tester.pumpAndSettle();
        check(name()).equals('Ada');
        await tester.pump(const Duration(seconds: 12));
        await tester.pumpAndSettle();

        // Saved as it stands there, it is sent once more.
        rig.profile.saveGate = Completer<void>()
          ..future.ignore()
          ..completeError(StateError('offline'));
        await tester.tap(find.text('Name'));
        await tester.pumpAndSettle();
        await save(tester);
        check(rig.profile.savedNames).deepEquals(['Grace', 'Grace']);
        await tester.pump(const Duration(seconds: 12));
        await tester.pumpAndSettle();

        Future<String> typed() async {
          await tester.tap(find.text('Name'));
          await tester.pumpAndSettle();
          final field = tester.widget<EditableText>(find.byType(EditableText));
          final text = field.controller.text;
          await tester.tap(find.text(_l10n.cancel));
          await tester.pumpAndSettle();
          return text;
        }

        check(await typed()).equals('Grace');
        check(await typed()).equals('Ada');
      },
    );

    testWidgets('refused while its editor is open again, a name is sent once '
        'more as it stands there, or let go of', (tester) async {
      final rig = await open(tester);
      Future<void> refusedWhileOpen() async {
        final gate = rig.profile.saveGate = Completer<void>();
        await rename(tester, 'Grace');
        await tester.tap(find.text(_l10n.save));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Name'));
        await tester.pumpAndSettle();
        gate.completeError(StateError('offline'));
        rig.profile.saveGate = null;
        await tester.pump(const Duration(seconds: 12));
        await tester.pumpAndSettle();
        check(rig.profile.refused?.name).equals('Grace');
      }

      await refusedWhileOpen();
      await tester.tap(find.text(_l10n.cancel));
      await tester.pumpAndSettle();
      check(rig.profile.refused).isNull();
      check(rig.profile.savedNames).deepEquals(['Grace']);

      await refusedWhileOpen();
      await save(tester);
      check(rig.profile.savedNames).deepEquals(['Grace', 'Grace', 'Grace']);
      await tester.pump(const Duration(seconds: 12));
      await tester.pumpAndSettle();
    });

    /// Opens the editor behind the row and takes each of [taps] in it.
    Future<void> into(WidgetTester tester, List<String> taps) async {
      await tester.tap(find.text('Name'));
      await tester.pumpAndSettle();
      for (final tap in taps) {
        await tester.ensureVisible(find.text(tap));
        await tester.pumpAndSettle();
        await tester.tap(find.text(tap));
        await tester.pumpAndSettle();
      }
    }

    testWidgets('a date of birth whose removal was refused can be removed once '
        'more', (tester) async {
      final rig = await open(
        tester,
        row: 'profile-details',
        cached: const AccountProfileChange(
          dateOfBirth: '1990-01-01',
        ).on(_profile('Old')),
      );
      rig.profile.refused = const AccountProfileChange(dateOfBirth: '');

      await into(tester, [_l10n.birthDateLabel, _l10n.clear]);
      await tester.pump(const Duration(seconds: 5));

      check(rig.profile.sent.map((it) => it.dateOfBirth)).deepEquals(['']);
    });

    for (final (row, refused, taps, said) in [
      (
        'profile-name',
        const AccountProfileChange(name: 'Grace'),
        <String>[],
        _l10n.nameRequired,
      ),
      (
        'profile-details',
        const AccountProfileChange(gender: 'heron'),
        [_l10n.genderLabel, _l10n.genderCustom],
        _l10n.customGenderRequired,
      ),
    ]) {
      testWidgets('$row emptied, which is not taken, leaves the refused words for '
          'its editor', (tester) async {
        final rig = await open(tester, row: row);
        rig.profile.refused = refused;

        await into(tester, taps);
        await tester.enterText(find.byType(EditableText), ' ');
        await tester.tap(find.text(_l10n.save));
        await tester.pumpAndSettle();
        check(find.text(said).evaluate()).length.equals(1);
        await tester.pump(const Duration(seconds: 5));

        check(rig.profile.sent).isEmpty();
        final left = rig.profile.refused;
        check((left?.name, left?.gender)).equals((refused.name, refused.gender));
      });
    }

    testWidgets('an emptied About is saved as none', (tester) async {
      final rig = await open(
        tester,
        row: 'profile-about',
        cached: const AccountProfileChange(
          bio: 'Counts herons.',
        ).on(_profile('Old')),
      );
      await into(tester, const []);
      await tester.enterText(find.byType(EditableText), '');
      await save(tester);
      check(rig.profile.sent.map((it) => it.bio)).deepEquals(['']);
    });

    testWidgets('a name changed elsewhere while its editor is open stays when '
        'that is saved as it was', (tester) async {
      final fresh = _profile('Old', name: 'Eve');
      final rig = await open(tester, fresh: fresh);
      await tester.tap(find.text('Name'));
      await tester.pumpAndSettle();
      await rig.container.read(accountProfileProvider.notifier).refresh();
      await save(tester);
      check(rig.profile.savedNames).isEmpty();
    });

    testWidgets("a save that lands after another account took over is not "
        "put on that account's page", (tester) async {
      final rig = await open(tester);
      final gate = rig.profile.saveGate = Completer<void>();
      await rename(tester, 'Grace');
      await tester.tap(find.text(_l10n.save));
      await tester.pumpAndSettle();
      check(rig.profile.savedNames).deepEquals(['Grace']);

      rig.signIn(_user('b'));
      await tester.pump();
      rig.pages.register([
        buildNativeLoadingDetail(
          l10n: _l10n,
          id: NativeSheetRoutes.profile,
          title: '',
        ),
      ]);
      gate.complete();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));

      check(rig.rows(NativeSheetRoutes.profile).map((row) => row.id))
          .not((ids) => ids.contains('profile-name'));
    });

    // The picker hands back a photo it compressed into a JPEG of its own;
    // the editor read it into the avatar and left it on disk.
    testWidgets('a photo picked for the avatar leaves no copy behind', (
      tester,
    ) async {
      final picked = Directory.systemTemp.createTempSync('conduit_img_');
      addTearDown(() {
        if (picked.existsSync()) picked.deleteSync(recursive: true);
      });
      final photo = File('${picked.path}/converted.jpg')
        ..writeAsBytesSync([1, 2, 3]);
      Future<void>? edit;
      final rig = await _pump(
        tester,
        cached: _profile('Old'),
        overrides: [
          fileAttachmentServiceProvider.overrideWithValue(
            _PickedPhoto(LocalAttachment(file: photo, displayName: 'me.jpg')),
          ),
        ],
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => GestureDetector(
              onTap: () => edit = editSettingsProfileField(
                context,
                ref,
                'profile-photo',
              ),
              child: const Text('Photo'),
            ),
          ),
        ),
      );
      await rig.container.read(accountProfileProvider.future);

      await tester.tap(find.text('Photo'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_l10n.uploadFromDevice));
      // The editor reads the photo from disk and removes the copy.
      await pumpDatabaseOperation(tester, () => edit!);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));

      check(rig.profile.savedNames).deepEquals(['Ada']);
      check(picked.existsSync()).isFalse();
    });

    testWidgets('save nothing once another account took over', (tester) async {
      final rig = await open(tester);

      await rename(tester, 'Grace');
      rig.signIn(_user('b'));
      await tester.pump();
      await save(tester);

      check(rig.profile.savedNames).isEmpty();
    });
  });
}
