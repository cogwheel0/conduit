@TestOn('vm')
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/event_bus.dart';
import 'package:conduit_services/src/notes_service.dart';
import 'package:conduit_services/src/subscribe_replay.dart';
import 'package:conduit_services/src/window_ports.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _NoNotes extends NotesList {
  @override
  Future<List<Note>> build() async => const <Note>[];
}

final class _Account extends Notifier<String> {
  @override
  String build() => 'server-a';

  void use(String id) => state = id;
}

final _account = NotifierProvider<_Account, String>(_Account.new);

/// A note whose server refused the delete: the windows are told its title,
/// once.
void main() {
  late ProviderContainer container;
  late EventBus events;
  late WindowPorts window;
  late NotesService notes;
  late List<String> said;

  setUp(() async {
    window = await WindowPorts.open();
    container = ProviderContainer(
      overrides: [
        ...window.overrides(),
        notesListProvider.overrideWith(_NoNotes.new),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => WorkspaceCapabilities.none,
        ),
        primaryAccountProvider.overrideWith(
          (ref) => PrimaryAccountRef(
            PrimaryAccountKind.openWebUi,
            ref.watch(_account),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    events = EventBus();
    notes = NotesService(container, events: events);
    addTearDown(notes.close);
    said = <String>[];
  });

  /// What the core calls when a server refuses.
  void refuse(String title) =>
      container.read(hostNoteDeleteRefusedProvider)(title);

  void open(String id, {List<String> wanted = const <String>[]}) {
    events.attach(id, (envelope) {
      if (envelope.event != ConduitEventSpecs.notesChanged.name) return;
      final title = NotesChanged.fromJson(envelope.payload).deleteRefused;
      if (title != null) said.add(title);
    });
    events.subscribe(id, EventSubscription(events: wanted));
    sendStillOpen(events, id, notes: notes);
  }

  test('a window that listens is told at once, and never again', () {
    window.noteRefusals.attach(notes.deleteRefused);
    open('one');
    refuse('Tide tables');
    check(said).deepEquals(['Tide tables']);
    open('two');
    check(said).deepEquals(['Tide tables']);
  });

  test('refusals found before the services or a window were there wait for '
      'the first window that listens to notes', () {
    refuse('Tide tables');
    window.noteRefusals.attach(notes.deleteRefused);
    refuse('Bread starter');
    open('other', wanted: [ConduitEventSpecs.syncStatus.name]);
    check(said).isEmpty();
    open('one', wanted: [ConduitEventSpecs.notesChanged.name]);
    check(said).deepEquals(['Tide tables', 'Bread starter']);
    open('two');
    check(said).length.equals(2);
  });

  test('one that waited is not said to the next account', () {
    window.noteRefusals.attach(notes.deleteRefused);
    refuse('Tide tables');
    container.read(_account.notifier).use('server-b');
    open('one');
    check(said).isEmpty();
  });
}
