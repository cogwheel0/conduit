/// Whether a stored Direct error says the provider refused the request for
/// carrying too many images.
///
/// Matches the wording of OpenAI-style gateways, vLLM, Ollama and hosted
/// vision APIs. Only provider HTTP failures count: Conduit's own preflight
/// messages never carry a status, so they keep their own wording.
bool isDirectTooManyImagesError(String? message) {
  if (message == null || !_directProviderHttpFailurePattern.hasMatch(message)) {
    return false;
  }
  return refusesImageCount(message);
}

/// Whether [words], a provider's reason for a refusal, are that the request
/// carried too many images. No provider has a code for it.
bool refusesImageCount(String words) =>
    _directTooManyImagesPattern.hasMatch(words);

final RegExp _directProviderHttpFailurePattern = RegExp(r'\bHTTP [45]\d\d\b');

final RegExp _directTooManyImagesPattern = RegExp(
  r'too many images'
  r'|at most \d+ images?'
  r'|(maximum|max|limit)( number)?( of| is)? \d+ images?'
  r'|images? per (request|message|prompt)'
  r'|only supports? (one|1|a single) image'
  r'|more than (one|\d+) images?',
  caseSensitive: false,
);
