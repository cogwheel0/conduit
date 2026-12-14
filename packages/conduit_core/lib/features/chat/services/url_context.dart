/// A web page's readable text or a YouTube video's transcript, read through
/// the Open WebUI server, as the composer attaches it (mobile's Web Page
/// dialog, the desktop's `context.fetchUrl`).
library;

import 'package:conduit_core/services/api_service.dart';

/// YouTube's hosts, whose addresses are videos to read transcripts of.
const Set<String> _youtubeHosts = {
  'www.youtube.com',
  'youtube.com',
  'm.youtube.com',
  'youtu.be',
};

/// Whether [url] is a YouTube video, whose transcript is read instead of
/// the page: an https address on one of YouTube's own hosts (the parsed
/// host, so `https://youtube.com.example.test` is a page like any other).
bool isYoutubeUrl(String url) {
  final parsed = Uri.tryParse(url.trim());
  return parsed != null &&
      parsed.isScheme('https') &&
      _youtubeHosts.contains(parsed.host.toLowerCase());
}

/// Whether [url] is something the dialog may fetch: an http or https
/// address.
bool isFetchableUrl(String url) {
  final parsed = Uri.tryParse(url.trim());
  return parsed != null &&
      (parsed.isScheme('http') || parsed.isScheme('https'));
}

/// What the server read from a URL. [content] is empty when it found no
/// readable text (or no transcript): the caller says so instead of
/// attaching nothing.
typedef UrlContext = ({
  bool youtube,
  String url,
  String displayName,
  String content,
  String? collectionName,
});

/// Reads [url] (already trimmed) through the server: its transcript for a
/// YouTube video, its readable text otherwise. Throws what the request
/// throws.
Future<UrlContext> readUrlContext(ApiService api, String url) async {
  final youtube = isYoutubeUrl(url);
  final result = youtube
      ? await api.processYoutube(url: url)
      : await api.processWebpage(url: url);
  final file = (result?['file'] as Map?)?.cast<String, dynamic>();
  final data = (file?['data'] as Map?)?.cast<String, dynamic>();
  final meta = (file?['meta'] as Map?)?.cast<String, dynamic>();
  return (
    youtube: youtube,
    url: url,
    displayName: meta?['name']?.toString() ?? Uri.parse(url).host,
    content: data?['content']?.toString() ?? '',
    collectionName: result?['collection_name']?.toString(),
  );
}

/// Why a web page was not attached.
enum UrlContextRefusal {
  /// The chat, account or model it was asked for no longer shows: asking
  /// again with another address cannot attach it either.
  ownerChanged,

  /// Not an http or https address.
  invalidUrl,

  /// A YouTube video with no transcript.
  noTranscript,

  /// A page with no readable text.
  noReadableContent,

  /// The read failed (no server, or the request threw).
  failed,
}

/// Reads [url] through [read] and gives it to [attach], for an attach asked
/// for by an owner [ownerIsCurrent] says still shows; null once attached.
/// The owner is asked again after the read, whatever the read answered, so
/// a refusal says the owner changed when it did.
Future<UrlContextRefusal?> attachUrlContext(
  String url, {
  required bool Function() ownerIsCurrent,
  required Future<UrlContext> Function(String url)? read,
  required void Function(UrlContext page) attach,
}) async {
  if (!ownerIsCurrent()) return UrlContextRefusal.ownerChanged;
  if (read == null) return UrlContextRefusal.failed;
  final trimmed = url.trim();
  if (!isFetchableUrl(trimmed)) return UrlContextRefusal.invalidUrl;
  final UrlContext page;
  try {
    page = await read(trimmed);
  } on Object {
    return ownerIsCurrent()
        ? UrlContextRefusal.failed
        : UrlContextRefusal.ownerChanged;
  }
  if (!ownerIsCurrent()) return UrlContextRefusal.ownerChanged;
  if (page.content.isEmpty) {
    return page.youtube
        ? UrlContextRefusal.noTranscript
        : UrlContextRefusal.noReadableContent;
  }
  attach(page);
  return null;
}
