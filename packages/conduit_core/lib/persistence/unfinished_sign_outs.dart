import 'persistence_keys.dart';
import 'preferences_store.dart';

/// Whose sign-outs have not finished: nobody's, some accounts', or everybody's.
final class UnfinishedSignOuts {
  const UnfinishedSignOuts({this.all = false, this.accounts = const {}});

  static const nobody = UnfinishedSignOuts();

  /// One that names nobody: every saved sign-in goes.
  static const everybody = UnfinishedSignOuts(all: true);

  factory UnfinishedSignOuts.stored() => UnfinishedSignOuts(
    all: PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence) == true,
    accounts: {
      ...?PreferencesStore.getStringList(
        PreferenceKeys.incompleteLogoutAccounts,
      ),
    },
  );

  final bool all;

  /// Those whose own sign-out it is.
  final Set<String> accounts;

  bool get any => all || accounts.isNotEmpty;

  /// Whose saved sign-ins go: null for everybody's.
  Set<String>? get whose => all || accounts.isEmpty ? null : accounts;

  /// Whether [account] is held by them; one not known is.
  bool hold(String? account) =>
      all || accounts.isNotEmpty && (account == null || accounts.contains(account));

  UnfinishedSignOuts and(UnfinishedSignOuts other) => UnfinishedSignOuts(
    all: all || other.all,
    accounts: {...accounts, ...other.accounts},
  );

  /// What is left once [cleared] is.
  UnfinishedSignOuts without(UnfinishedSignOuts cleared) => cleared.all
      ? nobody
      : UnfinishedSignOuts(
          all: all,
          accounts: accounts.difference(cleared.accounts),
        );
}
