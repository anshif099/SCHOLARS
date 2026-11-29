import 'dart:async';

import 'package:firebase_database/firebase_database.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// App-scoped ownership: navigating away from the call never cancels an upload.
class RecordingUpload extends ChangeNotifier {
  RecordingUpload._(this.id, this._save)
    : _connections = (() => FirebaseDatabase.instance
          .ref('.info/connected')
          .onValue
          .map((event) => event.snapshot.value == true)),
      _keepAlive = _foreground;

  @visibleForTesting
  RecordingUpload.forTesting(
    this.id,
    this._save, {
    required Stream<bool> connections,
    required Future<void> Function(bool) keepAlive,
  }) : _connections = (() => connections),
       _keepAlive = keepAlive;

  final Stream<bool> Function() _connections;
  final Future<void> Function(bool) _keepAlive;
  Future<void> _taskChanges = Future<void>.value();

  static final Map<String, RecordingUpload> jobs = {};
  static final recent = ValueNotifier<List<RecordingUpload>>([]);
  String? classId;
  String? subjectId;
  String? participantId;
  String title = 'Class recording';
  bool completed = false;
  static const _channel = MethodChannel(
    'com.academy.scholars/recording_upload',
  );
  final String id;
  final Future<bool> Function() _save;
  UploadTask? _task;
  bool online = true;
  bool paused = false;
  bool running = false;
  bool failed = false;
  bool bytesUploaded = false;
  int progress = 0;

  String get label => paused
      ? 'Upload paused ($progress%)'
      : bytesUploaded && !completed
      ? (failed ? 'Finishing failed. Tap Retry.' : 'Finishing upload…')
      : failed
      ? 'Upload failed — retry'
      : 'Uploading $progress%';

  static RecordingUpload enqueue(
    String id,
    Future<bool> Function() save, {
    String? classId,
    String? subjectId,
    String? participantId,
    String title = 'Class recording',
  }) {
    final existing = jobs[id];
    if (existing != null) return existing;
    final job = RecordingUpload._(id, save);
    job.classId = classId;
    job.subjectId = subjectId;
    job.participantId = participantId;
    job.title = title;
    jobs[id] = job;
    recent.value = [...recent.value.where((item) => !item.completed), job];
    unawaited(job.start());
    return job;
  }

  static Future<void> _foreground(bool start) async {
    // Keep the display awake while a web upload is active. This reduces
    // accidental suspension; browsers can still freeze a minimized PWA.
    if (kIsWeb) {
      try {
        await WakelockPlus.toggle(enable: start);
      } catch (error) {
        debugPrint('Upload screen wake lock: $error');
      }
      return;
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>(start ? 'start' : 'stop');
    } catch (error) {
      debugPrint('Upload foreground service: $error');
    }
  }

  Future<void> start() async {
    if (running) return;
    paused = false;
    running = true;
    failed = false;
    completed = false;
    notifyListeners();
    final lifecycle = kIsWeb
        ? AppLifecycleListener(
            onResume: () {
              if (running) unawaited(_keepAlive(true));
            },
          )
        : null;
    try {
      await _keepAlive(true);
    } catch (error) {
      debugPrint('Upload keep alive: $error');
    }
    final connection = _connections().listen((connected) {
      online = connected;
      // RTDB connectivity is not Storage connectivity. In particular, mobile
      // browsers may disconnect the database socket in the background while
      // an HTTP upload is still healthy. Let Storage retry its own requests;
      // pausing here prevents those retries and can stall a healthy upload.
      notifyListeners();
    });
    try {
      final saved = await _save();
      failed = !saved;
      if (saved) {
        completed = true;
        progress = 100;
        jobs.remove(id);
      }
    } catch (error) {
      failed = true;
      debugPrint('Background recording upload: $error');
    } finally {
      lifecycle?.dispose();
      await connection.cancel();
      _task = null;
      running = false;
      notifyListeners();
      if (!jobs.values.any((job) => job.running)) await _keepAlive(false);
    }
  }

  Future<void> togglePause() async {
    if (!running || bytesUploaded) return;
    paused = !paused;
    await _syncTask();
    notifyListeners();
  }

  Future<void> _syncTask() {
    // Serialize network changes and button taps so a late pause cannot undo resume.
    _taskChanges = _taskChanges.then((_) async {
      final task = _task;
      if (task == null) return;
      try {
        if (paused) {
          await task.pause();
        } else {
          await task.resume();
        }
      } catch (error) {
        debugPrint('Upload pause/resume: $error');
      }
    });
    return _taskChanges;
  }

  Future<TaskSnapshot> track(UploadTask task) async {
    _task = task;
    final subscription = task.snapshotEvents.listen(
      (snapshot) {
        progress = snapshot.totalBytes <= 0
            ? 0
            : (snapshot.bytesTransferred * 100 ~/ snapshot.totalBytes).clamp(
                0,
                100,
              );
        notifyListeners();
      },
      onError: (Object _) {
        // The task future handles the same terminal error.
      },
    );
    unawaited(_syncTask());
    try {
      return await task;
    } finally {
      await subscription.cancel();
      if (identical(_task, task)) _task = null;
    }
  }

  void markBytesUploaded() {
    bytesUploaded = true;
    paused = false;
    progress = 100;
    notifyListeners();
  }
}
