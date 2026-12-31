part of 'rpc_session.dart';

/// `hermes.bots.*` and `hermes.rooms.*`: Bot Mode and Group Chats.
extension _HermesRoomHandlers on RpcSession {
  void _registerHermesRooms() {
    _on(
      ConduitMethodSpecs.hermesBotsList,
      (_) => RpcSession._need(_hermesRooms).bots(),
    );
    _on(
      ConduitMethodSpecs.hermesBotsAvatar,
      (r) =>
          RpcSession._need(_hermesRooms)
              .avatar(r.name, connection: r.connection),
    );
    _on(
      ConduitMethodSpecs.hermesBotsOpen,
      (r) =>
          RpcSession._need(_hermesRooms)
              .openBot(r.name, _requireHermes(), connection: r.connection),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsList,
      (_) => RpcSession._need(_hermesRooms).rooms(sessionId),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsCreate,
      (r) => RpcSession._need(_hermesRooms).create(r),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsWatch,
      (r) =>
          RpcSession._need(_hermesRooms)
              .watch(sessionId, r.roomId, connection: r.connection),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsUnwatch,
      (r) => RpcSession._need(_hermesRooms).unwatch(sessionId, r.roomId),
    );
    _on(ConduitMethodSpecs.hermesRoomsUnlist, (_) {
      RpcSession._need(_hermesRooms).unlist(sessionId);
      return const OkResult(ok: true);
    });
    _on(
      ConduitMethodSpecs.hermesRoomsSend,
      (r) => RpcSession._need(_hermesRooms).send(r),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsSendAgain,
      (r) => RpcSession._need(_hermesRooms).sendAgain(r),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsDropUnsent,
      (r) => RpcSession._need(_hermesRooms).dropUnsent(r),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsStop,
      (r) =>
          RpcSession._need(_hermesRooms)
              .stop(r.roomId, connection: r.connection),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsContinue,
      (r) => RpcSession._need(_hermesRooms).continueDiscussion(r),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsAnswer,
      (r) => RpcSession._need(_hermesRooms).answer(r),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsRename,
      (r) => RpcSession._need(_hermesRooms).rename(r),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsSaveContext,
      (r) => RpcSession._need(_hermesRooms).saveContext(r),
    );
    _on(
      ConduitMethodSpecs.hermesRoomsDisband,
      (r) =>
          RpcSession._need(_hermesRooms)
              .disband(r.roomId, connection: r.connection),
    );
  }
}
