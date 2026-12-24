part of 'chat_mutation_ownership_test.dart';

/// Which open chats marked with no store take an answer of the account.
void chatsWithNoStoreMark() {
  test('a temporary chat a model of this device answered in last takes an '
      'answer of the account, a Hermes session does not', () {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    const id = 'local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
    final container = _container(
      database: db,
      api: _StubApi('owui'),
      active: _directRuntime(id),
    );
    addTearDown(container.dispose);
    final owner = captureOpenWebUiCompletionOwner(container, chatId: id);
    check(activeOpenWebUiChatIdForMutation(container, owner)).equals(id);

    _setActive(
      container,
      markNativeHermesConversation(
        _plain(id).copyWith(metadata: const {'backend': 'hermes'}),
      ),
    );
    check(activeOpenWebUiChatIdForMutation(container, owner)).isNull();

    // Another temporary chat is not this one.
    _setActive(container, _directRuntime('$id-2'));
    check(activeOpenWebUiChatIdForMutation(container, owner)).isNull();
  });

  test('an unannotated active chat still counts as OpenWebUI-owned', () {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final container = _container(
      database: db,
      api: _StubApi('owui'),
      active: _plain('owui-chat'),
    );
    addTearDown(container.dispose);
    final owner = captureOpenWebUiCompletionOwner(
      container,
      chatId: 'owui-chat',
    );

    check(activeOpenWebUiChatIdForMutation(container, owner))
        .equals('owui-chat');
  });
}
