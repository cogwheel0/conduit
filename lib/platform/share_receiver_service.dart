import 'dart:async';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/composer/from_outside.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/ports/share_staging_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/services/share_import.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:conduit_core/services/stored_file_names.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../core/services/media_upload_controller.dart';
import '../core/utils/current_localizations.dart';
import '../features/chat/services/file_attachment_service.dart';
import '../features/chat/services/shared_link_opener.dart';
import '../features/navigation/providers/sidebar_providers.dart';
import '../shared/services/navigation_service.dart';
import '../shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/platform/way_to_chat.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';

export 'package:conduit_core/services/share_import.dart'
    show
        SharedPayloadProcessResult,
        NativeShareProcessingFence,
        SharedIncomingFileStager,
        SharedStagedFileRollback,
        LegacyPluginSourceRootResolver,
        sharedAttachmentDisplayName,
        SharedAttachmentImportStatus,
        SharedAttachmentImportStatusNotifier,
        sharedAttachmentImportStatusProvider;

const int _nativeShareImportMaxPollAttempts = 240;
const _androidShareTextChannel = MethodChannel('conduit/share_receiver_text');

/// Set by a test, to receive as a phone does.
@visibleForTesting
bool debugShareReceiverOnAndroid = false;

bool get _onAndroid => debugShareReceiverOnAndroid || Platform.isAndroid;
bool get _onIOS => Platform.isIOS;

class SharedPayload extends IncomingShare {
  const SharedPayload({
    super.id,
    super.text,
    super.filePaths,
    super.isLegacyPluginPayload,
  });

  factory SharedPayload.fromMap(dynamic value) {
    if (value is! Map) return const SharedPayload();

    final rawId = value['id'];
    final rawText = value['text'];
    final trimmedId = rawId is String ? rawId.trim() : '';
    final id = trimmedId.isNotEmpty ? trimmedId : null;
    final text = rawText is String ? rawText : null;
    final rawFilePaths = value['filePaths'];
    final filePaths = rawFilePaths is List
        ? rawFilePaths
              .whereType<String>()
              .where((path) => path.isNotEmpty)
              .toList()
        : const <String>[];

    return SharedPayload(id: id, text: text, filePaths: filePaths);
  }

  bool isSameAs(SharedPayload other) =>
      id == other.id &&
      text == other.text &&
      listEquals(filePaths, other.filePaths);

  factory SharedPayload.fromSharedFiles(
    List<SharedMediaFile> files, {
    String? extraText,
  }) {
    final textParts = <String>[];
    final seenText = <String>{};
    final filePaths = <String>[];
    final seenFilePaths = <String>{};

    void addText(String? value) {
      final trimmed = value?.trim();
      if (trimmed == null || trimmed.isEmpty || !seenText.add(trimmed)) {
        return;
      }
      textParts.add(trimmed);
    }

    void addFilePath(String? value) {
      final normalized = _normalizeSharedFilePath(value);
      if (normalized == null || !seenFilePaths.add(normalized)) {
        return;
      }
      filePaths.add(normalized);
    }

    void deleteIgnoredSidecar(String? value, String? mainPath) {
      final normalized = _normalizeSharedFilePath(value);
      if (normalized == null || normalized == mainPath) {
        return;
      }
      unawaited(deleteIgnoredShareSidecarFile(normalized));
    }

    addText(extraText);
    for (final file in files) {
      addText(file.message);
      final mainPath = _normalizeSharedFilePath(file.path);
      deleteIgnoredSidecar(file.thumbnail, mainPath);
      switch (_sharedFileKind(file)) {
        case _SharedFileKind.text:
          addText(file.path);
          break;
        case _SharedFileKind.file:
          addFilePath(file.path);
          break;
      }
    }

    return SharedPayload(
      text: textParts.isEmpty ? null : textParts.join('\n'),
      filePaths: filePaths,
      isLegacyPluginPayload: true,
    );
  }
}

@visibleForTesting
Future<SharedPayload?> peekPendingNativeSharePayloadForTest(
  MethodChannel channel,
) async {
  final raw = await channel.invokeMethod<Object?>(
    'takePendingShareImportPayload',
  );
  final payload = SharedPayload.fromMap(raw);
  // Native records are durable and can only be consumed by exact-ID ack. A
  // content-bearing record without an ID is malformed and must never reach
  // composer processing (the native implementation discards it on peek).
  return payload.isValidNativeImport ? payload : null;
}

@visibleForTesting
Future<bool> ackPendingNativeSharePayloadForTest(
  MethodChannel channel,
  String id,
) async {
  return await channel.invokeMethod<bool>('ackPendingShareImportPayload', {
        'id': id,
      }) ??
      false;
}

@visibleForTesting
Future<bool> fenceTerminalNativeSharePayloadUntilAcknowledgedForTest({
  required NativeShareProcessingFence fence,
  required SharedPayloadProcessResult result,
  required SharedPayload payload,
  required Future<bool> Function(String id) acknowledge,
}) async {
  return fence.acknowledge(result: result, payload: payload, send: acknowledge);
}

/// Brings the chat in front of an incoming share and reports whether it is
/// the page on top.
///
/// On iOS, Settings and the other menus are native sheets presented over the
/// chat, so the route can already be `/chat` while a sheet still covers it.
/// The phone sidebar is not a route either, and Settings opens from it, so
/// it would still cover the chat once the sheet closes.
@visibleForTesting
Future<bool> revealChatForIncomingShare(dynamic ref) async {
  if (!await clearWayToChat(tell: false)) return false;
  if (!NavigationService.isChatOnTop) {
    await NavigationService.navigateToChat();
    await Future<void>.delayed(const Duration(milliseconds: 75));
  }
  // A chat shell that stayed mounted under the previous route hears this
  // and closes its sidebar. One built by this navigation may not be
  // listening yet, but its sidebar starts closed.
  ref.read(sidebarOverlayDismissRequestProvider.notifier).request();
  return NavigationService.isChatOnTop;
}

/// Holds a pending shared payload until the app is ready (e.g., authed + model loaded)
final pendingSharedPayloadProvider =
    NotifierProvider<PendingSharedPayloadNotifier, SharedPayload?>(
      PendingSharedPayloadNotifier.new,
    );

/// The share being taken in. One that comes meanwhile waits behind it, as the
/// first can have to wait for a dialog and nothing else holds a shared text.
class PendingSharedPayloadNotifier extends Notifier<SharedPayload?> {
  final _behind = <SharedPayload>[];

  /// The one the present share came behind, if it did: they go into one chat.
  SharedPayload? get after => _after;
  SharedPayload? _after;

  @override
  SharedPayload? build() => null;

  /// Adds [payload] and returns true, unless the same is there already: the
  /// system can hand one over twice.
  bool add(SharedPayload payload) {
    final now = state;
    if (now == null) {
      _after = null;
      state = payload;
    } else if ([now, ..._behind].any((held) => held.isSameAs(payload))) {
      return false;
    } else {
      _behind.add(payload);
    }
    return true;
  }

  /// The share is in its chat: the next one's turn.
  void next() {
    _after = state;
    state = _behind.isEmpty ? null : _behind.removeAt(0);
  }
}

/// Initializes listening to OS share intents and handles them
final shareReceiverInitializerProvider = Provider<void>((ref) {
  // Only mobile platforms handle OS share intents
  if (kIsWeb) return;
  if (!(_onAndroid || _onIOS)) return;

  var isProcessingPending = false;
  void Function()? arrived;
  Timer? retryTimer;
  Timer? stagedSharePollTimer;
  var isPollingStagedShare = false;
  final preparedShareImportIds = <String>{};
  final reportedShareImportErrorIds = <String>{};
  final imports = ref.read(shareImportProvider);
  final nativeProcessingFence = imports.fence;
  late Future<void> Function() maybeProcessPending;
  late Future<void> Function() maybeStartNativeShareImportPolling;

  bool composerReady() => shareComposerReady(
    chatReady: ref.read(chatEntryReadyProvider),
    hasModel: ref.read(selectedModelProvider) != null,
  );

  bool canTake(SharedPayload payload) => imports.canTake(
    payload,
    chatReady: ref.read(chatEntryReadyProvider),
    hasModel: ref.read(selectedModelProvider) != null,
  );

  void scheduleProcessPending([
    Duration delay = const Duration(milliseconds: 150),
  ]) {
    retryTimer?.cancel();
    retryTimer = Timer(delay, () {
      unawaited(maybeProcessPending());
    });
  }

  Future<void> resetSharedIntent() async {
    try {
      await ReceiveSharingIntent.instance.reset();
    } catch (error) {
      DebugLogger.log(
        'ShareReceiver: failed to reset shared intent',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  Future<String?> takePendingAndroidMultipleShareText() async {
    if (!_onAndroid) return null;

    try {
      return await _androidShareTextChannel.invokeMethod<String>(
        'takePendingMultipleShareText',
      );
    } catch (error) {
      DebugLogger.log(
        'ShareReceiver: failed to get Android share text',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
  }

  Future<bool> hasPendingAndroidStagedSharePayload() async {
    if (!_onAndroid) return false;

    try {
      return await _androidShareTextChannel.invokeMethod<bool>(
            'hasPendingStagedSharePayload',
          ) ??
          false;
    } catch (error) {
      DebugLogger.log(
        'ShareReceiver: failed to check Android staged share payload',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
  }

  Future<SharedPayload?> takePendingAndroidStagedSharePayload() async {
    if (!_onAndroid) return null;

    try {
      return await peekPendingNativeSharePayloadForTest(
        _androidShareTextChannel,
      );
    } catch (error) {
      DebugLogger.log(
        'ShareReceiver: failed to get Android staged share payload',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
  }

  Future<SharedAttachmentImportStatus>
  getPendingNativeShareImportStatus() async {
    if (!(_onAndroid || _onIOS)) {
      return SharedAttachmentImportStatus.nullStatus;
    }

    try {
      final raw = await _androidShareTextChannel.invokeMethod<Object?>(
        'pendingShareImportStatus',
      );
      return SharedAttachmentImportStatus.fromMap(raw);
    } catch (error) {
      DebugLogger.log(
        'ShareReceiver: failed to get native share import status',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
      return SharedAttachmentImportStatus.nullStatus;
    }
  }

  Future<SharedPayload?> takePendingNativeShareImportPayload() async {
    if (_onAndroid) {
      return await takePendingAndroidStagedSharePayload();
    }
    if (!_onIOS) return null;

    try {
      return await peekPendingNativeSharePayloadForTest(
        _androidShareTextChannel,
      );
    } catch (error) {
      DebugLogger.log(
        'ShareReceiver: failed to get native share import payload',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
  }

  Future<bool> ackPendingNativeShareImportPayload(String id) async {
    if (!(_onAndroid || _onIOS)) return false;

    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final acknowledged = await ackPendingNativeSharePayloadForTest(
          _androidShareTextChannel,
          id,
        );
        if (acknowledged) return true;
      } catch (error) {
        DebugLogger.log(
          'ShareReceiver: failed to acknowledge native share payload',
          scope: 'share/receiver',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
      if (attempt == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    return false;
  }

  Future<void> clearNativeShareImportStatus(String? id) async {
    if (!(_onAndroid || _onIOS)) return;

    try {
      await _androidShareTextChannel.invokeMethod<void>(
        'clearShareImportStatus',
        id == null ? null : {'id': id},
      );
    } catch (error) {
      DebugLogger.log(
        'ShareReceiver: failed to clear native share import status',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  Future<void> releaseOrphanedNativeShareReceipts() async {
    // Receipts stranded by a process death between the native payload ack and
    // receipt release have no process-local registry entry and would leak
    // forever. Release them only when native storage authoritatively reports
    // nothing pending; the controller snapshots candidates before this
    // confirmation runs, so a receipt for a still-pending payload — the exact
    // race receipts exist to prevent — can never be released here.
    if (ref.read(pendingSharedPayloadProvider)?.id != null) return;
    try {
      final released = await ref
          .read(mediaUploadControllerProvider)
          .releaseOrphanedNativeShareReceipts(
            confirmNoPendingNativePayloads: () async {
              if (ref.read(pendingSharedPayloadProvider)?.id != null) {
                return false;
              }
              final status = await getPendingNativeShareImportStatus();
              if (status.isInProgress) return false;
              if (await takePendingNativeShareImportPayload() != null) {
                return false;
              }
              if (_onAndroid &&
                  await hasPendingAndroidStagedSharePayload()) {
                return false;
              }
              return ref.read(pendingSharedPayloadProvider)?.id == null;
            },
          );
      if (released > 0) {
        DebugLogger.log(
          'ShareReceiver: released orphaned native share receipts',
          scope: 'share/receiver',
          data: {'count': released},
        );
      }
    } catch (error, stackTrace) {
      // Conservative: held receipts remain for a later GC pass. Leaked rows
      // cannot duplicate an upload or delete bytes with a live durable owner.
      DebugLogger.error(
        'native-share-receipt-gc-failed',
        scope: 'share/receiver',
        error: error,
        stackTrace: stackTrace,
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  void showShareImportErrors(SharedAttachmentImportStatus status) {
    if (!status.hasErrors) return;

    final context = NavigationService.context;
    if (context == null) {
      return;
    }

    final newErrors = <String>[];
    for (final error in status.errors) {
      final trimmed = error.trim();
      if (trimmed.isEmpty) continue;
      final reportKey = '${status.id ?? 'native-share'}\n$trimmed';
      if (reportedShareImportErrorIds.add(reportKey)) {
        newErrors.add(trimmed);
      }
    }
    if (newErrors.isEmpty) return;

    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    final l10n = currentAppLocalizations();
    // The app's own sentence is shown whole, in a notice of its own.
    final own = {l10n.shareImportInterrupted, l10n.shareImportTimedOut};
    final foreign = newErrors.whereNot(own.contains).take(3);
    for (final (message, maxLines) in [
      if (foreign.isNotEmpty)
        (foreign.join('\n'), AdaptiveSnackBar.foreignWordLines),
      for (final error in newErrors.where(own.contains)) (error, null),
    ]) {
      AdaptiveSnackBar.show(
        context,
        message: message,
        duration: const Duration(seconds: 5),
        maxLines: maxLines,
        // One after the other.
        whileMeant: () => context.mounted,
        type: AdaptiveSnackBarType.error,
      );
    }
  }

  Future<void> prepareShareImportUi(SharedAttachmentImportStatus status) async {
    if (!status.hasPlaceholders) return;

    if (!composerReady()) {
      return;
    }

    final importId = status.id;
    if (importId != null && preparedShareImportIds.contains(importId)) {
      return;
    }
    // It joins the one being taken in, in that one's chat.
    final taking = ref.read(pendingSharedPayloadProvider);
    if (taking != null && taking.id != importId) return;

    if (await revealChatForIncomingShare(ref)) {
      ref.read(fromOutsideProvider).openNewChat();
      if (importId != null) {
        preparedShareImportIds.add(importId);
      }
      ref
          .read(sharedAttachmentImportStatusProvider.notifier)
          .markComposerPrepared(importId);
    }
  }

  Future<SharedAttachmentImportStatus> updateNativeShareImportStatus() async {
    final status = await getPendingNativeShareImportStatus();
    ref.read(sharedAttachmentImportStatusProvider.notifier).set(status);
    showShareImportErrors(status);
    await prepareShareImportUi(status);
    return status;
  }

  // Listen for app readiness: chat reachable, model available, chat visible.
  maybeProcessPending = () async {
    if (isProcessingPending) return;

    final pending = ref.read(pendingSharedPayloadProvider);
    if (pending == null) return;
    final admission = nativeProcessingFence.admit(
      pending,
      ready: () => canTake(pending),
    );
    if (admission == ShareAdmission.wait) return;

    isProcessingPending = true;
    final requests = ref.read(frontRequestsProvider);
    // What was asked for after it waits for it, and for those behind it.
    arrived ??= requests.shareComes();
    try {
      var result = SharedPayloadProcessResult.processed;
      if (admission == ShareAdmission.process) {
        if (untilWayToChat() case final wait?) {
          await wait;
          // Another account or share can have come meanwhile.
          if (!canTake(pending) ||
              !identical(ref.read(pendingSharedPayloadProvider), pending)) {
            scheduleProcessPending();
            return;
          }
        }
        if (!await revealChatForIncomingShare(ref)) {
          scheduleProcessPending();
          return;
        }
        final cancelled = requests.moving();
        // A chat still loading would open over the share's.
        ref.read(conversationSelectionProvider.notifier).cancel();
        cancelled();
        final link = imports.linkToOpen(pending);
        final opened = requests.moving();
        if (link != null && await _openLinkedChat(link, onOpened: opened)) {
          result = SharedPayloadProcessResult.consumed;
        } else {
          if (link != null) imports.leaveAsText(pending);
          // It waits for a model, as any text does.
          if (!canTake(pending)) return;
          result = await _processPayload(
            ref.container,
            pending,
            after: ref.read(pendingSharedPayloadProvider.notifier).after,
          );
        }
        if (result == SharedPayloadProcessResult.retry) {
          scheduleProcessPending(const Duration(milliseconds: 300));
          return;
        }
      }
      if (pending.id != null) {
        final acknowledged = await imports.acknowledge(
          result: result,
          payload: pending,
          send: ackPendingNativeShareImportPayload,
          release: (keys) => ref
              .read(mediaUploadControllerProvider)
              .releaseNativeShareReceipts(keys),
        );
        if (!acknowledged) {
          DebugLogger.warning(
            'native-share-payload-ack-deferred',
            scope: 'share/receiver',
          );
          scheduleProcessPending(const Duration(milliseconds: 300));
          return;
        }
        ref
            .read(sharedAttachmentImportStatusProvider.notifier)
            .clear(id: pending.id);
        await clearNativeShareImportStatus(pending.id);
      }

      final latestPending = ref.read(pendingSharedPayloadProvider);
      if (identical(latestPending, pending)) {
        ref.read(pendingSharedPayloadProvider.notifier).next();
        await resetSharedIntent();
        if (ref.read(pendingSharedPayloadProvider) != null) {
          scheduleProcessPending();
        }
      } else if (latestPending != null && latestPending.hasAnything) {
        scheduleProcessPending();
      } else if (admission == ShareAdmission.process) {
        await resetSharedIntent();
      }
    } finally {
      isProcessingPending = false;
      final next = ref.read(pendingSharedPayloadProvider);
      if (next == null || !canTake(next)) {
        // Its words are put into the message box in the frame after.
        if (arrived case final arrived?) {
          Timer(const Duration(milliseconds: 100), arrived);
        }
        arrived = null;
      }
    }
  };

  void take(SharedPayload payload) {
    // What waited before it gives way.
    if (ref.read(pendingSharedPayloadProvider.notifier).add(payload)) {
      ref.read(frontRequestsProvider).ask();
    }
  }

  Future<void> setPendingFromSharedMedia(List<SharedMediaFile> media) async {
    final extraText = await takePendingAndroidMultipleShareText();
    final payload = SharedPayload.fromSharedFiles(media, extraText: extraText);
    if (!payload.hasAnything) {
      if (media.isNotEmpty || (extraText?.trim().isNotEmpty ?? false)) {
        unawaited(resetSharedIntent());
      }
      return;
    }
    take(payload);
    unawaited(maybeProcessPending());
  }

  /// The texts shared to the running app before it listened below. The plugin
  /// gives them to nobody, only the one that started the app.
  Future<List<String>> textsSharedBefore() async {
    if (!_onAndroid) return const [];
    try {
      return await _androidShareTextChannel.invokeListMethod<String>(
            'takeSharedTexts',
          ) ??
          const [];
    } catch (error) {
      DebugLogger.log(
        'ShareReceiver: failed to get the texts shared before',
        scope: 'share/receiver',
        data: {'errorType': error.runtimeType.toString()},
      );
      return const [];
    }
  }

  Future<bool> setPendingFromNativeShareImportPayload() async {
    final payload = await takePendingNativeShareImportPayload();
    if (payload == null) return false;

    final current = ref.read(pendingSharedPayloadProvider);
    if (payload.id != null && current?.id == payload.id) return true;
    take(payload);
    unawaited(maybeProcessPending());
    return true;
  }

  maybeStartNativeShareImportPolling = () async {
    if (!(_onAndroid || _onIOS)) return;

    final initialStatus = await updateNativeShareImportStatus();
    final hasPendingAndroidPayload =
        _onAndroid && await hasPendingAndroidStagedSharePayload();
    if (!initialStatus.hasPlaceholders &&
        !initialStatus.hasErrors &&
        !hasPendingAndroidPayload) {
      final consumedPendingPayload =
          await setPendingFromNativeShareImportPayload();
      if (!consumedPendingPayload) {
        // Native storage is fully drained: any terminal receipt-held row left
        // behind by a crash between ack and release is now provably orphaned.
        unawaited(releaseOrphanedNativeShareReceipts());
      }
      return;
    }

    stagedSharePollTimer?.cancel();
    var attempts = 0;

    Future<void> tick(Timer? timer) async {
      if (isPollingStagedShare) return;
      attempts += 1;
      isPollingStagedShare = true;
      try {
        final status = await updateNativeShareImportStatus();
        final consumed = await setPendingFromNativeShareImportPayload();
        final hasPendingAndroidPayload =
            _onAndroid && await hasPendingAndroidStagedSharePayload();
        final didTimeout =
            !consumed &&
            attempts >= _nativeShareImportMaxPollAttempts &&
            (status.hasPlaceholders || hasPendingAndroidPayload);
        final shouldContinue =
            !consumed &&
            attempts < _nativeShareImportMaxPollAttempts &&
            (status.hasPlaceholders || hasPendingAndroidPayload);
        if (!shouldContinue) {
          timer?.cancel();
          if (identical(stagedSharePollTimer, timer)) {
            stagedSharePollTimer = null;
          }
          if (didTimeout && status.hasPlaceholders) {
            final l10n = currentAppLocalizations();
            // On iOS, files that come after this are not taken any more
            // (NativeShareEnvelopeStore.publish).
            final timedOut = _onIOS
                ? l10n.shareImportInterrupted
                : l10n.shareImportTimedOut;
            final errors = [
              ...status.errors,
              if (!status.errors.contains(timedOut)) timedOut,
            ];
            final failedStatus = status.copyWith(
              isInProgress: false,
              errors: errors,
            );
            ref
                .read(sharedAttachmentImportStatusProvider.notifier)
                .set(failedStatus);
            showShareImportErrors(failedStatus);
            await clearNativeShareImportStatus(status.id);
          } else if (!status.isInProgress && !consumed && !status.isEmpty) {
            ref
                .read(sharedAttachmentImportStatusProvider.notifier)
                .clear(id: status.id);
            await clearNativeShareImportStatus(status.id);
          }
        }
      } finally {
        isPollingStagedShare = false;
      }
    }

    unawaited(tick(null));
    stagedSharePollTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (timer) => unawaited(tick(timer)),
    );
  };

  // React when chat readiness/model changes to process a queued share
  ref.listen<bool>(
    chatEntryReadyProvider,
    (prev, next) => unawaited(maybeProcessPending()),
  );
  ref.listen(
    selectedModelProvider,
    (prev, next) => unawaited(maybeProcessPending()),
  );
  // A share handed back waits for either ([ShareImport.waitsForDefault]). The
  // app keeps the default model alive; weak, as this must not start it.
  ref.listen(
    defaultModelProvider,
    weak: true,
    (prev, next) => unawaited(maybeProcessPending()),
  );
  ref.listen(
    isManualModelSelectionProvider,
    (prev, next) => unawaited(maybeProcessPending()),
  );
  ref.listen<SharedPayload?>(
    pendingSharedPayloadProvider,
    (prev, next) => unawaited(maybeProcessPending()),
  );
  // Each per-server attachment queue restore is a GC opportunity for receipts
  // orphaned by a crash between the native payload ack and receipt release.
  // The GC itself re-verifies that native storage holds no pending payloads.
  ref.listen(attachmentUploadQueueProvider, (prev, next) {
    if (next != null) {
      unawaited(releaseOrphanedNativeShareReceipts());
    }
  });

  try {
    void onRouteChanged() => unawaited(maybeProcessPending());
    final routeListenable = NavigationService.router.routeInformationProvider;
    routeListenable.addListener(onRouteChanged);
    ref.onDispose(() {
      routeListenable.removeListener(onRouteChanged);
    });
  } catch (_) {
    // The router may not be attached during early provider initialization.
    // Auth/model/pending listeners and delayed retries still drive processing.
  }

  ref.onDispose(() {
    retryTimer?.cancel();
    arrived?.call();
    stagedSharePollTimer?.cancel();
    if (_onAndroid || _onIOS) {
      _androidShareTextChannel.setMethodCallHandler(null);
    }
  });

  // A share that waits for sign-in is stored on Android's side, and names its
  // files there: nothing goes then. Asked before anything here takes it.
  Future<void> sweepLeftBehind() async {
    final runBegan = DateTime.now();
    final storedNames = ref.read(storedFileNamesProvider);
    try {
      if (_onAndroid &&
          await _androidShareTextChannel.invokeMethod<bool>(
                'hasPendingStagedSharePayload',
              ) !=
              false) {
        return;
      }
    } on Exception {
      return;
    }
    await sweepStagedFiles(storedNames: storedNames, runBegan: runBegan);
  }

  unawaited(sweepLeftBehind());

  if (_onAndroid || _onIOS) {
    _androidShareTextChannel.setMethodCallHandler((call) async {
      if (call.method == 'stagedSharePayloadReady') {
        await maybeStartNativeShareImportPolling();
      }
    });
  }

  // Also poll once shortly after navigation settles to ensure ChatPage is ready
  Future.delayed(
    const Duration(milliseconds: 150),
    () => unawaited(maybeProcessPending()),
  );

  // Hook into the native share plugin after a short defer to avoid startup
  // contention while Flutter is settling its first frame.
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    await Future.delayed(const Duration(milliseconds: 300));

    late final Future<List<String>> before;
    // Handle initial share when app is cold-started via Share
    final started = Future.microtask(() async {
      try {
        await maybeStartNativeShareImportPolling();
        if (_onAndroid) {
          final media = await ReceiveSharingIntent.instance.getInitialMedia();
          await setPendingFromSharedMedia(media);
        }
      } catch (error) {
        DebugLogger.log(
          'ShareReceiver: failed to get initial shared media',
          scope: 'share/receiver',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
      // After what the app was started with.
      final texts = await before;
      for (final text in texts) {
        take(SharedPayload(text: text, isLegacyPluginPayload: true));
      }
      if (texts.isNotEmpty) unawaited(maybeProcessPending());
    });

    // Handle subsequent shares while app is alive
    final StreamSubscription<List<SharedMediaFile>>? streamSub =
        _onAndroid
        ? ReceiveSharingIntent.instance.getMediaStream().listen((media) {
            unawaited(
              (() async {
                // What was shared before it goes first.
                await started;
                try {
                  await maybeStartNativeShareImportPolling();
                  await setPendingFromSharedMedia(media);
                } catch (error) {
                  DebugLogger.log(
                    'ShareReceiver: failed to parse shared media',
                    scope: 'share/receiver',
                    data: {'errorType': error.runtimeType.toString()},
                  );
                }
              })(),
            );
          })
        : null;
    // At once: from here on, Android leaves what is shared to the listener.
    before = textsSharedBefore();

    // Ensure cleanup
    ref.onDispose(() async {
      await streamSub?.cancel();
    });
  });
});

enum _SharedFileKind { text, file }

_SharedFileKind _sharedFileKind(SharedMediaFile file) {
  switch (file.type) {
    case SharedMediaType.text:
    case SharedMediaType.url:
      return _SharedFileKind.text;
    case SharedMediaType.image:
    case SharedMediaType.video:
    case SharedMediaType.file:
      return _SharedFileKind.file;
  }
}

String? _normalizeSharedFilePath(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;

  if (trimmed.startsWith('file://')) {
    try {
      return Uri.parse(trimmed).toFilePath();
    } catch (_) {
      return trimmed.replaceFirst('file://', '');
    }
  }

  return trimmed;
}

/// Opens [link]'s chat, or says why it does not open. False when none
/// of the user's servers has it: it is then text for a message, as any share,
/// and no server was asked.
Future<bool> _openLinkedChat(
  ChatLink link, {
  required VoidCallback onOpened,
}) async {
  final context = NavigationService.context;
  return context != null &&
      await openLinkedChat(
        context,
        link,
        scope: 'share/receiver',
        onOpened: onOpened,
      );
}

/// Says which shared files were left out of a new temporary chat the account
/// may not have.
void _showFilesLeftOut(List<String> names, String why) {
  final context = NavigationService.context;
  if (context == null) return;
  AdaptiveSnackBar.show(
    context,
    message:
        '${currentAppLocalizations().shareImportFailed(names.join(', '))}\n'
        '$why',
    type: AdaptiveSnackBarType.error,
    duration: const Duration(seconds: 5),
  );
}

Future<SharedPayloadProcessResult> _processPayload(
  ProviderContainer ref,
  SharedPayload payload, {
  SharedPayload? after,
  NativeShareStagingRootResolver? nativeStagingRootResolver,
  SharedIncomingFileStager? incomingFileStager,
  SharedStagedFileRollback? stagedFileRollback,
  LegacyPluginSourceRootResolver? legacyPluginSourceRootResolver,
}) {
  return ref
      .read(shareImportProvider)
      .process(
        payload,
        after: after,
        attachmentsAvailable: () =>
            ref.read(fileAttachmentServiceProvider) != null,
        uploads: () => ref.read(mediaUploadControllerProvider),
        onTemporaryChatNotAllowed: (names) => _showFilesLeftOut(
          names,
          currentAppLocalizations().temporaryChatNotAllowed,
        ),
        onUploadsNotAllowed: (names) => _showFilesLeftOut(
          names,
          currentAppLocalizations().fileRefusalUploadsNotAllowed,
        ),
        nativeStagingRootResolver: nativeStagingRootResolver,
        incomingFileStager: incomingFileStager,
        stagedFileRollback: stagedFileRollback,
        legacyPluginSourceRootResolver:
            legacyPluginSourceRootResolver ??
            () => _resolveLegacyPluginSourceRoot(
              nativeStagingRootResolver: nativeStagingRootResolver,
            ),
      );
}

@visibleForTesting
Future<SharedPayloadProcessResult> processSharedPayloadForTest(
  ProviderContainer container,
  SharedPayload payload, {
  NativeShareStagingRootResolver? nativeStagingRootResolver,
  SharedIncomingFileStager? incomingFileStager,
  SharedStagedFileRollback? stagedFileRollback,
  LegacyPluginSourceRootResolver? legacyPluginSourceRootResolver,
}) {
  return _processPayload(
    container,
    payload,
    nativeStagingRootResolver: nativeStagingRootResolver,
    incomingFileStager: incomingFileStager,
    stagedFileRollback: stagedFileRollback,
    legacyPluginSourceRootResolver: legacyPluginSourceRootResolver,
  );
}

Future<Directory?> _resolveLegacyPluginSourceRoot({
  NativeShareStagingRootResolver? nativeStagingRootResolver,
}) async {
  if (_onAndroid) {
    // receive_sharing_intent materializes Android content URIs into the app's
    // cache directory.
    return ShareStagingPort.hostDefault.cacheRoot();
  }
  if (!_onIOS) return null;

  Directory? nativeStagingRoot;
  if (nativeStagingRootResolver != null) {
    nativeStagingRoot = await nativeStagingRootResolver();
  } else {
    final rawPath = await _androidShareTextChannel.invokeMethod<String>(
      'shareStagingDirectoryPath',
    );
    if (rawPath != null && rawPath.trim().isNotEmpty) {
      nativeStagingRoot = Directory(path.normalize(path.absolute(rawPath)));
    }
  }
  if (nativeStagingRoot == null ||
      path.basename(path.normalize(nativeStagingRoot.path)) !=
          shareStagingDirectoryName) {
    return null;
  }
  // The legacy plugin writes direct children beside the native Conduit staging
  // directory in the same App Group container.
  return Directory(path.dirname(path.normalize(nativeStagingRoot.path)));
}

@visibleForTesting
Future<List<LocalAttachment>> validSharedAttachmentsForTest(
  List<String> filePaths, {
  NativeShareStagingRootResolver? nativeStagingRootResolver,
  SharedIncomingFileStager? incomingFileStager,
  bool isLegacyPluginPayload = false,
  LegacyPluginSourceRootResolver? legacyPluginSourceRootResolver,
}) async {
  return stageSharedAttachments(
    filePaths,
    nativeStagingRootResolver: nativeStagingRootResolver,
    incomingFileStager: incomingFileStager,
    isLegacyPluginPayload: isLegacyPluginPayload,
    legacyPluginSourceRootResolver:
        legacyPluginSourceRootResolver ??
        () => _resolveLegacyPluginSourceRoot(
          nativeStagingRootResolver: nativeStagingRootResolver,
        ),
  );
}
