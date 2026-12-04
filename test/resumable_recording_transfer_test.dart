import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:scholars/services/resumable_recording_transfer.dart';

const part = 256 * 1024;
const sessionUrl = 'https://firebasestorage.googleapis.com/session';

ResumableRecordingTransfer transfer({
  Future<bool> Function()? isAlreadyStored,
}) => ResumableRecordingTransfer(
  bucket: 'test-bucket',
  path: 'recorded_classes/class/video.mp4',
  size: part + 10,
  contentType: 'video/mp4',
  metadata: const {'recording_id': 'recording'},
  getToken: () async => 'test-token',
  isAlreadyStored: isAlreadyStored ?? () async => false,
);

Future<void> run(
  ResumableRecordingTransfer transfer,
  http.Client client, {
  List<int>? progress,
  Duration retryLimit = const Duration(minutes: 5),
}) => transfer.run(
  client: client,
  retryLimit: retryLimit,
  readChunk: (start, end) async => List<int>.filled(end - start, 1),
  pauseSignal: () => null,
  onProgress: (bytes) => progress?.add(bytes),
  onRetry: (_) {},
);

http.Response status(String status, {int? bytes}) => http.Response(
  '',
  200,
  headers: {
    'x-goog-upload-status': status,
    if (bytes != null) 'x-goog-upload-size-received': '$bytes',
  },
);

void main() {
  test('connection loss queries confirmed bytes before sending more', () async {
    final commands = <String>[];
    final progress = <int>[];
    final client = MockClient((request) async {
      expect(request.headers['authorization'], 'Firebase test-token');
      final command = request.headers['x-goog-upload-command']!;
      commands.add(command);
      switch (command) {
        case 'start':
          return http.Response(
            '',
            200,
            headers: {'x-goog-upload-url': sessionUrl},
          );
        case 'upload':
          expect(request.bodyBytes.length, part);
          throw http.ClientException('Response lost');
        case 'query':
          return status('active', bytes: part);
        case 'upload, finalize':
          expect(request.headers['x-goog-upload-offset'], '$part');
          expect(request.bodyBytes.length, 10);
          return status('final');
        default:
          fail('Unexpected command $command');
      }
    });

    await run(transfer(), client, progress: progress);
    expect(commands, ['start', 'upload', 'query', 'upload, finalize']);
    expect(progress, [part]);
  });

  test(
    'manual retry keeps the upload session after an extended outage',
    () async {
      final recording = transfer();
      final interrupted = MockClient((request) async {
        if (request.headers['x-goog-upload-command'] == 'start') {
          return http.Response(
            '',
            200,
            headers: {'x-goog-upload-url': sessionUrl},
          );
        }
        throw http.ClientException('Connection lost');
      });
      await expectLater(
        run(recording, interrupted, retryLimit: Duration.zero),
        throwsA(
          isA<FirebaseException>().having(
            (error) => error.code,
            'code',
            'retry-limit-exceeded',
          ),
        ),
      );

      final resumed = MockClient((request) async {
        expect(request.url.toString(), sessionUrl);
        expect(request.headers['x-goog-upload-command'], 'query');
        return status('final', bytes: part + 10);
      });
      await run(recording, resumed);
    },
  );

  test(
    'expired session checks for a completed object before restarting',
    () async {
      var verified = false;
      final recording = transfer(isAlreadyStored: () async => verified = true);
      final interrupted = MockClient((request) async {
        if (request.headers['x-goog-upload-command'] == 'start') {
          return http.Response(
            '',
            200,
            headers: {'x-goog-upload-url': sessionUrl},
          );
        }
        throw http.ClientException('Final response lost');
      });
      await expectLater(
        run(recording, interrupted, retryLimit: Duration.zero),
        throwsA(isA<FirebaseException>()),
      );
      await run(
        recording,
        MockClient((request) async {
          expect(request.headers['x-goog-upload-command'], 'query');
          return http.Response('', 404);
        }),
      );
      expect(verified, isTrue);
    },
  );
}
