import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/drive/drive_run_queue.dart';

void main() {
  test(
    'a late wakeup is not lost and one manual pass survives coalescing',
    () async {
      final started = Completer<void>();
      final done = Completer<void>();
      var active = 0;
      final passes = <bool>[];
      final queue = DriveRunQueue(({required manual}) async {
        expect(++active, 1);
        passes.add(manual);
        if (passes.length == 1) {
          started.complete();
          await done.future;
        }
        active--;
      });
      final first = queue.request();
      await started.future;
      for (int i = 0; i < 100; i++) {
        expect(queue.request(manual: i == 40), same(first));
      }
      done.complete();
      await first;
      expect(passes, [false, true]);
      await queue.request();
      expect(passes, [false, true, false]);
    },
  );

  test(
    'a disconnected session cannot execute queued or future requests',
    () async {
      final running = Completer<void>();
      final release = Completer<void>();
      var count = 0;
      final queue = DriveRunQueue(({required manual}) async {
        count++;
        running.complete();
        await release.future;
      });
      final first = queue.request();
      await running.future;
      unawaited(queue.request(manual: true));
      queue.close();
      release.complete();
      await first;
      await queue.request();
      expect(count, 1);
    },
  );

  test('a failed pass releases the queue for the next wake', () async {
    var count = 0;
    final queue = DriveRunQueue(({required manual}) async {
      if (count++ == 0) throw StateError('interrupted');
    });
    await expectLater(queue.request(), throwsStateError);
    await queue.request();
    expect(count, 2);
  });
}
