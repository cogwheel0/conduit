/// Whether a Hermes approval in [state] still waits: for an answer, or for word
/// of the one given.
bool hermesApprovalIsOpen(Object? state) =>
    const {null, 'pending', 'resolving', 'unsure'}.contains(state);

/// Whether the approval [id] that run [runId] asks is [shown] with its answer on
/// the way: a reconnect has it asked again then. A run that names no approval
/// asks the next one by the same id.
bool hermesApprovalIsAnswered(Object? shown, String id, String runId) =>
    shown is Map &&
    shown['state'] == 'resolving' &&
    shown['approvalId'] == id &&
    id != runId;
