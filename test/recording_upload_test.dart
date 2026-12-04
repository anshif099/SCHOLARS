import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:scholars/services/recording_upload.dart';

Future<void> flush() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  tearDown(() => RecordingUpload.jobs.clear());

  test(
    'database disconnect does not pause or restart the storage upload',
    () async {
      final network = StreamController<bool>.broadcast();
      final transfer = Completer<void>();
      var saves = 0;
      final foreground = <bool>[];
      late RecordingUpload job;
      job = RecordingUpload.forTesting(
        'recording',
        () async {
          saves++;
          await transfer.future;
          return true;
        },
        connections: network.stream,
        keepAlive: (value) async {
          foreground.add(value);
        },
      );
      RecordingUpload.jobs[job.id] = job;
      final finished = job.start();
      await flush();
      job.setProgress(47);
      await flush();
      expect(job.progress, 47);
      network.add(false);
      await flush();
      expect(job.pauseSignal, isNull);
      expect(job.label, 'Uploading 47%');
      network.add(true);
      await flush();
      expect(job.pauseSignal, isNull);
      expect(saves, 1);
      transfer.complete();
      await finished;
      expect(RecordingUpload.jobs, isEmpty);
      expect(job.completed, isTrue);
      expect(job.progress, 100);
      expect(foreground, [true, false]);
      await network.close();
    },
  );

  test('manual pause survives reconnect until teacher continues', () async {
    final network = StreamController<bool>.broadcast();
    final transfer = Completer<void>();
    late RecordingUpload job;
    job = RecordingUpload.forTesting(
      'recording',
      () async {
        await transfer.future;
        return true;
      },
      connections: network.stream,
      keepAlive: (_) async {},
    );
    RecordingUpload.jobs[job.id] = job;
    final finished = job.start();
    await flush();
    await job.togglePause();
    network.add(false);
    network.add(true);
    await flush();
    expect(job.pauseSignal, isNotNull);
    await job.togglePause();
    expect(job.pauseSignal, isNull);
    transfer.complete();
    await finished;
    await network.close();
  });

  test(
    'failed save stays retryable and duplicate starts do not duplicate work',
    () async {
      final network = StreamController<bool>.broadcast();
      var attempts = 0;
      final saved = Completer<bool>();
      final job = RecordingUpload.forTesting(
        'recording',
        () {
          attempts++;
          return attempts == 1 ? Future.value(false) : saved.future;
        },
        connections: network.stream,
        keepAlive: (_) async {},
      );
      RecordingUpload.jobs[job.id] = job;
      await job.start();
      expect(job.failed, isTrue);
      expect(job.completed, isFalse);
      expect(RecordingUpload.jobs[job.id], same(job));
      final retry = job.start();
      await job.start();
      await flush();
      expect(attempts, 2);
      saved.complete(true);
      await retry;
      expect(RecordingUpload.jobs, isEmpty);
      await network.close();
    },
  );

  test('retry after a publish failure keeps the completed transfer', () async {
    final transfer = Completer<void>();
    var transfers = 0;
    var publishingAttempts = 0;
    final publishRetry = Completer<bool>();
    late RecordingUpload job;
    job = RecordingUpload.forTesting(
      'recording',
      () async {
        if (!job.bytesUploaded) {
          transfers++;
          await transfer.future;
          job.markBytesUploaded();
        }
        publishingAttempts++;
        return publishingAttempts == 1 ? false : publishRetry.future;
      },
      connections: const Stream.empty(),
      keepAlive: (_) async {},
    );
    final run = job.start();
    await flush();
    transfer.complete();
    await run;
    expect(job.label, 'Finishing failed. Tap Retry.');
    expect(job.progress, 100);

    final retry = job.start();
    await flush();
    expect(job.label, 'Finishing upload…');
    await job.togglePause();
    expect(job.paused, isFalse);
    publishRetry.complete(true);
    await retry;
    expect(transfers, 1);
    expect(publishingAttempts, 2);
    expect(job.completed, isTrue);
  });

  test('a failed Storage task moves the job to a retryable state', () async {
    final transfer = Completer<void>();
    late RecordingUpload job;
    job = RecordingUpload.forTesting(
      'recording',
      () async {
        await transfer.future;
        return true;
      },
      connections: const Stream.empty(),
      keepAlive: (_) async {},
    );
    final run = job.start();
    await flush();
    final error = StateError('Connection lost');
    transfer.completeError(error);
    await run;
    expect(job.failed, isTrue);
    expect(job.running, isFalse);
    expect(job.bytesUploaded, isFalse);
  });
}
