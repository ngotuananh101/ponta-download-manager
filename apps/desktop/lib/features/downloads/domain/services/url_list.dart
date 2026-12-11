/// Parses pasted text into download URLs, one per line.
///
/// Blank lines, lines that are not http(s) URLs, and http(s) URLs
/// without a host (`http:///f.bin`) are dropped; duplicates are
/// removed, keeping the first occurrence.
List<String> parseUrlList(String text) {
  final seen = <String>{};
  final urls = <String>[];
  for (final line in text.split('\n')) {
    final url = line.trim();
    if (url.isEmpty) continue;
    final lower = url.toLowerCase();
    if (!lower.startsWith('http://') &&
        !lower.startsWith('https://')) {
      continue;
    }
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) continue;
    if (seen.add(url)) urls.add(url);
  }
  return urls;
}
