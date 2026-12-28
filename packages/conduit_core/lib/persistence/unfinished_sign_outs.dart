import 'persistence_keys.dart';
import 'preferences_store.dart';

/// The sign-outs that have not finished, as stored.
final class UnfinishedSignOuts {
  const UnfinishedSignOuts({required this.all, required this.accounts});

  factory UnfinishedSignOuts.stored() => UnfinishedSignOuts(
    all: PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence) == true,
    accounts: {
      ...?PreferencesStore.getStringList(
        PreferenceKeys.incompleteLogoutAccounts,
      ),
    },
  );

  /// One that names nobody: every saved sign-in goes.
  final bool all;

  /// Those whose own sign-out it is.
  final Set<String> accounts;

  UnfinishedSignOuts and(UnfinishedSignOuts other) => UnfinishedSignOuts(
    all: all || other.all,
    accounts: {...accounts, ...other.accounts},
  );

  /// Whose saved sign-ins go: null for everybody's.
  Set<String>? get whose => all || accounts.isEmpty ? null : accounts;

  bool get any => all || accounts.isNotEmpty;

  /// Whether [account] is held by them; one not known is.
  bool hold(String? account) =>
      all || accounts.isNotEmpty && (account == null || accounts.contains(account));
}
