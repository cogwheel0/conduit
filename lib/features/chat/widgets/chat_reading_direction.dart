import 'package:conduit_core/features/chat/providers/chat_reading_direction.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/markdown/renderer/reading_direction.dart';

/// Has the messages under it, and the message box, read the way the open
/// chat's do.
class ChatReadingDirection extends ConsumerWidget {
  const ChatReadingDirection({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) => ReadingDirectionScope(
    direction: ref.watch(chatReadingDirectionProvider),
    child: child,
  );
}
