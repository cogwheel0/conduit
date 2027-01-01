import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/database/daos/outbox_https_only.dart'
    show kHttpsOnlyError;
import 'package:conduit_core/auth/sign_in_failure.dart' show isOpenWebUiError;
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart'
    show AppDatabase, NoteRow;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/notes/providers/unsent_note_draft.dart';
import 'package:conduit_core/features/notes/services/deleted_note_draft_recovery.dart';
import 'package:conduit_core/features/notes/services/note_attachments_controller.dart';
import 'package:conduit_core/features/notes/services/note_audio_upload_service.dart';
import 'package:conduit_core/features/notes/services/note_before_attach.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/features/notes/utils/note_kept_text.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/features/notes/utils/note_page_entries.dart';
import 'package:conduit_core/features/notes/utils/note_persistence.dart';
import 'package:conduit_core/features/notes/utils/note_quill_delta.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart'
    show currentPreferenceAccountId;
import 'package:conduit_core/ports/paths_port.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/unicode_prefix.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'event_bus.dart';
import 'settled.dart';

part 'notes_service_behind.dart';

/// Implements `notes.*` over the core's note providers.
///
/// The same providers mobile uses, so the durable path is the same too:
/// an edit made offline is written with its outbox operation and pushed
/// when the network returns. What the desktop adds is only the editor's
/// format: a note is stored as markdown and edited as Quill ops, and the
/// conversion goes through the Parchment codec mobile's editor uses.
///
/// Pages, the file-link merge, refusals and the recovery of a deleted
/// note's draft follow the phone's editor: a save goes to the page the
/// editor shows through the core's `persistNoteUpdate`, a refusal leaves
/// the text with the editor, and a note the server deleted is kept as a
/// new note ([createNoteFromDeletedDraft]). Recordings go through the
/// core's [NoteAttachmentsController], one per note asked about.
final class NotesService {
  NotesService(this._container, {EventBus? events, PathsPort? paths})
    : _events = events,
      _audioStore = paths == null
          ? null
          : NoteAudioUploadStore.withPaths(paths) {
    if (events != null) _announceChanges(events);
    _held = _followHeldNotes();
  }

  final ProviderContainer _container;
  final EventBus? _events;

  /// Where recordings wait until the server has them; none in tests that
  /// do not record.
  final NoteAudioUploadStore? _audioStore;

  /// The notes handed to an editor, by id, and under which account: what a deleted
  /// note's draft is recovered over.
  final Map<(String, _Under), Note> _seen = <(String, _Under), Note>{};

  /// The texts handed to an editor, the last of them, by note, page and account. A
  /// read whose answer the editor doesn't show leaves the one it does show here.
  final Map<(String, String, _Under), List<String>> _given =
      <(String, String, _Under), List<String>>{};
  static const int _mostGiven = 8;

  /// The account (active server) each note in [_seen] was handed out
  /// under last, and for whom: a draft is recovered only under that account,
  /// never into the notes of the next one, or of who has it next.
  final Map<String, _Under> _seenUnder = <String, _Under>{};

  _Under _under(String? account) =>
      (account, _container.read(activeAccountHolderProvider.notifier).of(account));

  _Under get _here => _under(currentPreferenceAccountId());

  /// Asks for the held notes ([_followHeldNotes]), until this ends.
  late final ProviderSubscription<AsyncValue<List<String>>> _held;
  Timer? _heldAsked;
  static const Duration _heldAskedEvery = Duration(minutes: 1);

  /// One recordings controller per note asked about.
  final Map<String, _NoteRecorder> _recorders = <String, _NoteRecorder>{};

  // The list can settle from the API while sign-in is still certifying
  // local storage. Changing databases mid-write makes the core discard the
  // result even when the server accepted it.
  Future<void> _waitForStorage(AccountScope account) async {
    if (_container.read(openWebUiAccountStorageIsolationProvider.exists)) {
      await _container
          .read(openWebUiAccountStorageIsolationProvider.notifier)
          .settled;
    }
    account.require('note storage was ready');
  }

  Future<NoteList> list(String query) async {
    final account = AccountScope.capture(_container);
    await _waitForStorage(account);
    final notes = query.trim().isEmpty
        ? await readSettled(_container, notesListProvider.future)
        : await readSettled(_container, filteredNotesProvider(query).future);
    final sorted = <Note>[...notes]
      ..sort((a, b) {
        if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
        return b.updatedAt.compareTo(a.updatedAt);
      });
    final conflicts = await _conflictCopyIds();
    final access = await _access();
    account.require('notes were listed');
    return NoteList(
      notes: <NoteSummary>[
        for (final note in sorted)
          _summarize(
            note,
            access,
          ).copyWith(conflictCopy: conflicts.contains(note.id)),
      ],
    );
  }

  /// Who is asking, and whether the server lets them share notes: what
  /// each summary's access flags depend on.
  Future<_Access> _access() async {
    final accountId = _container.read(currentUserProvider2)?.id;
    var sharing = false;
    try {
      final caps = await readSettled(
        _container,
        workspaceCapabilitiesProvider.future,
      ).timeout(const Duration(milliseconds: 1500));
      sharing = caps.notes.section.share;
    } on Object {
      // Unknown (offline, or another backend): Share Access is not offered.
    }
    return (accountId: accountId, sharing: sharing);
  }

  /// [_access] as far as it is known, for a note that is stored here: it waits for
  /// no server. What sharing is allowed is told once it is ([_announceChanges]).
  _Access _accessKnown() {
    final caps = settledServerAnswer(
      _container.read(workspaceCapabilitiesProvider),
    );
    return (
      accountId: _container.read(currentUserProvider2)?.id,
      sharing: caps?.notes.section.share ?? false,
    );
  }

  /// The notes that are conflict copies. The flag is the row's; the core's
  /// `Note` does not carry it.
  Future<Set<String>> _conflictCopyIds() async {
    final db = _container.read(appDatabaseProvider);
    if (db == null) return const <String>{};
    final rows = await (db.select(
      db.notes,
    )..where((note) => note.isConflictCopy.equals(true))).get();
    return <String>{for (final row in rows) row.id};
  }

  Future<NoteDetail?> get(
    String requested, {
    String? pageId,
    bool newest = false,
    String? from,
  }) async {
    var id = requested;
    // This computer's copy first, when it knows something the server does
    // not yet: a deletion or an edit still waiting in the outbox. Online,
    // the core's reader goes to the server, which would hand back the note
    // as it was before -- reopening a note just edited showed the old text,
    // and a deleted one came back.
    // The account it is read under, with its database: a read answered
    // after another account became active is refused, never shown or
    // remembered as that account's.
    final account = AccountScope.capture(_container);
    final scope = account.preferenceAccount;
    _requireExpected(from, requested);
    await _waitForStorage(account);
    final db = _container.read(appDatabaseProvider);
    if (db != null) {
      final access = _accessKnown();
      // A note made here (a `local:` id) the outbox has since created on
      // the server goes by the server's id: answered under it, so the
      // editor follows (the phone's editor resolves it the same way).
      id = await db.notesDao.resolveNoteRemapTarget(id);
      final (row, copy) = await db.notesDao.getNoteWithCopy(id);
      if (row != null && row.deleted) return null;
      // Deleted elsewhere, with words of an editor here that never got there.
      final left = row == null ? await db.notesDao.copyLeftOf(id) : null;
      if (left != null) {
        account.require('note $id was read');
        final copy = Note.fromJson(noteRowToServer(left));
        _moveRecordings(requested, copy);
        return _detail(
          copy,
          access,
          scope: scope,
        ).copyWith(recoveredFrom: requested);
      }
      if (row != null && (row.dirtyTitle || row.dirtyData || row.dirtyPinned)) {
        account.require('note $id was read');
        sendOpenedCopy(_container, row);
        if (noteRowWriteAccess(row, accountId: access.accountId) !=
            NoteWriteAccess.allowed) {
          _askForHeld();
        }
        final detail = _detail(
          Note.fromJson(noteRowToServer(row)),
          access,
          pageId: pageId,
          scope: scope,
        );
        return _naming(copy, detail).copyWith(
          unsentDraft: noteRowHoldsUnsentDraft(
            row,
            accountId: access.accountId,
            pageId: detail.pageId,
          ),
        );
      }
      // Any other one stored for the account is shown as it is, and the
      // server's read behind it, unless that said it has none for it.
      if (row != null &&
          !newest &&
          !_askFirst.contains((scope, id)) &&
          await _readableHere(db, row)) {
        account.require('note $id was read');
        _readBehind(account, db, row);
        return _naming(
          copy,
          _detail(
            Note.fromJson(noteRowToServer(row)),
            access,
            pageId: pageId,
            scope: scope,
          ),
        );
      }
    }
    // Read fresh: the provider caches by id, and a note edited in another
    // window or on another device should not open as it was.
    _container.invalidate(noteByIdProvider(id));
    try {
      final note = await readSettled(_container, noteByIdProvider(id).future);
      final access = await _access();
      account.require('note $id was read');
      if (note == null) {
        if (!_container.read(isOnlineProvider)) throw _notReached(id);
        return null;
      }
      _askFirst.remove((scope, id));
      if (db == null) {
        return _detail(note, access, pageId: pageId, scope: scope);
      }
      // As it is stored by now, with the copy of that moment: a text that goes
      // into a copy later is new to whoever is shown this.
      final (row, copy) = await db.notesDao.getNoteWithCopy(id);
      account.require('the conflict copy of note $id was read');
      return _naming(
        copy,
        _detail(
          row == null || row.deleted
              ? note
              : Note.fromJson(noteRowToServer(row)),
          access,
          pageId: pageId,
          scope: scope,
        ),
      );
    } on Object catch (error) {
      if (_notFound(error)) return null;
      if (_forbidden(error)) {
        throw RpcError(
          code: ConduitErrorCodes.unauthorized,
          debugMessage: 'note $id may not be read any more',
        );
      }
      if (noteServerNotReached(error)) throw _notReached(id);
      rethrow;
    }
  }

  /// Notes whose stored copy the server gave this account no other for: they are
  /// asked for before they are shown, by account.
  final Set<(String?, String)> _askFirst = <(String?, String)>{};

  /// Notes being read behind their stored copy ([_readBehind]).
  final _behind = <(Object, String), Future<void>>{};

  /// What the windows show meanwhile of each of those ([_said]).
  final _shownBehind = <(Object, String), String>{};

  /// Not on this device, and its server can't be asked: not a missing note.
  static RpcError _notReached(String id) => RpcError(
    code: ConduitErrorCodes.offline,
    debugMessage: 'note $id is not stored here, and its server not reached',
  );

  /// [detail] with its conflict copy, as [db], the store it was read from or
  /// written to, has it. Refused once another account than [account] is active.
  Future<NoteDetail> _withCopy(
    AccountScope account,
    AppDatabase? db,
    NoteDetail detail,
  ) async {
    final id = detail.summary.id;
    final copy = await db?.notesDao.conflictCopyOf(id);
    account.require('the conflict copy of note $id was read');
    return copy == null ? detail : _naming(copy, detail);
  }

  static NoteDetail _naming(
    ({String? id, int? fill, int newest}) copy,
    NoteDetail detail,
  ) => detail.copyWith(
    conflictCopyId: copy.id,
    conflictCopyFill: copy.fill,
    conflictFills: copy.newest,
  );

  /// The note as the editor shows page [pageId] of it (the main page when
  /// it has no such page), remembered for a recovery.
  ///
  /// [scope]: the account it was read or written under (the active one when
  /// not given).
  NoteDetail _detail(
    Note note,
    _Access access, {
    String? pageId,
    String? scope,
  }) {
    final under = _under(scope ?? currentPreferenceAccountId());
    _seen[(note.id, under)] = note;
    _seenUnder[note.id] = under;
    final page = _pageOf(note, pageId);
    final markdown = _pageMarkdown(note, page);
    final given = _given.putIfAbsent((note.id, page, under), () => [])
      ..remove(markdown)
      ..add(markdown);
    if (given.length > _mostGiven) given.removeAt(0);
    final files = <NoteFile>[
      for (final file in note.data.files ?? const <Map<String, dynamic>>[])
        if (file['id'] case final Object id)
          NoteFile(
            id: '$id',
            name: '${file['name'] ?? id}',
            size: (file['size'] as num?)?.toInt(),
            contentType: file['content_type'] as String?,
          ),
    ];
    final listed = <String>{for (final file in files) file.id};
    return NoteDetail(
      summary: _summarize(note, access),
      ops: quillOpsFromMarkdown(markdown),
      pageId: page,
      markdown: markdown,
      pages: <NotePageDto>[
        if (note.isMultiPage)
          for (final entry in notePageEntries(note.data.pages, note.title))
            NotePageDto(
              id: entry.id,
              title: entry.title,
              path: entry.path,
              depth: entry.depth,
            ),
      ],
      files: <NoteFile>[
        ...files,
        // Open WebUI 0.12.5 keeps attachments as links in the content, and
        // the mobile editor lists those beside the file list.
        for (final link in noteFileLinksInMarkdown(markdown))
          if (listed.add(link.id)) NoteFile(id: link.id, name: link.name),
      ],
    );
  }

  /// The page of [note] shown for [pageId]: that page when the note has
  /// it, else the main page.
  static String _pageOf(Note note, String? pageId) {
    if (pageId == null || pageId == kNoteMainPageId) return kNoteMainPageId;
    final has =
        note.isMultiPage && note.data.pages.any((page) => page.id == pageId);
    return has ? pageId : kNoteMainPageId;
  }

  /// The stored markdown of page [pageId] of [note]; a note in the older
  /// shape, or with one page, has its content (as the phone's editor reads
  /// it).
  static String _pageMarkdown(Note note, String pageId) {
    if (note.isMultiPage) {
      for (final page in note.data.pages) {
        if (page.id == pageId) return page.content.md;
      }
    }
    return note.markdownContent;
  }

  /// Attaches an uploaded file to a note, written with its outbox
  /// operation as mobile attaches a recording, so it survives going
  /// offline. The attachment is Open WebUI's own file descriptor, which
  /// the web client shows too.
  ///
  /// As the core attaches a recording: a note with pages, or any note on a
  /// server that has them (Open WebUI 0.12.5 and later), gets a link to the
  /// file in its main page's content, which is where such a server looks;
  /// an older one gets the file in the note's file list.
  Future<NoteDetail> attach(NoteAttach request) =>
      _changeData(request.noteId, from: request.accountId, pageId: request.pageId, (
        data,
        pagesServer,
      ) {
        final attachment = <String, dynamic>{
          'type': 'file',
          'file': '',
          'id': request.file.id,
          'url': request.file.id,
          'name': request.file.name,
          'collection_name': '',
          'status': 'uploaded',
          'size': ?request.file.size,
          'content_type': ?request.file.contentType,
          'error': '',
          // Mobile's replay key, so a retried attach is not doubled.
          'itemId': request.file.id,
        };
        if (noteDataHasPages(data) || pagesServer) {
          // Null when the link is there already.
          return noteDataWithFileLink(
            data,
            attachment,
            pageId: notePageIdIn(data, request.pageId),
          );
        }
        final files = _filesIn(data);
        if (files.any((file) => '${file['id']}' == request.file.id)) {
          return null;
        }
        return <String, dynamic>{
          ...data,
          'files': <Map<String, dynamic>>[...files, attachment],
        };
      });

  /// Takes a file off a note, from its file list and from links to it in
  /// the main page. The file stays on the server.
  Future<NoteDetail> detach(NoteDetach request) =>
      _changeData(request.noteId, from: request.accountId, pageId: request.pageId, (
        data,
        _,
      ) {
        final page = notePageIdIn(data, request.pageId);
        final patch = noteDataWithoutFile(data, request.fileId, pageId: page);
        if (patch.isEmpty) return null;
        return applyNoteContentEdit(data, patch, pageId: page);
      });

  static List<Map<String, dynamic>> _filesIn(Map<String, dynamic> data) =>
      <Map<String, dynamic>>[
        if (data['files'] case final List<Object?> list)
          for (final file in list)
            if (file is Map) Map<String, dynamic>.from(file),
      ];

  /// Rewrites a note's stored data under its lock and queues the change.
  /// [change] returns the new data, or null for nothing to do; it is told
  /// whether the server keeps notes in pages.
  Future<NoteDetail> _changeData(
    String noteId,
    Map<String, dynamic>? Function(Map<String, dynamic> data, bool pagesServer)
    change, {
    String? pageId,
    String? from,
  }) async {
    _requireMine(noteId, from);
    final account = AccountScope.capture(_container);
    await _waitForStorage(account);
    await readSettled(_container, notesListProvider.future);
    // Whether the server has note pages comes from its config, which
    // nothing else in the daemon may have read yet.
    try {
      await readSettled(_container, backendConfigProvider.future);
    } on Object {
      // Unknown: treated as an older server, as the core treats it.
    }
    account.require('note attachments were changed');
    final pagesServer = _container.read(notePagesServerProvider) == true;
    final db = _container.read(appDatabaseProvider);
    if (db == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'attachments need the account database',
      );
    }
    final id = await db.notesDao.resolveNoteRemapTarget(noteId);
    Future<void> write() => db.transaction(() async {
      final row = await db.notesDao.getNote(id);
      account.require('note attachments were changed');
      if (row == null || row.deleted) {
        throw RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no note $noteId',
        );
      }
      try {
        requireNoteWriteAccess(
          row,
          noteId: id,
          accountId: _container.read(currentUserProvider2)?.id,
        );
      } on NoteWriteDeniedException {
        throw _readOnly(id);
      }
      final changed = change(decodeNoteData(row.data), pagesServer);
      if (changed == null) return;
      await db.notesDao.updateNoteWithOutbox(
        id,
        data: Value(jsonEncode(changed)),
        localUpdatedAtNs: DateTime.now().microsecondsSinceEpoch * 1000,
        enqueue: true,
      );
    });
    await attachToServersNote(
      db,
      _container.read(noteLocksProvider),
      _container.read(isOnlineProvider)
          ? _container.read(apiServiceProvider)
          : null,
      id,
      accountId: _container.read(currentUserProvider2)?.id,
      stillWanted: () => account.isCurrent,
      attach: write,
    );
    // Pushed now; a failure leaves the operation queued for the next try.
    unawaited(
      _container
          .read(syncEngineProvider.notifier)
          .drainNow()
          .catchError((Object _) {}),
    );
    _container.invalidate(noteByIdProvider(id));
    final (row, copy) = await db.notesDao.getNoteWithCopy(id);
    final access = await _access();
    account.require('note attachments were changed');
    return _naming(
      copy,
      _detail(
        Note.fromJson(noteRowToServer(row!)),
        access,
        pageId: pageId,
        scope: account.preferenceAccount,
      ),
    );
  }

  /// A note the server no longer has: gone, not an error. A 404 that isn't Open
  /// WebUI's own is a proxy's, while the server is stopped.
  static bool _notFound(Object error) => switch (error) {
    ApiError(type: ApiErrorType.notFound) => true,
    DioException(response: Response(statusCode: 404) && final response) =>
      isOpenWebUiError(response),
    DioException(error: ApiError(type: ApiErrorType.notFound)) => true,
    _ => false,
  };

  /// Gives up the words on page [pageId] of note [requested], the main one unless
  /// named, that its server doesn't take, and answers with the page as the server
  /// has it; null when it can't be read any more. They stay while the server
  /// can't be asked, and those on other pages do in any case.
  Future<NoteDetail?> discardDraft(
    String requested, {
    String? pageId,
    String? from,
  }) async {
    final account = AccountScope.capture(_container);
    await _waitForStorage(account);
    final db = _container.read(appDatabaseProvider);
    final access = await _access();
    account.require('the draft of note $requested went');
    _requireMine(requested, from);
    if (db == null ||
        !await discardUnsentNoteDraft(
          _container,
          db,
          id: await db.notesDao.resolveNoteRemapTarget(requested),
          pageId: pageId ?? kNoteMainPageId,
          accountId: access.accountId,
        )) {
      throw _notReached(requested);
    }
    // Another account is in charge by now: its copy is no answer to this one.
    if (!account.isCurrent) return null;
    try {
      return await get(requested, pageId: pageId, from: from);
    } on Object {
      // The words are gone by now, whether or not the note can be read.
      return null;
    }
  }

  Future<NoteDetail> save(NoteSave request) async {
    // The account the save was asked under, before any wait, whether or not
    // the editor names one: the note is written (or made) under it or not
    // at all.
    final account = AccountScope.capture(_container);
    final scope = account.preferenceAccount;
    // The editor's own account, when it says: another one active (a switch
    // this side has made and the window not yet heard of) takes nothing.
    _requireExpected(request.accountId, request.id);
    await _waitForStorage(account);
    await readSettled(_container, notesListProvider.future);
    final title = request.title.trim();
    final markdown =
        request.markdown ??
        (request.ops == null ? null : markdownFromQuillOps(request.ops!));
    final access = await _access();
    final id = request.id;
    _requireExpected(request.accountId, id);
    if (id == null) {
      // Save as My Own Note, begun under another account than the one
      // active now: the draft is not made into this account's note.
      account.require('a new note was made');
      if (request.draftOf case final from?) {
        _requireMine(from, request.accountId);
      }
    } else {
      // Begun under another account than the one active now (even when
      // that account has since read the same note): written by no path.
      account.require('note $id was saved');
      // A note opened under another account is written by no path (a
      // rename, the core's updater, the text): its draft stays with the
      // editor, never in this account's notes.
      _requireMine(id, request.accountId);
    }
    final base = request.baseOps == null
        ? null
        : markdownFromQuillOps(request.baseOps!);
    // The text with what was not edited as it stands in the one of [sources]
    // that the editor was given.
    String? sourceAmong(Iterable<String> sources) => base == null
        ? null
        : sources
              .where((it) => sameNoteText(it, base, rewritten: _rewritten))
              .firstOrNull;
    String kept(String markdown, Iterable<String> sources) {
      final source = sourceAmong(sources);
      return source == null
          ? markdown
          : keepNoteText(source: source, mine: markdown, rewritten: _rewritten);
    }

    if (id == null) {
      // A draft kept as a note of its own: the note it was written in.
      final from = request.draftOf;
      final given =
          _given[(from, request.pageId ?? kNoteMainPageId, _here)]?.reversed ??
          const <String>[];
      final text = kept(markdown ?? '', given);
      final shown = sourceAmong(given);
      Future<Note> create() async =>
          await _container
              .read(noteCreatorProvider.notifier)
              .createNote(title: title, markdownContent: text) ??
          (throw _saveFailed(creating: true));
      final db = _container.read(appDatabaseProvider);
      final created = from == null || db == null
          ? await create()
          : await takeNoteWordsOut(
              _container,
              db,
              await db.notesDao.resolveNoteRemapTarget(from),
              () async {
                account.require('the draft of note $from was made a note');
                final made = await create();
                account.require('the draft of note $from went');
                return (
                  made,
                  (
                    pageId: request.pageId ?? kNoteMainPageId,
                    texts: [text, ?shown],
                    titles: [title, ?request.baseTitle],
                  ),
                );
              },
            );
      return _detail(created, access, scope: scope);
    }
    final db = _container.read(appDatabaseProvider);
    if (markdown == null || db == null) {
      // A rename, or no database (reviewer mode): the core's updater.
      final saved = await _container
          .read(noteUpdaterProvider.notifier)
          .updateNote(id, title: title, markdownContent: markdown);
      _container.invalidate(noteByIdProvider(id));
      if (saved == null) throw _saveFailed(creating: false);
      return _withCopy(
        account,
        db,
        _detail(saved, access, pageId: request.pageId, scope: scope),
      );
    }
    // A note deleted meanwhile -- by another device (a pull removed its
    // row) or behind this editor (its row is a tombstone) -- has nowhere
    // to save to: its text is kept as a new note.
    final resolved = await db.notesDao.resolveNoteRemapTarget(id);
    final existing = await db.notesDao.getNote(resolved);
    account.require('note $id was saved');
    final pageId = request.pageId ?? kNoteMainPageId;
    final given = [
      for (final note in {id, resolved}) ...?_given[(note, pageId, _here)]?.reversed,
    ];
    if (existing == null) {
      // What the editor shows is in the copy that is left of it: that is
      // written on in.
      final row = await db.notesDao.copyLeftOf(id);
      account.require('note $id was saved');
      final left = row == null ? null : Note.fromJson(noteRowToServer(row));
      if (left != null &&
          base != null &&
          sameNoteText(left.markdownContent, base, rewritten: _rewritten)) {
        final saved = await save(request.copyWith(id: left.id, pageId: null));
        _moveRecordings(id, left);
        return saved.copyWith(recoveredFrom: id);
      }
    }
    // A rename: the text as the editor was given it is no edit, however its
    // Markdown is written.
    final untouched =
        base != null &&
        request.markdown == null &&
        (markdown == base || _rewritten(markdown) == _rewritten(base));
    if (existing == null || existing.deleted) {
      // A new title alone does not bring a deleted note back.
      if (untouched) throw _noteGone(id);
      return _recover(
        id,
        title: title,
        markdown: kept(markdown, given),
        access: access,
        from: request.accountId,
        previous: existing == null
            ? null
            : Note.fromJson(noteRowToServer(existing)),
      );
    }

    final Note? saved;
    ({String? id, int? fill, int newest})? copy;
    try {
      saved = await persistNoteUpdate(
        _container,
        noteId: id,
        writeId: _seen[(id, _here)]?.id,
        api: _container.read(apiServiceProvider),
        db: db,
        title: title,
        data: untouched ? const {} : noteContentData(markdown),
        // Read inside the note lock: a file link the stored page gained
        // since the editor loaded it is kept, and one the user took out
        // stays out.
        dataFrom: base == null || untouched
            ? null
            : (existing) => noteContentData(
                mergeNoteFileLinks(
                  base: base,
                  stored: notePageMarkdown(existing, pageId),
                  mine: kept(markdown, [
                    notePageMarkdown(existing, pageId),
                    ...given,
                  ]),
                ),
              ),
        pageId: pageId,
        seen: base == null
            ? null
            : NoteSeen(
                title: request.baseTitle ?? existing.title,
                text: base,
                shown: _rewritten,
              ),
        onCopy: (it) => copy = it,
      );
    } on NoteWriteDeniedException {
      throw _readOnly(id);
    } on NotePageMissingException {
      throw _pageMissing(id, pageId);
    } on NotePageRequiredException {
      throw _pageMissing(id, pageId);
    }
    if (saved != null) {
      _savedMeanwhile(account, saved);
      _container.invalidate(noteByIdProvider(id));
      account.require('note $id was saved');
      final detail = _detail(saved, access, pageId: pageId, scope: scope);
      return switch (copy) {
        final copy? => _naming(copy, detail),
        null => detail,
      };
    }
    // Nothing was written. A note deleted while it was being written keeps
    // the text as a new note, as the phone's editor recovers it; anything
    // else is a failed save the editor retries.
    final row = await db.notesDao.getNote(resolved);
    if (row != null && !row.deleted) throw _saveFailed(creating: false);
    if (untouched) throw _noteGone(id);
    return _recover(
      id,
      title: title,
      markdown: kept(markdown, given),
      access: access,
      from: request.accountId,
    );
  }

  static RpcError _readOnly(String id) => RpcError(
    code: ConduitErrorCodes.conflict,
    args: const <String, String>{'reason': 'readOnly'},
    debugMessage: 'the account may not edit note $id',
  );

  /// [markdown] as an editor that was given it writes it.
  static String _rewritten(String markdown) =>
      markdownFromQuillOps(quillOpsFromMarkdown(markdown));

  /// Keeps the draft of [id], which the server deleted, as a new note.
  Future<NoteDetail> _recover(
    String id, {
    required String title,
    required String markdown,
    required _Access access,
    required String? from,
    Note? previous,
  }) async {
    // Its row is missing because another account is active now (each has
    // its own database): the draft stays out of that account's notes.
    _requireMine(id, from);
    final db = _container.read(appDatabaseProvider)!;
    previous ??=
        _seen[(id, _here)] ??
        Note(id: id, title: title, createdAt: 0, updatedAt: 0);
    final recovered = await createNoteFromDeletedDraft(
      _container,
      db,
      previous: previous,
      userId: access.accountId,
      title: title,
      markdown: markdown,
    );
    if (recovered == null) throw _saveFailed(creating: true);
    _container.invalidate(noteByIdProvider(id));
    _container.invalidate(noteByIdProvider(recovered.id));
    _moveRecordings(id, recovered, previous: previous);
    return _detail(recovered, access).copyWith(recoveredFrom: id);
  }

  /// Recordings still waiting for note [id] move with its text to [to].
  void _moveRecordings(String id, Note to, {Note? previous}) {
    final recorder = _recorders.remove(id);
    if (recorder == null) return;
    previous ??= recorder.note ?? _seen[(id, _here)] ?? to;
    _recorders[to.id] = recorder;
    recorder.note = to;
    // Its news is the other note's from now on.
    recorder.noteId = to.id;
    unawaited(recorder.controller.rebindTo(previous, to));
  }

  /// Refuses work for note [id] when it was handed out under another
  /// account than the one active now: a draft or recording of one account
  /// never goes into the next one's notes, storage or server. (A note this
  /// daemon has not handed out -- it restarted under an open editor -- is
  /// taken as the active account's, as before.)
  void _requireOpenedHere(String id) {
    if (!_seenUnder.containsKey(id) || _seenUnder[id] == _here) return;
    throw _openedElsewhere(id);
  }

  static RpcError _openedElsewhere(String id) => RpcError(
    code: ConduitErrorCodes.sessionExpired,
    args: const <String, String>{'reason': 'account'},
    debugMessage: 'note $id was opened under another account',
  );

  /// [_requireOpenedHere] for a request that may say which account it is [from]. One
  /// that does goes by that, whichever account has opened the same note since; but
  /// not for somebody else who has signed in to it.
  void _requireMine(String id, String? from) {
    if (from == null) return _requireOpenedHere(id);
    _requireExpected(from, id);
    final here = _here;
    final before = _seen.keys.any((it) => it.$1 == id && it.$2.$1 == from);
    if (before && !_seen.containsKey((id, here))) throw _openedElsewhere(id);
  }

  /// The account a recording request for note [id] comes under, captured
  /// before anything is awaited: refused at once when it is another one's
  /// ([_requireMine]).
  AccountScope _recordingAccount(String id, String? from) {
    _requireMine(id, from);
    return AccountScope.capture(_container);
  }

  /// Refuses a recording request for note [id] begun under [account] once
  /// another account is active -- also for a note this daemon never handed
  /// out (it restarted under an open editor) -- or once the note was handed
  /// out under another account meanwhile.
  void _requireRecordingStill(String id, AccountScope account, String? from) {
    account.require('a request for note $id answered');
    _requireMine(id, from);
  }

  /// Refuses a request the editor made for account [expected] while another
  /// account is active (nothing is checked when the editor names none).
  void _requireExpected(String? expected, String? id) {
    if (expected == null || expected == currentPreferenceAccountId()) return;
    throw RpcError(
      code: ConduitErrorCodes.sessionExpired,
      args: const <String, String>{'reason': 'account'},
      debugMessage: 'note ${id ?? '(new)'} is for another account',
    );
  }

  static RpcError _saveFailed({required bool creating}) => RpcError(
    code: ConduitErrorCodes.serverError,
    debugMessage: creating
        ? 'the note could not be created'
        : 'the note could not be saved',
  );

  static RpcError _noteGone(String id) => RpcError(
    code: ConduitErrorCodes.notFound,
    args: const <String, String>{'reason': 'note'},
    debugMessage: 'note $id was deleted, and its text not edited',
  );

  static RpcError _pageMissing(String id, String pageId) => RpcError(
    code: ConduitErrorCodes.notFound,
    args: const <String, String>{'reason': 'page'},
    debugMessage: 'note $id has no page $pageId',
  );

  Future<void> delete(String id, {String? from}) async {
    final account = AccountScope.capture(_container);
    _requireExpected(from, id);
    await _waitForStorage(account);
    account.require('a note was deleted');
    final deleted = await _container
        .read(noteDeleterProvider.notifier)
        .deleteNote(id);
    if (!deleted) {
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the note could not be deleted',
      );
    }
    _container.invalidate(noteByIdProvider(id));
  }

  /// Pins or unpins [id]. A state, not a toggle: the core writes the
  /// wanted value with its outbox operation, so a list that is a moment
  /// stale cannot turn a pin into an unpin.
  Future<NoteSummary> setPinned(String id, {required bool pinned}) async {
    final account = AccountScope.capture(_container);
    await _waitForStorage(account);
    await readSettled(_container, notesListProvider.future);
    account.require('a note was pinned');
    final db = _container.read(appDatabaseProvider);
    Note? updated;
    if (db != null) {
      updated = await durablePinNote(
        _container,
        db,
        id: id,
        desiredPinned: pinned,
      );
    } else {
      // No database (reviewer mode): the API toggles, so only when needed.
      final note = await readSettled(_container, noteByIdProvider(id).future);
      account.require('a note was pinned');
      if (note == null) {
        throw RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no note $id',
        );
      }
      updated = note.isPinned == pinned
          ? note
          : await _container
                .read(notePinTogglerProvider.notifier)
                .togglePin(note);
    }
    _container.invalidate(noteByIdProvider(id));
    if (updated == null) {
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the note could not be pinned',
      );
    }
    return _summarize(updated, await _access());
  }

  /// A short title for the note's text, from a model on the server.
  Future<NoteTitle> generateTitle(NoteAi request) async {
    final (api, model, markdown) = await _aiInputs(request);
    final title = await api.generateNoteTitle(markdown, modelId: model);
    if (title == null || title.trim().isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the model returned no title',
      );
    }
    return NoteTitle(title: title.trim());
  }

  /// The note rewritten by a model on the server. Not saved: the editor
  /// shows it, and saves it like any other edit if the user keeps it.
  Future<NoteBody> enhance(NoteAi request) async {
    final (api, model, markdown) = await _aiInputs(request);
    final enhanced = await api.enhanceNoteContent(markdown, modelId: model);
    if (enhanced == null || enhanced.trim().isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the model returned nothing',
      );
    }
    return NoteBody(ops: quillOpsFromMarkdown(enhanced));
  }

  /// The server, the model to ask and the note's markdown.
  ///
  /// The model is the one asked for, else the one selected for chats, else
  /// the server's first -- but never a direct connection's: these requests
  /// go to the server, which cannot reach those.
  Future<(ApiService, String, String)> _aiInputs(NoteAi request) async {
    final api = _container.read(apiServiceProvider);
    if (api == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'sign in to use a model on the server',
      );
    }
    final markdown = markdownFromQuillOps(request.ops).trim();
    if (markdown.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'reason': 'empty'},
        debugMessage: 'the note has no text',
      );
    }
    bool onServer(String? id) =>
        id != null && id.isNotEmpty && !id.startsWith('direct:');
    var model = onServer(request.model) ? request.model : null;
    final selected = _container.read(selectedModelProvider)?.id;
    model ??= onServer(selected) ? selected : null;
    if (model == null) {
      final models = await readSettled(_container, modelsProvider.future);
      model = models.map((m) => m.id).where(onServer).firstOrNull;
    }
    if (model == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'the server offers no models',
      );
    }
    return (api, model, markdown);
  }

  // Recordings.

  /// [noteId]'s recordings not attached yet; uploads the waiting ones when
  /// the server can be reached.
  Future<NoteRecordings> recordings(String noteId, {String? from}) async {
    // A note opened under another account: its recordings are that
    // account's, listed to no other (checked again after each read).
    final account = _recordingAccount(noteId, from);
    final recorder = await _recorderFor(noteId);
    _requireRecordingStill(noteId, account, from);
    await recorder.controller.loadPending(retryFailed: _firstListing(recorder));
    _requireRecordingStill(noteId, account, from);
    return _recordingsOf(noteId, recorder);
  }

  /// Whether [recorder]'s recordings are listed for the first time over this
  /// connection to the server. An editor lists them again at each change, and
  /// a recording that fails is one: tried again then, it would be without end.
  bool _firstListing(_NoteRecorder recorder) {
    final api = _container.read(apiServiceProvider);
    if (identical(recorder.listedOver, api)) return false;
    recorder.listedOver = api;
    return true;
  }

  /// Keeps the audio file at [request.path] for the note (the core moves it
  /// into the account's storage before anything else), then uploads and
  /// attaches it.
  Future<NoteRecordings> addRecording(NoteRecordingAdd request) async {
    final account = _recordingAccount(request.noteId, request.accountId);
    final recorder = await _recorderFor(request.noteId);
    // Checked again after the reads: a switch meanwhile keeps the audio out
    // of the next account's storage.
    _requireRecordingStill(request.noteId, account, request.accountId);
    final file = File(request.path);
    if (!file.existsSync()) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'no recording at ${request.path}',
      );
    }
    final staged = await recorder.controller.stage(
      file,
      pageId: request.pageId,
    );
    if (!staged) {
      _requireRecordingStill(request.noteId, account, request.accountId);
      throw const RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the recording could not be kept',
      );
    }
    // Kept in its own account's storage, whoever is in charge by now. Another
    // account may have opened and listed this note id meanwhile: its list is
    // not this request's answer.
    if (!account.isCurrent) {
      return NoteRecordings(noteId: request.noteId, recordings: const []);
    }
    return _recordingsOf(request.noteId, recorder);
  }

  Future<NoteRecordings> retryRecording(NoteRecordingRef request) async {
    final account = _recordingAccount(request.noteId, request.accountId);
    final recorder = await _recorderFor(request.noteId);
    _requireRecordingStill(request.noteId, account, request.accountId);
    unawaited(
      recorder.controller.retry(ids: <String>[request.id], showFeedback: true),
    );
    return _recordingsOf(request.noteId, recorder);
  }

  Future<NoteRecordings> removeRecording(NoteRecordingRef request) async {
    final account = _recordingAccount(request.noteId, request.accountId);
    final recorder = await _recorderFor(request.noteId);
    _requireRecordingStill(request.noteId, account, request.accountId);
    await recorder.controller.removePending(request.id);
    _requireRecordingStill(request.noteId, account, request.accountId);
    return _recordingsOf(request.noteId, recorder);
  }

  /// One of [noteId]'s recordings still waiting to go to the server, as
  /// it was recorded, for `GET /recordings/{id}?noteId=` (the window plays
  /// it, as the phone plays a recording before it is uploaded).
  Future<({Uint8List bytes, String contentType})> waitingRecording(
    String noteId,
    String id, {
    String? from,
  }) async {
    // Played only under the account the note was opened under, and only
    // while it is still the one active (checked again after each wait).
    final account = _recordingAccount(noteId, from);
    final recorder = await _recorderFor(noteId);
    _requireRecordingStill(noteId, account, from);
    PendingNoteAudioUpload? kept() =>
        recorder.controller.pending.where((p) => p.id == id).firstOrNull;
    if (kept() == null) {
      // Its account has just come back, or the daemon has: they are read again then.
      await recorder.controller.loadPending(retryFailed: false);
      _requireRecordingStill(noteId, account, from);
    }
    final item = kept();
    final file = item == null ? null : File(item.localPath);
    if (file == null || !await file.exists()) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no waiting recording $id',
      );
    }
    final bytes = await file.readAsBytes();
    _requireRecordingStill(noteId, account, from);
    return (bytes: bytes, contentType: audioTypeOf(item!.fileName));
  }

  /// A recording's type by its name, as players take it.
  static String audioTypeOf(String name) {
    final dot = name.lastIndexOf('.');
    final ext = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
    return switch (ext) {
      'm4a' || 'mp4' => 'audio/mp4',
      'wav' => 'audio/wav',
      'mp3' => 'audio/mpeg',
      'aac' => 'audio/aac',
      'caf' => 'audio/x-caf',
      'flac' => 'audio/flac',
      'ogg' || 'oga' => 'audio/ogg',
      'webm' => 'audio/webm',
      _ => 'application/octet-stream',
    };
  }

  Future<_NoteRecorder> _recorderFor(String noteId) async {
    final store = _audioStore;
    if (store == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'recordings need the daemon\'s storage',
      );
    }
    _requireOpen();
    final note = await _storedNote(noteId);
    // Shutdown may have begun while the note was read: no recorder is made
    // or handed out that it would not wait for.
    _requireOpen();
    final existing = _recorders[noteId];
    if (existing != null) {
      existing.note = note ?? existing.note;
      return existing;
    }
    late final _NoteRecorder recorder;
    final controller = NoteAttachmentsController(
      container: _container,
      store: store,
      noteId: noteId,
      currentNote: () => recorder.note,
      resolvedTitle: () => recorder.note?.title ?? '',
      onNoteUpdated: (note) {
        recorder.note = note;
        _seen[(note.id, _here)] = note;
        _container.invalidate(noteByIdProvider(note.id));
        _changed(recorder.noteId);
      },
      // Only a change of the list is news: the controller also notifies
      // after every scan, and an editor asks for the list again on
      // `notes.changed` -- announcing each scan fed back without end.
      // By the id the recorder is kept under now: a recovered note's
      // recorder moved to the new note's id.
      onChanged: () => _recordingsChanged(recorder.noteId),
      onNotice: (notice) => recorder.lastNotice = notice,
    );
    recorder = _NoteRecorder(controller, noteId)..note = note;
    _recorders[noteId] = recorder;
    controller.start();
    return recorder;
  }

  /// The note as stored on this computer, or as last handed to an editor.
  Future<Note?> _storedNote(String noteId) async {
    final db = _container.read(appDatabaseProvider);
    if (db != null) {
      final id = await db.notesDao.resolveNoteRemapTarget(noteId);
      final stored = await readLocalNote(db, id);
      if (stored != null) return stored;
    }
    return _seen[(noteId, _here)];
  }

  static NoteRecordings _recordingsOf(String noteId, _NoteRecorder recorder) {
    final controller = recorder.controller;
    return NoteRecordings(
      noteId: noteId,
      recordings: <NoteRecordingDto>[
        for (final item in controller.pending)
          NoteRecordingDto(
            id: item.id,
            name: item.fileName,
            size: item.fileSize,
            createdAtMs: item.createdAt.millisecondsSinceEpoch,
            pageId: item.pageId,
            state:
                controller.isInFlight(item.id) ||
                    item.status == NoteAudioUploadStatus.uploading ||
                    item.status == NoteAudioUploadStatus.attaching
                ? NoteRecordingState.uploading
                : item.status == NoteAudioUploadStatus.failed
                ? NoteRecordingState.failed
                : NoteRecordingState.waiting,
            needsHttps:
                item.status == NoteAudioUploadStatus.failed &&
                item.lastError == kHttpsOnlyError,
          ),
      ],
    );
  }

  void _recordingsChanged(String noteId) {
    final recorder = _recorders[noteId];
    if (recorder == null) return;
    final now = _recordingsOf(noteId, recorder);
    if (now == recorder.announced) return;
    recorder.announced = now;
    _changed(noteId);
  }

  void _changed(String noteId) => _events?.emit(
    ConduitEventSpecs.notesChanged,
    NotesChanged(noteId: noteId),
  );

  /// Refused deletes no window has heard of yet, and whose notes they are.
  final List<({String title, PrimaryAccountRef? account})> _refusedDeletes = [];

  /// Tells the windows that the server refused to delete the note [title].
  /// With no window listening it waits for one
  /// ([takeRefusedDeletes]).
  void deleteRefused(String title) {
    final reached = _events?.emit(
      ConduitEventSpecs.notesChanged,
      NotesChanged(deleteRefused: title),
    );
    if ((reached ?? 0) > 0) return;
    _refusedDeletes.add((
      title: title,
      account: _container.read(primaryAccountProvider),
    ));
  }

  /// What [deleteRefused] still has to say to a window, once: nothing of an
  /// account no longer in charge.
  List<NotesChanged> takeRefusedDeletes() {
    if (_refusedDeletes.isEmpty) return const <NotesChanged>[];
    final account = _container.read(primaryAccountProvider);
    final owed = <NotesChanged>[
      for (final refused in _refusedDeletes)
        if (refused.account == account)
          NotesChanged(deleteRefused: refused.title),
    ];
    _refusedDeletes.clear();
    return owed;
  }

  /// Stops every recordings controller (the daemon is stopping).
  void dispose() {
    _held.close();
    _heldAsked?.cancel();
    for (final recorder in _recorders.values) {
      recorder.controller.dispose();
    }
    _recorders.clear();
  }

  /// Set once [close] begins: from then on no recorder is made or handed
  /// out, so the recorders it waits for are all there are.
  bool _closing = false;

  void _requireOpen() {
    if (_closing) {
      throw const RpcError(
        code: ConduitErrorCodes.daemonUnavailable,
        debugMessage: 'the daemon is stopping',
      );
    }
  }

  /// [dispose], and waits until no recorder writes any more: what a
  /// recording's upload was writing is written, and nothing comes after.
  /// Recorders are admitted no more first, so none starts after the
  /// snapshot below. Every call waits for that one drain: a later caller
  /// finds no recorders left to wait for, yet theirs may still be writing.
  Future<void> close() => _closed ??= _drain();

  Future<void>? _closed;

  Future<void> _drain() async {
    _closing = true;
    _held.close();
    _heldAsked?.cancel();
    final controllers = [
      for (final recorder in _recorders.values) recorder.controller,
    ];
    _recorders.clear();
    await Future.wait([
      for (final controller in controllers) controller.close(),
    ]);
  }

  /// `notes.changed` whenever the list does: an edit here, a sync, another
  /// window.
  void _announceChanges(EventBus events) {
    void changed() =>
        events.emit(ConduitEventSpecs.notesChanged, const NotesChanged());
    _container.listen<AsyncValue<List<Note>>>(notesListProvider, (_, next) {
      if (next.hasValue) changed();
    });
    // And when the server's sharing permission arrives, which each
    // summary's Share Access… depends on: straight after signing in the
    // list can come first. The phone's list watches it and redraws; here
    // the app lists again. (The list itself waits for the account.)
    // A reload can pass through loading with no previous data.
    bool? announcedShare;
    _container.listen<AsyncValue<WorkspaceCapabilities>>(
      workspaceCapabilitiesProvider,
      (_, next) {
        final now = next.asData?.value.notes.section.share;
        if (now == null || now == announcedShare) return;
        announcedShare = now;
        changed();
      },
    );
  }

  /// While notes hold words that the server refused, asks each [_heldAskedEvery]
  /// whether the right to edit them is back: no event tells, and this host
  /// pulls on no timer.
  ProviderSubscription<AsyncValue<List<String>>> _followHeldNotes() =>
      _container.listen(heldNotesProvider, fireImmediately: true, (_, next) {
        if (next.value?.isNotEmpty ?? false) {
          _heldAsked ??= Timer.periodic(_heldAskedEvery, (_) => _askForHeld());
        } else {
          _heldAsked?.cancel();
          _heldAsked = null;
        }
      });

  void _askForHeld() =>
      _container.read(syncEngineProvider.notifier).askForHeldNotes().ignore();

  static NoteSummary _summarize(Note note, _Access access) {
    final writeAccess = noteWriteAccess(note, accountId: access.accountId);
    final canEdit = writeAccess == NoteWriteAccess.allowed;
    return NoteSummary(
      id: note.id,
      title: note.title,
      // Open WebUI stamps notes in nanoseconds.
      updatedAtMs: note.updatedAt ~/ 1000000,
      pinned: note.isPinned,
      preview: _preview(note.listPreviewMarkdown),
      section: _section(note),
      canEdit: canEdit,
      accessUnverified: writeAccess == NoteWriteAccess.unknown,
      canShare: noteShareable(
        note,
        accountId: access.accountId,
        notesSharingAllowed: access.sharing,
      ),
      owner: noteSharedOwner(note, accountId: access.accountId)?.name?.trim(),
    );
  }

  /// The note's time group, on the core's calendar days.
  static NoteSection _section(Note note) => switch (getTimeRangeForTimestamp(
    DateTime.fromMicrosecondsSinceEpoch(note.updatedAt ~/ 1000),
  )) {
    TimeRange.today => NoteSection.today,
    TimeRange.yesterday => NoteSection.yesterday,
    TimeRange.previousSevenDays => NoteSection.previous7Days,
    TimeRange.previousThirtyDays => NoteSection.previous30Days,
    TimeRange.older => NoteSection.older,
  };

  static String _preview(String markdown) {
    final text = markdown.trim();
    return text.length <= 200 ? text : '${takeUtf16Prefix(text, 200)}…';
  }
}

/// An account, and who has it.
typedef _Under = (String?, int);

typedef _Access = ({String? accountId, bool sharing});

/// A note's recordings controller and the note it works on.
final class _NoteRecorder {
  _NoteRecorder(this.controller, this.noteId);

  final NoteAttachmentsController controller;

  /// The note it is kept under in `_recorders`: the recovered note's id
  /// once a deleted note's draft was kept as a new one.
  String noteId;
  Note? note;
  NoteAudioNotice? lastNotice;

  /// The server's client they were last listed over.
  Object? listedOver;

  /// The list as last announced with `notes.changed`.
  NoteRecordings? announced;
}
