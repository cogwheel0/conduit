/// What a Desktop chat's transcript refresh does with the read it made.
enum HermesTranscriptRefreshStep {
  /// Show the read.
  apply,

  /// Keep the chat as it is.
  keep,

  /// Read again now.
  retry,

  /// Read again once the reply running now ends.
  afterReply,
}

/// The step for a transcript read, given whether the chat on screen
/// changed while it was read ([shownChanged]), whether a reply streams now,
/// whether this read is already a retry, the authoritative message counts
/// on screen and in the read, and [shortened], which uses up the allowance
/// a change that shortened the chat gave (an undo) and says whether there
/// was one. It is asked only for a read that is compared.
HermesTranscriptRefreshStep hermesTranscriptRefreshStep({
  required bool shownChanged,
  required bool streaming,
  required bool retried,
  required int shownCount,
  required int readCount,
  required bool Function() shortened,
}) {
  // A message sent, or a reply streamed, while the transcript was read is
  // not in it: replacing the chat now would drop it.
  if (shownChanged) {
    if (streaming) return HermesTranscriptRefreshStep.afterReply;
    return retried
        ? HermesTranscriptRefreshStep.keep
        : HermesTranscriptRefreshStep.retry;
  }
  final allowed = shortened();
  // A shorter read is taken only after a change that shortened the chat;
  // otherwise it is an incomplete one.
  if (shownCount > 0 && readCount < shownCount && !allowed) {
    return HermesTranscriptRefreshStep.keep;
  }
  return HermesTranscriptRefreshStep.apply;
}
