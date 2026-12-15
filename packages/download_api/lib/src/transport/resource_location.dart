/// Resource identity for URL comparison across HTTP requests
/// (docs/architecture.md §5.3).
///
/// Signed CDN URLs (for example Azure Blob SAS or S3 presigned URLs)
/// may return a fresh query signature on every redirect even though
/// they still serve the same resource. Compare the origin and path
/// instead of the whole URI: scheme, host, port, and path must match,
/// while query parameters and fragments are ignored.
///
/// Callers must still validate the representation itself (ETag known
/// to be strong, total length, and `Content-Range`) before combining
/// bytes from separate responses.
bool sameResourceLocation(Uri a, Uri b) {
  return a.scheme == b.scheme &&
      a.host == b.host &&
      a.port == b.port &&
      a.path == b.path;
}
