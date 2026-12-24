import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/navigation/utils/chat_list_back.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Mac hardware keyboards do not resize the chat scaffold', () {
    expect(
      chatResizeToAvoidBottomInset(isAndroid: false, isIOSAppOnMac: true),
      false,
    );
    expect(
      chatResizeToAvoidBottomInset(isAndroid: false, isIOSAppOnMac: false),
      isNull,
    );
    expect(
      chatResizeToAvoidBottomInset(isAndroid: true, isIOSAppOnMac: false),
      false,
    );
  });

  test('navigating back preserves a stream for background completion', () {
    final events = <String>[];

    handleChatBackNavigation(
      hasInputFocus: false,
      dismissInputFocus: () {},
      canNavigateBack: () => true,
      navigateBack: () => events.add('pop'),
      openChatList: () => throw StateError('must not open the list'),
      isAndroid: true,
      exitApplication: () => events.add('exit'),
    );

    // Navigation does not receive a stream-finalization callback, so direct
    // runs remain owned by the registry and can complete in the background.
    expect(events, ['pop']);
  });

  group('back to the chat list (#852)', () {
    List<String> back({
      bool hasInputFocus = false,
      bool opensList = false,
      bool isAndroid = true,
    }) {
      final events = <String>[];
      handleChatBackNavigation(
        hasInputFocus: hasInputFocus,
        dismissInputFocus: () => events.add('unfocus'),
        canNavigateBack: () => false,
        navigateBack: () => events.add('pop'),
        openChatList: () {
          events.add('list?');
          if (opensList) events.add('list');
          return opensList;
        },
        isAndroid: isAndroid,
        exitApplication: () => events.add('exit'),
      );
      return events;
    }

    test('back on a switched chat opens the list', () {
      expect(back(opensList: true), ['list?', 'list']);
    });

    test('back with the list showing leaves the app', () {
      expect(back(), ['list?', 'exit']);
    });

    test('input focus clears before the list opens', () {
      expect(back(hasInputFocus: true, opensList: true), ['unfocus']);
    });

    test('without a system back button nothing opens or closes', () {
      expect(back(opensList: true, isAndroid: false), isEmpty);
    });
  });
}
