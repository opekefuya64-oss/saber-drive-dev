import 'dart:async';

/// Coalesce foreground wakeups without losing one arriving during the final
/// await of a pass. A manual request only applies to its own subsequent pass.
/// SQLite claims still control ownership across isolates and WorkManager.
class DriveRunQueue {
  new(this._pass);

  final Future<void> Function({required bool manual}) _pass;
  Future<void>? _flight;
  var _pending = false, _manual = false, _closed = false;

  Future<void> request({bool manual = false}) {
    if (_closed) return Future.value();
    _pending = true;
    _manual |= manual;
    return _flight ??= Future<void>.microtask(_drain);
  }

  Future<void> _drain() async {
    try {
      while (!_closed && _pending) {
        final manual = _manual;
        _pending = false;
        _manual = false;
        await _pass(manual: manual);
      }
    } finally {
      _flight = null;
    }
  }

  void close() {
    _closed = true;
    _pending = false;
    _manual = false;
  }
}
