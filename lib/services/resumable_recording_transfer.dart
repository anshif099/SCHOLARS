import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:firebase_core/firebase_core.dart';
import 'package:http/http.dart' as http;

/// Retains the Firebase Storage session across retries of the same recording.
class ResumableRecordingTransfer {
  ResumableRecordingTransfer({
    required String bucket,
    required String path,
    required this.size,
    required this.contentType,
    required this.metadata,
    required this.getToken,
    required this.isAlreadyStored,
  }) : _endpoint = Uri.https(
         'firebasestorage.googleapis.com',
         '/v0/b/$bucket/o',
         {'name': path},
       );

  final Uri _endpoint;
  final int size;
  final String contentType;
  final Map<String, String> metadata;
  final Future<String?> Function() getToken;
  final Future<bool> Function() isAlreadyStored;
  Uri? _session;

  static const _minimumChunk = 256 * 1024;
  static const _maximumChunk = 4 * 1024 * 1024;

  Future<void> run({
    required Future<List<int>> Function(int start, int end) readChunk,
    required Future<void>? Function() pauseSignal,
    required void Function(int bytes) onProgress,
    required void Function(bool retrying) onRetry,
    http.Client? client,
    Duration retryLimit = const Duration(minutes: 5),
  }) async {
    final transport = client ?? http.Client();
    var offset = 0;
    var chunkSize = _minimumChunk;
    var query = _session != null;
    var replacedExpiredSession = false;
    var delaySeconds = 1;
    final retryWindow = Stopwatch();

    Future<http.Response> request(
      Uri uri,
      Map<String, String> headers, [
      List<int>? bytes,
    ]) async {
      final token = await getToken().timeout(const Duration(seconds: 30));
      if (token == null) {
        throw FirebaseException(
          plugin: 'firebase_storage',
          code: 'unauthenticated',
        );
      }
      final abort = Completer<void>();
      final timer = Timer(const Duration(minutes: 2), abort.complete);
      try {
        final request =
            http.AbortableRequest('POST', uri, abortTrigger: abort.future)
              ..followRedirects = false
              ..headers.addAll({
                'Authorization': 'Firebase $token',
                ...headers,
              });
        if (bytes != null) request.bodyBytes = bytes;
        return await http.Response.fromStream(await transport.send(request));
      } finally {
        timer.cancel();
      }
    }

    try {
      while (true) {
        final paused = pauseSignal();
        if (paused != null) {
          retryWindow.stop();
          await paused;
          if (retryWindow.elapsed > Duration.zero) retryWindow.start();
          continue;
        }

        try {
          final session = _session;
          if (session == null) {
            final response = await request(
              _endpoint,
              {
                'X-Goog-Upload-Protocol': 'resumable',
                'X-Goog-Upload-Command': 'start',
                'X-Goog-Upload-Header-Content-Length': '$size',
                'X-Goog-Upload-Header-Content-Type': contentType,
                'Content-Type': 'application/json; charset=utf-8',
              },
              utf8.encode(
                jsonEncode({
                  'name': _endpoint.queryParameters['name'],
                  'contentType': contentType,
                  'metadata': metadata,
                }),
              ),
            );
            _checkResponse(response);
            final url = Uri.tryParse(
              response.headers['x-goog-upload-url'] ?? '',
            );
            if (url == null ||
                url.scheme != 'https' ||
                !url.hasAuthority ||
                url.origin != _endpoint.origin ||
                url.userInfo.isNotEmpty) {
              throw StateError(
                'Storage returned an invalid upload session URL.',
              );
            }
            _session = url;
            continue;
          }

          final end = min(offset + chunkSize, size);
          final requestTime = Stopwatch()..start();
          final http.Response response;
          if (query) {
            response = await request(session, {
              'X-Goog-Upload-Command': 'query',
            });
          } else {
            final bytes = await readChunk(offset, end);
            if (bytes.length != end - offset) {
              throw StateError('The recording changed during upload.');
            }
            response = await request(session, {
              'X-Goog-Upload-Command': offset == size
                  ? 'finalize'
                  : end == size
                  ? 'upload, finalize'
                  : 'upload',
              'X-Goog-Upload-Offset': '$offset',
              'Content-Type': 'application/octet-stream',
            }, bytes);
          }
          if (query &&
              (response.statusCode == 404 || response.statusCode == 410)) {
            if (await isAlreadyStored()) return;
            if (replacedExpiredSession) {
              throw StateError(
                'Storage repeatedly expired the recording session.',
              );
            }
            replacedExpiredSession = true;
            _session = null;
            query = false;
            offset = 0;
            onProgress(0);
            continue;
          }
          _checkResponse(response);

          final status = response.headers['x-goog-upload-status'];
          final confirmed = query
              ? int.tryParse(
                  response.headers['x-goog-upload-size-received'] ?? '',
                )
              : end;
          if ((status != 'active' && status != 'final') ||
              confirmed == null ||
              confirmed < 0 ||
              confirmed > size ||
              (status == 'final' && confirmed != size)) {
            throw StateError('Storage returned invalid recording progress.');
          }
          if (status == 'final') return;
          if (!query && confirmed == offset) {
            throw StateError('Storage did not finalize the recording.');
          }
          if (confirmed > offset) {
            retryWindow
              ..stop()
              ..reset();
            delaySeconds = 1;
          }
          offset = confirmed;
          onProgress(offset);
          if (!query) {
            onRetry(false);
            if (requestTime.elapsed < const Duration(seconds: 5)) {
              chunkSize = min(chunkSize * 2, _maximumChunk);
            } else if (requestTime.elapsed > const Duration(seconds: 20)) {
              chunkSize = max(chunkSize ~/ 2, _minimumChunk);
            }
          }
          query = false;
        } catch (error) {
          if (error is! http.ClientException &&
              error is! TimeoutException &&
              !(error is FirebaseException &&
                  error.code == 'network-request-failed') &&
              !(error is _UploadResponseError &&
                  (error.retryable ||
                      (_session != null && !query && error.mayNeedQuery)))) {
            rethrow;
          }
          retryWindow.start();
          if (retryWindow.elapsed >= retryLimit) {
            throw FirebaseException(
              plugin: 'firebase_storage',
              code: 'retry-limit-exceeded',
              message:
                  'The connection did not recover. Retry to resume the upload.',
            );
          }
          query = _session != null;
          chunkSize = max(_minimumChunk, chunkSize ~/ 2);
          onRetry(true);
          await Future<void>.delayed(Duration(seconds: delaySeconds));
          delaySeconds = min(delaySeconds * 2, 30);
        }
      }
    } finally {
      if (client == null) transport.close();
      onRetry(false);
    }
  }

  void _checkResponse(http.Response response) {
    if (response.statusCode != 200) {
      throw _UploadResponseError(response.statusCode);
    }
  }
}

class _UploadResponseError implements Exception {
  const _UploadResponseError(this.status);
  final int status;

  bool get retryable => status == 408 || status == 429 || status >= 500;

  bool get mayNeedQuery => status == 400 || status == 404 || status == 410;

  @override
  String toString() => 'Storage returned HTTP $status.';
}
