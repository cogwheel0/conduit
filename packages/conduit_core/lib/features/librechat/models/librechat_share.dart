/// A conversation's share link: its share id, and whether it shares the
/// chat's files (null when the server does not say, which LibreChat reads
/// as sharing them).
typedef LibreChatSharedLink = ({String shareId, bool? snapshotFiles});

/// Only the link returned by the server can be refreshed or revoked.
/// A missing id means there is no remote delete to perform.
LibreChatSharedLink? libreChatSharedLink(Map<String, dynamic> data) {
  final shareId = data['shareId'];
  if (shareId is! String || shareId.isEmpty) return null;
  final snapshotFiles = data['snapshotFiles'];
  return (
    shareId: shareId,
    snapshotFiles: snapshotFiles is bool ? snapshotFiles : null,
  );
}

/// An empty answer means no link. A missing answer means keep the stored
/// id, including the empty id when the sheet showed no link.
({String shareId, bool confirmed}) libreChatShareLookup({
  required String? stored,
  required String? answer,
}) => (shareId: answer ?? stored ?? '', confirmed: answer != null);

enum LibreChatPublishAction { create, update, copy }

/// Publishing may only replace a snapshot the user saw. A different link
/// found on the server is safe to copy, never to refresh. Keep the file
/// choice of an existing snapshot, including an absent choice.
({LibreChatPublishAction action, bool? snapshotFiles}) libreChatPublish({
  required String? shown,
  required LibreChatSharedLink? server,
}) {
  if (server == null) {
    return (action: LibreChatPublishAction.create, snapshotFiles: null);
  }
  if (server.shareId != shown) {
    return (action: LibreChatPublishAction.copy, snapshotFiles: null);
  }
  return (
    action: LibreChatPublishAction.update,
    snapshotFiles: server.snapshotFiles,
  );
}
