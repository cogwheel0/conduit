/// What is wrong with a sign-in field, for each app to word in its own
/// language. Which names there are is the server's to say.
enum SignInFieldProblem { empty }

/// What is wrong with [value] as a field that must be filled in, or null.
SignInFieldProblem? validateRequiredField(String value) =>
    value.trim().isEmpty ? SignInFieldProblem.empty : null;
