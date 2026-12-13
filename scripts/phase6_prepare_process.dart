// Linux isolation harness. Both child Flutter tests run on synthetic data in
// a fresh directory. Only the first test's own flutter_tester receives SIGKILL.
import 'dart:io';

Future<void> main() async {
  if (!Platform.isLinux || !File('pubspec.lock').existsSync()) {
    throw StateError('Run from the Saber checkout on Linux');
  }
  const baseline = bool.fromEnvironment('SABER_EXPECT_LEFTOVER');
  const size = int.fromEnvironment('SABER_TRIAL_MIB', defaultValue: 20);
  if (![20, 100, 200].contains(size)) throw ArgumentError.value(size);
  stdout.writeln('Synthetic $size MiB, expect leftovers=$baseline');
  for (final output in ['source', 'pdf']) {
    final trial = await Directory.systemTemp.createTemp('saber-prepare-probe-');
    try {
      for (final mode in ['interrupt', 'resume']) {
        final result = await Process.run(
          'flutter',
          [
            '--no-version-check',
            'test',
            '--no-pub',
            '--reporter=expanded',
            'scripts/phase6_prepare_child.dart',
          ],
          environment: {
            'SABER_PROBE_ROOT': trial.path,
            'SABER_PROBE_OUTPUT': output,
            'SABER_PROBE_ACTION': mode,
            'SABER_PROBE_BASELINE': '$baseline',
            'SABER_PROBE_MIB': '$size',
          },
        );
        final detail = '${result.stdout}\n${result.stderr}';
        if (mode == 'interrupt') {
          final marker = File('${trial.path}/interrupt');
          final proof = marker.existsSync()
              ? marker.readAsStringSync().split(' ').map(int.parse).toList()
              : <int>[];
          // Flutter may report just "did not complete" for a killed engine.
          if (result.exitCode == 0 ||
              proof.length != 3 ||
              proof[0] == pid ||
              proof[1] != ProcessSignal.sigkill.signalNumber ||
              proof[2] < 512 * 1024 ||
              Directory('/proc/${proof[0]}').existsSync() ||
              !RegExp(r'SIGKILL|signal 9|\(-9\)|exit code -9|did not complete')
                  .hasMatch(detail)) {
            throw StateError(
              'Expected child interruption for $output\n$detail',
            );
          }
          stdout.writeln(
            'SIGKILL $output observed ${proof[2]} bytes, child gone',
          );
        } else {
          final check = RegExp('RECOVER $output .*').firstMatch(detail);
          if (result.exitCode != 0 || check == null) {
            throw StateError('Restart failed for $output\n$detail');
          }
          stdout.writeln(check[0]);
        }
      }
    } finally {
      await trial.delete(recursive: true);
    }
  }
}
