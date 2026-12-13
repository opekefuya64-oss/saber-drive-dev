/// The Windows runner may receive WM_CLOSE before Flutter pops an editor
/// route. Keep a disposing editor registered until its last write has settled.
abstract interface class WindowsSaveTarget {
  bool get needsWindowSave;
  Future<bool> saveForWindowClose();
}

class WindowsCloseGuard {
  static final instance = WindowsCloseGuard();

  final _targets = <WindowsSaveTarget>{};
  Future<bool>? _closing;

  void attach(WindowsSaveTarget target) => _targets.add(target);
  void detach(WindowsSaveTarget target) => _targets.remove(target);

  /// Coalesce the title bar, Alt+F4 and taskbar close requests. A target may
  /// change after it finished writing while a different editor is saving.
  Future<bool> request(Future<void> Function() close) =>
      _closing ??= Future<bool>.microtask(() async {
        try {
          while (true) {
            final target = _targets.where((t) => t.needsWindowSave).firstOrNull;
            if (target == null) {
              await close();
              return true;
            }
            if (!await target.saveForWindowClose()) return false;
          }
        } catch (_) {
          // A storage or platform error must never authorize closing.
          return false;
        }
      }).whenComplete(() => _closing = null);
}
