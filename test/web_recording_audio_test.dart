@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_webrtc/src/media_stream_impl.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scholars/services/web_recording_helper.dart';
import 'package:web/web.dart' as web;

void main() {
  test('upload reads only the requested range of the recording blob', () async {
    final data = Uint8List.fromList([10, 20, 30, 40, 50]);
    final blob = web.Blob(<JSAny>[data.toJS].toJS);

    expect(await WebRecordingHelper.readChunk(blob, 1, 4), [20, 30, 40]);
    expect(await WebRecordingHelper.readChunk(blob, 5, 5), isEmpty);
  });

  test(
    'web recording retains audio and captures both camera tracks across a switch',
    () async {
      final context = web.AudioContext();
      final destination = context.createMediaStreamDestination();
      final oscillator = context.createOscillator();
      oscillator.connect(destination);
      oscillator.start();
      await context.resume().toDart.timeout(const Duration(seconds: 5));

      // Observe the original live microphone stream independently of the
      // recording mixer. Starting/stopping recording must not silence it.
      final liveSource = context.createMediaStreamSource(destination.stream);
      final liveAnalyser = context.createAnalyser()..fftSize = 2048;
      liveSource.connect(liveAnalyser);
      Future<void> expectLiveAudio(String phase) async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final values = Float32List(liveAnalyser.fftSize);
        liveAnalyser.getFloatTimeDomainData(values.toJS);
        final energy = values.fold<double>(
          0,
          (sum, value) => sum + value * value,
        );
        expect(
          math.sqrt(energy / values.length),
          greaterThan(0.05),
          reason: 'Live teacher audio was silenced $phase',
        );
        for (final track in destination.stream.getAudioTracks().toDart) {
          expect(track.enabled, isTrue);
          expect(track.readyState, 'live');
        }
      }

      final canvas = web.HTMLCanvasElement()
        ..width = 160
        ..height = 90;
      final drawingContext =
          canvas.getContext('2d') as web.CanvasRenderingContext2D;
      final stream = canvas.captureStream(15);
      for (final track in destination.stream.getAudioTracks().toDart) {
        stream.addTrack(track);
      }
      var cameraColor = 'red';
      final drawing = Timer.periodic(const Duration(milliseconds: 60), (_) {
        drawingContext.fillStyle = cameraColor.toJS;
        drawingContext.fillRect(0, 0, 160, 90);
      });
      final recorder = WebRecordingHelper();
      try {
        await expectLiveAudio('before recording');
        await recorder.start(null, MediaStreamWeb(stream, 'local'));
        await expectLiveAudio('when recording starts');
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        await recorder.setPaused(true);
        await expectLiveAudio('while recording is paused');
        await Future<void>.delayed(const Duration(seconds: 2));
        await recorder.setPaused(false);
        await expectLiveAudio('when recording resumes');
        final frontTrack = stream.getVideoTracks().toDart.single;
        frontTrack.stop();
        stream.removeTrack(frontTrack);
        cameraColor = 'blue';
        stream.addTrack(
          canvas.captureStream(15).getVideoTracks().toDart.single,
        );
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        final blob = await recorder.stop() as web.Blob;
        await expectLiveAudio('after recording stops');
        expect(blob.size, greaterThan(0));
        final data = await blob.arrayBuffer().toDart;
        final audio = await context.decodeAudioData(data).toDart;
        expect(audio.duration, greaterThan(2.5));
        expect(audio.duration, lessThan(4));
        final samples = audio.getChannelData(0).toDart;

        double rms(double startFraction, double endFraction) {
          final start = (samples.length * startFraction).floor();
          final end = (samples.length * endFraction).floor();
          var energy = 0.0;
          for (var index = start; index < end; index++) {
            energy += samples[index] * samples[index];
          }
          return math.sqrt(energy / (end - start));
        }

        expect(
          rms(0.1, 0.3),
          greaterThan(0.05),
          reason: 'Opening audio is silent',
        );
        expect(
          rms(0.4, 0.6),
          greaterThan(0.05),
          reason: 'Middle audio is silent',
        );
        expect(
          rms(0.7, 0.9),
          greaterThan(0.05),
          reason: 'Ending audio is silent',
        );

        final video = web.HTMLVideoElement()
          ..muted = true
          ..preload = 'auto';
        final url = web.URL.createObjectURL(blob);
        try {
          final firstFrame = Completer<void>();
          video.onloadeddata = ((web.Event event) {
            if (!firstFrame.isCompleted) firstFrame.complete();
          }).toJS;
          video.src = url;
          video.load();
          await firstFrame.future.timeout(const Duration(seconds: 10));
          expect(video.videoWidth, 160);
          expect(video.videoHeight, 90);

          final sample = web.HTMLCanvasElement()
            ..width = 1
            ..height = 1;
          final pixel = sample.getContext('2d') as web.CanvasRenderingContext2D;
          Uint8ClampedList sampleFrame() {
            pixel.drawImage(video, 0, 0, 1, 1);
            return pixel.getImageData(0, 0, 1, 1).data.toDart;
          }

          final front = sampleFrame();
          expect(front[0], greaterThan(200));
          expect(front[2], lessThan(50));

          final seeked = Completer<void>();
          video.onseeked = ((web.Event event) {
            if (!seeked.isCompleted) seeked.complete();
          }).toJS;
          video.currentTime = audio.duration * 0.8;
          await seeked.future.timeout(const Duration(seconds: 10));
          final rear = sampleFrame();
          expect(rear[2], greaterThan(200));
          expect(rear[0], lessThan(50));
        } finally {
          video.src = '';
          video.load();
          web.URL.revokeObjectURL(url);
        }
      } finally {
        drawing.cancel();
        oscillator.stop();
        for (final track in stream.getTracks().toDart) {
          track.stop();
        }
        await context.close().toDart;
      }
    },
  );
}
