import 'web_recording_helper_stub.dart'
    if (dart.library.html) 'web_recording_helper_web.dart';

abstract class WebRecordingHelper {
  factory WebRecordingHelper() => getHelper();

  String get recordedMimeType;

  int get recordedSizeBytes;

  static Future<List<int>> readChunk(dynamic blob, int start, int end) =>
      readRecordingChunk(blob, start, end);

  Future<void> start(
    dynamic mediaRecorder,
    dynamic stream, {
    List<dynamic>? remoteStreams,
  });

  void addRemoteStream(dynamic stream);

  Future<dynamic> stop();
  Future<void> setPaused(bool paused);
}
