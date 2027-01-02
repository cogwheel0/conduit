import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/discard_changes.dart';
import '../../../shared/widgets/sheet_handle.dart';
import '../../../shared/widgets/themed_sheets.dart';
import 'hermes_room_avatars.dart';
import 'hermes_rooms_section.dart';

/// Bounds a Hermes text field by Unicode code points (`runes.length`) to match
/// the gateway's Python `len()` limits. Only what an edit inserted is cut,
/// on grapheme boundaries, so the text around it stays and multi-code-point
/// emoji are never split mid-cluster. An IME composition is left whole until
/// it is committed; what it inserted is then its composing range.
final class HermesCodePointLengthFormatter extends TextInputFormatter {
  const HermesCodePointLengthFormatter(this.maxCodePoints);

  final int maxCodePoints;

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (newValue.composing.isValid && !newValue.composing.isCollapsed) {
      return newValue;
    }
    final text = newValue.text;
    if (text.runes.length <= maxCodePoints) return newValue;
    final old = oldValue.text;
    // What was inserted: over a committed composition's range or the
    // selection, when the text either side of it is as it was; or else what
    // lies between the text the edit left alone at either end.
    var start = 0;
    var kept = 0;
    final replaced =
        [
          if (!oldValue.composing.isCollapsed) oldValue.composing,
          TextRange(
            start: oldValue.selection.start,
            end: oldValue.selection.end,
          ),
        ].where(
          (range) =>
              range.isValid &&
              range.end <= old.length &&
              old.length - (range.end - range.start) <= text.length &&
              text.startsWith(range.textBefore(old)) &&
              text.endsWith(range.textAfter(old)),
        );
    if (replaced.firstOrNull case final range?) {
      start = range.start;
      kept = old.length - range.end;
    } else {
      // By code points, so neither end stops inside a surrogate pair.
      final now = text.runes.toList();
      final was = old.runes.toList();
      final shorter = now.length < was.length ? now.length : was.length;
      var head = 0;
      while (head < shorter && now[head] == was[head]) {
        start += now[head] > 0xFFFF ? 2 : 1;
        head++;
      }
      var tail = 0;
      while (tail < shorter - head &&
          now[now.length - 1 - tail] == was[was.length - 1 - tail]) {
        kept += now[now.length - 1 - tail] > 0xFFFF ? 2 : 1;
        tail++;
      }
    }
    final end = text.length - kept;
    final prefix = text.substring(0, start);
    final suffix = text.substring(end);
    final room = maxCodePoints - prefix.runes.length - suffix.runes.length;
    if (room < 0) return _truncated(text);
    // Cut only at a grapheme boundary inside the insertion, so a cluster is
    // never split; one it shares with the text beside it is kept whole or
    // not at all, and that text always stays.
    var cut = 0;
    var used = 0;
    var offset = 0;
    for (final grapheme in text.characters) {
      final next = offset + grapheme.length;
      if (next > start) {
        final from = offset < start ? start : offset;
        final to = next < end ? next : end;
        if (to > from) used += text.substring(from, to).runes.length;
        if (used > room || next >= end) break;
        cut = next - start;
      }
      offset = next;
    }
    final inserted = text.substring(start, start + cut);
    final limited = '$prefix$inserted$suffix';
    if (limited == old) return oldValue.copyWith(composing: TextRange.empty);
    return TextEditingValue(
      text: limited,
      selection: TextSelection.collapsed(
        offset: prefix.length + inserted.length,
      ),
    );
  }

  /// [text] cut from its end to the limit, for text already past it before
  /// the edit (set as a whole, say).
  TextEditingValue _truncated(String text) {
    final buffer = StringBuffer();
    var count = 0;
    for (final grapheme in text.characters) {
      final next = count + grapheme.runes.length;
      if (next > maxCodePoints) break;
      buffer.write(grapheme);
      count = next;
    }
    final truncated = buffer.toString();
    return TextEditingValue(
      text: truncated,
      selection: TextSelection.collapsed(offset: truncated.length),
    );
  }
}

/// Asks for a name and two to six bots, creates the room, and opens it.
Future<void> showHermesRoomCreateSheet(BuildContext context) async {
  final roomId = await ThemedSheets.showSurface<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: BoxConstraints(
      maxHeight: MediaQuery.sizeOf(context).height * 0.85,
    ),
    padding: EdgeInsets.zero,
    // The sheet draws its own handle.
    showHandle: false,
    builder: (_) => const HermesRoomCreateSheet(),
  );
  if (roomId != null && context.mounted) openHermesRoom(context, roomId);
}

/// The new-room form. Pops with the new room's id.
class HermesRoomCreateSheet extends ConsumerStatefulWidget {
  const HermesRoomCreateSheet({super.key});

  @override
  ConsumerState<HermesRoomCreateSheet> createState() =>
      _HermesRoomCreateSheetState();
}

class _HermesRoomCreateSheetState extends ConsumerState<HermesRoomCreateSheet> {
  final _name = TextEditingController();
  final _picked = <String>[];
  bool _creating = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _name.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  bool get _ready =>
      !_creating &&
      hermesRoomName(_name.text) != null &&
      hermesRoomFits(_picked.length);

  /// The picked bots, each resolved against the roster now listed; null
  /// when one of them is no longer listed.
  List<HermesRoomMember>? _members(List<HermesBot> bots) =>
      hermesRoomMembersFor(bots, _picked);

  Future<void> _create(List<HermesBot> bots) async {
    final service = ref.read(hermesApiServiceProvider);
    // Every pick must still be listed: a room is never made with fewer
    // members than were picked.
    final members = _members(bots);
    if (!_ready ||
        members == null ||
        !hermesRoomFits(members.length) ||
        service is! HermesDesktopApiService) {
      return;
    }
    final l10n = AppLocalizations.of(context)!;
    // Nothing closes the sheet by then, but it can go with its page: the list
    // still learns of the room.
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() {
      _creating = true;
      _error = null;
    });
    try {
      final room = await service.createRoom(
        name: _name.text.trim(),
        members: members,
      );
      if (!identical(service, container.read(hermesApiServiceProvider))) {
        if (mounted) Navigator.of(context).pop();
        return;
      }
      container.invalidate(hermesRoomsProvider);
      if (mounted) Navigator.of(context).pop(room.id);
    } catch (error) {
      if (!mounted) return;
      final detail = hermesRoomRefusalDetail(error);
      setState(() {
        _creating = false;
        _error = detail == null
            ? l10n.hermesRoomCreateFailed
            : l10n.hermesRoomRefused(detail);
      });
    }
  }

  void _toggle(String name, bool picked) => setState(() {
    _error = null;
    if (picked) {
      if (!_picked.contains(name)) _picked.add(name);
    } else {
      _picked.remove(name);
    }
  });

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final service = ref.watch(hermesApiServiceProvider);
    final capabilities = hermesStillRead(
      service,
      ref.watch(hermesRoomCapabilitiesProvider),
    );
    final roster =
        hermesStillRead(service, ref.watch(hermesBotsProvider)) ?? const [];
    final bots = capabilities == null
        ? roster
        : hermesSeatableBots(roster, capabilities);
    // A picked bot the roster no longer lists (removed, or no longer
    // seatable) is unpicked, so Create counts only bots it can seat.
    final gone = [
      for (final name in _picked)
        if (hermesRoomMemberBot(bots, name) == null) name,
    ];
    if (gone.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() => _picked.removeWhere(gone.contains));
      });
    }
    final full = _picked.length >= kMaxHermesRoomSeats;

    final form = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SheetHandle(),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Spacing.lg,
            Spacing.xs,
            Spacing.lg,
            Spacing.sm,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.hermesRoomNew,
                style: AppTypography.titleMediumStyle.copyWith(
                  color: theme.textPrimary,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: Spacing.xxs),
              Text(
                bots.length < kMinHermesRoomSeats
                    ? l10n.hermesRoomNeedsBots
                    : l10n.hermesRoomCreateHint,
                style: AppTypography.bodySmallStyle.copyWith(
                  color: theme.textSecondary,
                ),
              ),
              const SizedBox(height: Spacing.md),
              AdaptiveTextField(
                key: const ValueKey<String>('hermes-room-create-name'),
                controller: _name,
                placeholder: l10n.hermesRoomNameHint,
                maxLength: kMaxHermesRoomNameInput,
                maxLengthEnforcement: MaxLengthEnforcement.none,
                inputFormatters: const [
                  HermesCodePointLengthFormatter(kMaxHermesRoomNameInput),
                ],
                textCapitalization: TextCapitalization.sentences,
                textInputAction: TextInputAction.done,
                enabled: !_creating,
                autofocus: true,
              ),
            ],
          ),
        ),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
            children: [
              for (final bot in bots)
                _BotRow(
                  key: ValueKey<String>('hermes-room-create-bot-${bot.name}'),
                  bot: bot,
                  picked: _picked.contains(bot.name),
                  onChanged: _creating || (full && !_picked.contains(bot.name))
                      ? null
                      : (picked) => _toggle(bot.name, picked),
                ),
            ],
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Spacing.lg,
              Spacing.sm,
              Spacing.lg,
              0,
            ),
            child: Text(
              _error!,
              style: AppTypography.bodySmallStyle.copyWith(color: theme.error),
            ),
          ),
        Padding(
          padding: const EdgeInsets.all(Spacing.lg),
          child: ConduitButton(
            key: const ValueKey<String>('hermes-room-create-submit'),
            text: l10n.create,
            isFullWidth: true,
            isLoading: _creating,
            onPressed: _ready ? () => _create(bots) : null,
          ),
        ),
      ],
    );
    final filled = _name.text.trim().isNotEmpty || _picked.isNotEmpty;
    return DiscardChangesScope(
      dirty: filled,
      busy: _creating,
      child: SheetDismissGuard(guarded: filled, child: form),
    );
  }
}

class _BotRow extends StatelessWidget {
  const _BotRow({
    super.key,
    required this.bot,
    required this.picked,
    required this.onChanged,
  });

  final HermesBot bot;
  final bool picked;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final callback = onChanged;
    return MergeSemantics(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: callback == null ? null : () => callback(!picked),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: Spacing.xxs),
          child: Row(
            children: [
              AdaptiveCheckbox(
                value: picked,
                onChanged: callback == null
                    ? null
                    : (next) => callback(next ?? !picked),
              ),
              const SizedBox(width: Spacing.xs),
              HermesRoomMemberAvatar(
                member: HermesRoomMember.forBot(bot),
                size: 28,
              ),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Text(
                  bot.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.standard.copyWith(
                    color: callback != null || picked
                        ? theme.textPrimary
                        : theme.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
