part of 'chat_voice_mode_overlay.dart';

/// The call's state, which opens the chat under the panel while the answer
/// waits there.
class _WaitingState extends StatelessWidget {
  const _WaitingState({required this.opensChat, required this.child});

  final VoidCallback? opensChat;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
    button: opensChat != null,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: opensChat,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: opensChat == null ? 0 : TouchTarget.micro,
        ),
        child: child,
      ),
    ),
  );
}
