/// The engine has no foreground surface. Keep the immutable input and retry
/// when a visible engine is available. This is independent of network errors.
class RasterSurfaceUnavailable implements Exception {
  const new();
}
