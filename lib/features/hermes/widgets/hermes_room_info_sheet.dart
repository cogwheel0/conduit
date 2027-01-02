import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesApiServiceProvider;
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/sheet_handle.dart';
import '../../../shared/widgets/discard_changes.dart';
import '../../../shared/widgets/themed_sheets.dart';
import 'hermes_room_avatars.dart';
import 'hermes_room_create_sheet.dart' show HermesCodePointLengthFormatter;

/// What the info sheet asks the room page to do once it closes.
enum HermesRoomInfoAction { stop, disband }

/// The room's settings and bots. Saves purpose, notes and who answers in
/// place; Stop and Disband close the sheet and run on the room page.
Future<HermesRoomInfoAction?> showHermesRoomInfoSheet(
  BuildContext context, {
  required String roomId,
}) => ThemedSheets.showSurface<HermesRoomInfoAction>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  constraints: BoxConstraints(
    maxHeight: MediaQuery.sizeOf(context).height * 0.9,
  ),
  padding: EdgeInsets.zero,
  // The sheet draws its own handle.
  showHandle: false,
  builder: (_) => HermesRoomInfoSheet(roomId: roomId),
);

class HermesRoomInfoSheet extends ConsumerStatefulWidget {
  const HermesRoomInfoSheet({super.key, required this.roomId});

  final String roomId;

  @override
  ConsumerState<HermesRoomInfoSheet> createState() =>
      _HermesRoomInfoSheetState();
}

class _HermesRoomInfoSheetState extends ConsumerState<HermesRoomInfoSheet> {
  final _purpose = TextEditingController();
  final _notes = TextEditingController();
  HermesRoomContext? _saved;
  HermesRoomRouting? _routing;
  String? _lead;
  String? _error;

  /// Why what is typed here was not saved.
  Object? _refused;

  @override
  void initState() {
    super.initState();
    _fill(ref.read(hermesRoomProvider(widget.roomId)));
    _purpose.addListener(_changed);
    _notes.addListener(_changed);
    ref.listenManual(hermesRoomProvider(widget.roomId), _follow);
  }

  /// The room's settings, or what was typed for them before and refused.
  void _fill(HermesRoomView view) {
    final context = view.context;
    if (context == null) return;
    _adopt(view.unsaved?.context ?? context);
    _saved = context;
    _refused = view.unsaved?.error;
  }

  /// What counts as saved is what the room shows. The fields follow until something is
  /// typed in them, or was refused.
  void _follow(HermesRoomView? last, HermesRoomView next) {
    final (saved, context) = (_saved, next.context);
    if (context == null) return;
    final unsaved = next.unsaved;
    setState(() {
      if (saved == null) {
        _fill(next);
      } else if (unsaved != null && unsaved != last?.unsaved) {
        // Typed in a sheet that was closed since, where nothing newer is in this one.
        if (_draft.isSameAs(saved)) _adopt(unsaved.context);
        _saved = context;
        _refused = unsaved.error;
      } else if (!context.isSameAs(saved)) {
        final typed = !_draft.isSameAs(saved);
        typed ? _saved = context : _adopt(context);
      }
    });
  }

  @override
  void dispose() {
    _purpose.dispose();
    _notes.dispose();
    super.dispose();
  }

  void _changed() => setState(() => _error = _refused = null);

  /// Shows [context] as saved; edits made since are replaced.
  void _adopt(HermesRoomContext? context) {
    _saved = context;
    _purpose.text = context?.purpose ?? '';
    _notes.text = context?.notes ?? '';
    _routing = context?.routing;
    _lead = context?.leadMemberId;
  }

  HermesRoomContext get _draft => HermesRoomContext(
    purpose: _purpose.text,
    notes: _notes.text,
    routing: _routing,
    leadMemberId: _lead,
  ).normalized();

  /// Whether closing would lose something: what was refused comes back as it was
  /// sent, without what was changed since.
  bool get _unsaved {
    final (saved, draft) = (_saved, _draft);
    if (saved == null || draft.isSameAs(saved)) return false;
    final kept = ref.read(hermesRoomProvider(widget.roomId)).unsaved?.context;
    return kept == null || !kept.isSameAs(draft);
  }

  Future<void> _save() async {
    if (!_draft.canSaveOver(_saved) ||
        !ref.read(hermesRoomProvider(widget.roomId)).actions.manage) {
      return;
    }
    final l10n = AppLocalizations.of(context)!;
    final container = ProviderScope.containerOf(context, listen: false);
    final owner = ref.read(hermesApiServiceProvider);
    _changed();
    try {
      await ref
          .read(hermesRoomProvider(widget.roomId).notifier)
          .saveContext(_draft);
    } catch (error) {
      // The sheet that is open says it ([_follow]).
      if (mounted) return;
      bool stillIn() =>
          identical(owner, container.read(hermesApiServiceProvider));
      final page = NavigationService.context;
      if (page == null || !page.mounted || !stillIn()) return;
      UiUtils.showMessage(
        page,
        _reason(l10n, error),
        isError: true,
        whileMeant: stillIn,
      );
    }
  }

  static String _reason(AppLocalizations l10n, Object error) {
    final detail = hermesRoomRefusalDetail(error);
    return detail == null
        ? l10n.hermesRoomActionFailed
        : l10n.hermesRoomRefused(detail);
  }

  Future<void> _rename(HermesRoom room) async {
    final l10n = AppLocalizations.of(context)!;
    final owner = ref.read(hermesApiServiceProvider);
    final name = await ThemedDialogs.promptTextInput(
      context,
      title: l10n.hermesRoomRenameTitle,
      hintText: l10n.hermesRoomNameHint,
      initialValue: room.name,
      confirmText: l10n.rename,
    );
    final title = hermesRoomName(name);
    if (title == null ||
        !mounted ||
        !identical(owner, ref.read(hermesApiServiceProvider)) ||
        !ref.read(hermesRoomProvider(widget.roomId)).actions.manage) {
      return;
    }
    try {
      await ref.read(hermesRoomProvider(widget.roomId).notifier).rename(title);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = _reason(l10n, error));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final view = ref.watch(hermesRoomProvider(widget.roomId));
    final room = view.room;
    if (room == null) {
      return const Padding(
        padding: EdgeInsets.all(Spacing.xl),
        child: Center(child: AdaptiveProgressIndicator()),
      );
    }
    final statuses = hermesRoomMemberStatuses(
      view.events,
      room.members,
      view.driver?.memberActivity ?? const [],
      DateTime.now(),
    );
    final actions = view.actions;
    final draft = _draft;
    final editable = actions.manage && _saved != null;
    final refused = _refused;
    final error =
        _error ?? (refused == null ? null : _reason(l10n, refused));
    final routing = _routing;
    final modes = hermesRoomRoutingModes(routing, view.driver?.routingModes);
    final label = AppTypography.bodySmallStyle.copyWith(
      color: theme.textSecondary,
      fontWeight: FontWeight.w600,
    );
    final hint = AppTypography.bodySmallStyle.copyWith(
      color: theme.textSecondary,
    );

    final body = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SheetHandle(),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(
              Spacing.lg,
              Spacing.xs,
              Spacing.lg,
              Spacing.lg,
            ),
            children: [
              Row(
                children: [
                  HermesRoomAvatarStack(members: room.members, size: 44),
                  const SizedBox(width: Spacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          room.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.titleMediumStyle.copyWith(
                            color: theme.textPrimary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          l10n.hermesRoomBotCount(room.members.length),
                          style: hint,
                        ),
                      ],
                    ),
                  ),
                  ConduitIconButton(
                    key: const ValueKey<String>('hermes-room-rename'),
                    icon: Icons.edit_outlined,
                    tooltip: l10n.rename,
                    isCompact: true,
                    onPressed: actions.manage ? () => _rename(room) : null,
                  ),
                ],
              ),
              const SizedBox(height: Spacing.lg),
              Text(l10n.hermesRoomPurpose, style: label),
              const SizedBox(height: Spacing.xs),
              AdaptiveTextField(
                key: const ValueKey<String>('hermes-room-purpose'),
                controller: _purpose,
                placeholder: l10n.hermesRoomPurposeHint,
                maxLength: kMaxHermesRoomPurposeCharacters,
                maxLengthEnforcement: MaxLengthEnforcement.none,
                inputFormatters: const [
                  HermesCodePointLengthFormatter(
                    kMaxHermesRoomPurposeCharacters,
                  ),
                ],
                enabled: editable,
                textCapitalization: TextCapitalization.sentences,
              ),
              const SizedBox(height: Spacing.md),
              Text(l10n.hermesRoomNotes, style: label),
              const SizedBox(height: Spacing.xs),
              AdaptiveTextField(
                key: const ValueKey<String>('hermes-room-notes'),
                controller: _notes,
                placeholder: l10n.hermesRoomNotesHint,
                minLines: 3,
                maxLines: 8,
                keyboardType: TextInputType.multiline,
                enabled: editable,
                textCapitalization: TextCapitalization.sentences,
              ),
              if (draft.notesTooLong) ...[
                const SizedBox(height: Spacing.xxs),
                Text(
                  l10n.hermesRoomNotesTooLong,
                  style: hint.copyWith(color: theme.error),
                ),
              ],
              if (routing != null) ...[
                const SizedBox(height: Spacing.md),
                Text(l10n.hermesRoomWhoAnswers, style: label),
                const SizedBox(height: Spacing.xs),
                AdaptiveSegmentedControl(
                  key: const ValueKey<String>('hermes-room-routing'),
                  labels: [
                    for (final mode in modes)
                      switch (mode) {
                        HermesRoomRouting.everyone => l10n.hermesRoomEveryone,
                        HermesRoomRouting.lead => l10n.hermesRoomRoutingLead,
                        HermesRoomRouting.auto => l10n.hermesRoomRoutingAuto,
                      },
                  ],
                  selectedIndex: modes.indexOf(routing),
                  enabled: editable,
                  onValueChanged: (index) => setState(() {
                    _routing = modes[index];
                    _lead = hermesRoomLeadOnRoutingChange(_lead, room.members);
                  }),
                ),
                const SizedBox(height: Spacing.xs),
                Text(switch (routing) {
                  HermesRoomRouting.everyone =>
                    l10n.hermesRoomRoutingEveryoneHint,
                  HermesRoomRouting.lead => l10n.hermesRoomRoutingLeadHint,
                  HermesRoomRouting.auto => l10n.hermesRoomRoutingAutoHint,
                }, style: hint),
              ],
              if (error != null) ...[
                const SizedBox(height: Spacing.sm),
                Text(error, style: hint.copyWith(color: theme.error)),
              ],
              const SizedBox(height: Spacing.md),
              ConduitButton(
                key: const ValueKey<String>('hermes-room-save'),
                text: l10n.save,
                isFullWidth: true,
                onPressed: editable && draft.canSaveOver(_saved) ? _save : null,
              ),
              const SizedBox(height: Spacing.lg),
              Text(l10n.hermesRoomMembers, style: label),
              for (final member in room.members)
                _MemberRow(
                  member: member,
                  status: statuses[member.memberId],
                  lead:
                      routing == HermesRoomRouting.lead &&
                      _lead == member.memberId,
                  onPickLead: routing == HermesRoomRouting.lead && editable
                      ? () => setState(() => _lead = member.memberId)
                      : null,
                ),
              Text(l10n.hermesRoomMembersFixed, style: hint),
              const SizedBox(height: Spacing.lg),
              if (actions.discuss) ...[
                ConduitButton(
                  key: const ValueKey<String>('hermes-room-info-stop'),
                  text: l10n.hermesRoomStopWork,
                  isSecondary: true,
                  isFullWidth: true,
                  onPressed: _stop,
                ),
                const SizedBox(height: Spacing.sm),
              ],
              if (actions.manage)
                ConduitButton(
                  key: const ValueKey<String>('hermes-room-disband'),
                  text: l10n.hermesRoomDisband,
                  isDestructive: true,
                  isFullWidth: true,
                  onPressed: () => _confirmDisband(room),
                ),
            ],
          ),
        ),
      ],
    );
    final unsaved = _unsaved;
    return DiscardChangesScope(
      dirty: unsaved,
      child: SheetDismissGuard(
        guarded: unsaved,
        child: body,
      ),
    );
  }

  Future<void> _stop() async {
    if (_unsaved && !await confirmDiscardChanges(context)) return;
    if (mounted) Navigator.of(context).pop(HermesRoomInfoAction.stop);
  }

  Future<void> _confirmDisband(HermesRoom room) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: l10n.hermesRoomDisbandTitle(room.name),
      message: l10n.hermesRoomDisbandMessage,
      confirmText: l10n.hermesRoomDisband,
      isDestructive: true,
    );
    if (confirmed && mounted) {
      Navigator.of(context).pop(HermesRoomInfoAction.disband);
    }
  }
}

/// A member's status in a few words, or null when it has none to show.
String? hermesRoomMemberStatusLabel(
  AppLocalizations l10n,
  HermesRoomMemberStatus? status,
) {
  if (status == null) return null;
  final elapsed = status.elapsed;
  return switch (status.kind) {
    HermesRoomMemberStatusKind.working => [
      l10n.hermesRoomWorking,
      ?status.tool,
      if (elapsed != null) formatHermesRoomElapsed(elapsed),
    ].join(' · '),
    HermesRoomMemberStatusKind.stalled => l10n.hermesRoomQuiet(
      formatHermesRoomElapsed(elapsed ?? Duration.zero),
    ),
    HermesRoomMemberStatusKind.queued => l10n.hermesRoomWaiting,
    HermesRoomMemberStatusKind.failed => [
      l10n.hermesRoomTurnFailed,
      ?status.reason,
    ].join(': '),
    HermesRoomMemberStatusKind.unavailable => l10n.hermesRoomMemberUnavailable,
    _ => null,
  };
}

class _MemberRow extends StatelessWidget {
  const _MemberRow({
    required this.member,
    required this.status,
    required this.lead,
    this.onPickLead,
  });

  final HermesRoomMember member;
  final HermesRoomMemberStatus? status;
  final bool lead;

  /// Makes this member the lead; null when routing is not by lead.
  final VoidCallback? onPickLead;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final detail = hermesRoomMemberStatusLabel(l10n, status);
    final pick = onPickLead;
    return Semantics(
      selected: pick == null ? null : lead,
      button: pick != null,
      child: GestureDetector(
        key: ValueKey<String>('hermes-room-member-${member.memberId}'),
        behavior: HitTestBehavior.opaque,
        onTap: pick,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
          child: Row(
            children: [
              HermesRoomMemberAvatar(
                member: member,
                size: 28,
                active: status?.busy ?? false,
              ),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: member.name),
                          TextSpan(
                            text: '  @${member.handle}',
                            style: AppTypography.bodySmallStyle.copyWith(
                              color: theme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.standard.copyWith(
                        color: theme.textPrimary,
                      ),
                    ),
                    if (detail != null)
                      Text(
                        detail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.bodySmallStyle.copyWith(
                          color:
                              status?.kind == HermesRoomMemberStatusKind.failed
                              ? theme.error
                              : theme.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
              if (lead)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      l10n.hermesRoomLead,
                      style: AppTypography.labelSmallStyle.copyWith(
                        color: theme.accentText,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: Spacing.xxs),
                    Icon(
                      Icons.check_rounded,
                      size: IconSize.small,
                      color: theme.accentText,
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}
